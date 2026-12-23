#!/usr/bin/env bash
# The SMB direct-connect client, loopback server, library builder and source
# resolver, compiled from the app's own source, against a real SMB2 server
# (impacket's SimpleSMBServer) on this machine: real SMB2 negotiation, real
# NTLM auth, real ranged reads.
#
# Same reasoning as check-cast.sh: the parsers are unit-tested against
# fixtures, and a fixture cannot tell you that a client and a server disagree
# about a dialect or an auth exchange. This starts a server that speaks real
# SMB2 and drives the shipped client against it.
#
# The SMBClient package is MIT-licensed, builds for macOS as well as iOS, and
# is compiled here as a static library for macOS with -D SMB_DIRECT_TEST so
# the iOS-only guards in the app's source are active. Nothing here touches
# the app's settings.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"

work="$(mktemp -d)"
control_pid=""
venv_dir=""
smbclient_dir=""
cleanup() {
  [ -n "$control_pid" ] && kill "$control_pid" 2>/dev/null || true
  [ -f "$work/server.pid" ] && kill -9 "$(cat "$work/server.pid")" 2>/dev/null || true
  # Restore restrictive permissions so rm can remove the fixture.
  [ -n "$work" ] && chmod -R u+rwx "$work" 2>/dev/null || true
  [ -n "$venv_dir" ] && rm -rf "$venv_dir"
  [ -n "$smbclient_dir" ] && rm -rf "$smbclient_dir"
  rm -rf "$work"
}
trap cleanup EXIT

# --- Build the SMBClient package as a static library for macOS ---
echo "-- building SMBClient 0.3.1 --"
smbclient_dir="$(mktemp -d)/SMBClient"
git clone --depth 1 --branch 0.3.1 https://github.com/kishikawakatsumi/SMBClient.git "$smbclient_dir" 2>/dev/null
(cd "$smbclient_dir" && xcrun swift build 2>/dev/null)
smbclient_build="$smbclient_dir/.build/out/Products/Debug"

# --- Start a real SMB2 server in a throwaway venv ---
echo "-- starting SMB2 server --"
venv_dir="$(mktemp -d)/venv"
python3 -m venv "$venv_dir"
"$venv_dir/bin/pip" install --quiet impacket 2>/dev/null

# Fixture share with known files, special characters, deep nesting, and an
# unreadable subfolder.
share_dir="$work/share"
mkdir -p "$share_dir"
python3 - "$share_dir" <<'PY'
import sys, os, random
random.seed(42)
root = sys.argv[1]

# A 1 MB audio file with deterministic bytes — the ranged-read ground truth.
data = bytes(random.randrange(256) for _ in range(1_000_000))
with open(os.path.join(root, "test.flac"), "wb") as f:
    f.write(data)

# A cover image.
cover = bytes(random.randrange(256) for _ in range(50_000))
with open(os.path.join(root, "cover.jpg"), "wb") as f:
    f.write(cover)

# A subfolder with another track.
os.makedirs(os.path.join(root, "Album"), exist_ok=True)
with open(os.path.join(root, "Album", "track.mp3"), "wb") as f:
    f.write(data[:500_000])

# A library rooted two levels deep.
os.makedirs(os.path.join(root, "Level1", "Level2"), exist_ok=True)
with open(os.path.join(root, "Level1", "Level2", "deep.flac"), "wb") as f:
    f.write(data[:100_000])
with open(os.path.join(root, "Level1", "Level2", "cover.jpg"), "wb") as f:
    f.write(cover[:10_000])

# Special characters in filenames.
os.makedirs(os.path.join(root, "Special"), exist_ok=True)
for name in ["my song.flac", "why? me.flac", "a%20b.flac", "track#1.flac", "100%.flac", "Björk - Jóga.flac", "노래.flac"]:
    with open(os.path.join(root, "Special", name), "wb") as f:
        f.write(data[:10_000])

# An unreadable subfolder: mode 000 so the OS denies read. The impacket
# server runs as this user, so it gets EACCES when listing it.
noaccess = os.path.join(root, "NoAccess")
os.makedirs(noaccess, exist_ok=True)
with open(os.path.join(noaccess, "secret.flac"), "wb") as f:
    f.write(data[:10_000])
os.chmod(noaccess, 0o000)

# Hidden and system entries that must be skipped.
with open(os.path.join(root, "._test.flac"), "wb") as f:
    f.write(data[:1000])
os.makedirs(os.path.join(root, "@eaDir"), exist_ok=True)
with open(os.path.join(root, "@eaDir", "test.flac"), "wb") as f:
    f.write(data[:1000])
PY

SMB_PORT=1445
SMB_SHARE="TESTSHARE"
SMB_USER="testuser"
SMB_PASS="testpass123"

# Its pid lives in a file: the control loop below replaces the server.
start_server() {
  : > "$work/server.log"
  "$venv_dir/bin/python" "$REPO/scripts/smb-verify/smb_server.py" "$SMB_PORT" "$SMB_SHARE" "$share_dir" "$SMB_USER" "$SMB_PASS" \
    > "$work/server.log" 2>&1 &
  echo $! > "$work/server.pid"
  for _ in $(seq 50); do
    grep -q "ready" "$work/server.log" 2>/dev/null && return 0
    sleep 0.2
  done
  echo "FAIL: SMB server did not start"
  cat "$work/server.log"
  return 1
}
start_server

# --- Compile the app's real source files with the test harness ---
echo "-- compiling --"
xcrun swiftc -swift-version 5 -target arm64-apple-macos15.0 \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -D SMB_DIRECT_TEST \
  -I "$smbclient_build" \
  -L "$smbclient_build" -lSMBClient \
  -module-cache-path /tmp/bitchord-swift-module-cache \
  -o "$work/check" \
  "$REPO/AppleApp/Sources/PlaybackSession/SMBClientConfig.swift" \
  "$REPO/AppleApp/Sources/PlaybackSession/SMBDirectLibrary.swift" \
  "$REPO/AppleApp/Sources/PlaybackSession/SMBDirectClient.swift" \
  "$REPO/AppleApp/Sources/PlaybackSession/SMBLoopbackServer.swift" \
  "$REPO/scripts/smb-verify/main.swift" \
  2>&1 | grep -E "error:" || true

if [ ! -f "$work/check" ]; then
  echo "FAIL: compilation failed"
  exit 1
fi

# --- Run the checks ---
echo "-- running checks --"
# The checks ask for the server to be restarted, stalled and resumed by making a
# file of that name, and go on when it is gone.
control="$work/control"
mkdir -p "$control"
(
  while [ -d "$control" ]; do
    pid="$(cat "$work/server.pid")"
    if [ -e "$control/restart" ]; then
      kill -9 "$pid" 2>/dev/null || true
      sleep 0.3
      start_server
      rm -f "$control/restart"
    elif [ -e "$control/stall" ]; then
      kill -STOP "$pid"; rm -f "$control/stall"
    elif [ -e "$control/resume" ]; then
      kill -CONT "$pid"; rm -f "$control/resume"
    fi
    sleep 0.05
  done
) &
control_pid=$!
CONTROL="$control" "$work/check" "$SMB_PORT" "$SMB_SHARE" "$SMB_USER" "$SMB_PASS" "$share_dir"

# --- Verify project.yml declarations ---
for declared in "_smb._tcp" "SMBClient" "NetFS.framework"; do
  grep -q -- "$declared" "$REPO/AppleApp/project.yml" || { echo "  FAIL project.yml lacks $declared"; exit 1; }
done
echo "  ok   project.yml declares _smb._tcp, SMBClient package, NetFS.framework"

# --- Verify licence files ---
for licence in "SMBClient-LICENSE.txt"; do
  [ -f "$REPO/AppleApp/Resources/AudioLicenses/$licence" ] || { echo "  FAIL missing $licence"; exit 1; }
done
grep -q "SMBClient" "$REPO/THIRD_PARTY_NOTICES.md" || { echo "  FAIL THIRD_PARTY_NOTICES.md lacks SMBClient"; exit 1; }
grep -q "SMBClient" "$REPO/AppleApp/Sources/UI/Settings/LicenseAcknowledgementsView.swift" || { echo "  FAIL LicenseAcknowledgementsView lacks SMBClient"; exit 1; }
echo "  ok   licence files present (SMBClient-LICENSE.txt, THIRD_PARTY_NOTICES.md, LicenseAcknowledgementsView)"
