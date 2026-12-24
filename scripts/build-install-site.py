"""Generate the public install pages: Stable at the root, Nightly under nightly/.

Each has its own source for signing apps, so adding one never offers the other's
builds. Nightly offers whichever is newer, the last nightly or the last stable
release, so its listeners are never sent back to an older build.
"""
import hashlib
import html
import io
import json
import plistlib
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path
from urllib.parse import quote

repo = "bagumamartin/BitChord"
base = "https://bagumamartin.github.io/BitChord/"
icon = base + "icon.png"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{repo}/{path}"]))


def asset(release, name):
    item, = (a for a in release["assets"] if a["name"] == name)
    require(item["state"] == "uploaded", name)
    return item


def download(item):
    data = subprocess.check_output(["curl", "-fsSL", "--retry", "3", "--proto", "=https",
                                    item["browser_download_url"]])
    require(len(data) == item["size"], "Incomplete download")
    return data


def verified(release, tag_prefix):
    """The release's iPhone app, checked against its manifest."""
    manifest = json.loads(download(asset(release, "release.json")))
    version, build = manifest["version"], str(manifest["build"])
    require(release["tag_name"] == tag_prefix + version and manifest["schema"] == 1, "Release mismatch")
    artifact, = (a for a in manifest["artifacts"] if a["platform"] == "ios")
    ipa = asset(release, f"BitChord-{version}-build{build}-ios-unsigned.ipa")
    require(artifact["name"] == ipa["name"], "Unexpected IPA")
    data = download(ipa)
    require(hashlib.sha256(data).hexdigest() == artifact["sha256"], "IPA checksum mismatch")
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        info = plistlib.loads(archive.read("Payload/BitChord.app/Info.plist"))
        require(not any(p.endswith("embedded.mobileprovision") for p in archive.namelist()), "Embedded profile")
    require((info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"])
            == ("app.bitchord.BitChord", version, build), "IPA identity mismatch")
    return dict(release=release, version=version, build=build, ipa=ipa, info=info)


def latest_nightly():
    found = [(tuple(map(int, m.groups())), r) for r in api("releases?per_page=100")
             if r["prerelease"] and not r["draft"]
             and (m := re.fullmatch(r"nightly-v(\d+)\.(\d+)\.(\d+)", r["tag_name"]))]
    return max(found, key=lambda item: item[0])[1] if found else None


def write(out, home, name, identifier, offer, channel, about):
    release, ipa, info = offer["release"], offer["ipa"], offer["info"]
    version, build = offer["version"], offer["build"]
    privacy = {k: v for k, v in info.items() if k.endswith("UsageDescription")}
    notes = release["body"] or ""
    entry = dict(version=version, buildVersion=build, date=release["published_at"],
                 localizedDescription=notes, downloadURL=ipa["browser_download_url"],
                 size=ipa["size"], minOSVersion=info["MinimumOSVersion"])
    app = dict(name="BitChord", bundleIdentifier=info["CFBundleIdentifier"], developerName="BitChord",
               localizedDescription="Play YouTube Music and your local library on iPhone and iPad.",
               iconURL=icon, versions=[entry],
               # AltStore and SideStore refuse an IPA asking for anything not named
               # here. Keep it the same as scripts/package-ios-ipa.sh.
               appPermissions=dict(entitlements=["com.apple.security.application-groups"], privacy=privacy),
               version=version, versionDate=entry["date"], versionDescription=notes,
               downloadURL=entry["downloadURL"], size=entry["size"])
    source = dict(name=name, identifier=identifier, sourceURL=home + "source.json",
                  website=home, iconURL=icon, apps=[app], news=[])
    out.mkdir()
    (out / "source.json").write_text(json.dumps(source, indent=2, ensure_ascii=False))
    page = Path("install/index.html").read_text()
    for key, value in dict(version=version, build=build, os=entry["minOSVersion"],
                           ipa=entry["downloadURL"], encoded=quote(entry["downloadURL"], safe=""),
                           source=source["sourceURL"], base=base, about=about,
                           onstable="page" if channel == "stable" else "false",
                           onnightly="page" if channel == "nightly" else "false",
                           size=f'{ipa["size"]/1e6:.1f}', release=release["html_url"]).items():
        page = page.replace("@"+key+"@", html.escape(value))
    (out / "index.html").write_text(page)
    print("Verified and staged", ipa["name"], "for", channel)


stable = verified(api("releases/latest"), "v")
nightly = stable
try:
    if (newest := latest_nightly()) is not None:
        candidate = verified(newest, "nightly-v")
        if int(candidate["build"]) > int(stable["build"]):
            nightly = candidate
except Exception as error:  # a bad nightly must not hold back the stable page
    print(f"::warning::The Nightly page offers the stable release instead: {error!r}")

out = Path(sys.argv[1])
write(out, base, "BitChord", "app.bitchord.source", stable, "stable",
      "The current release, for everyday use.")
write(out / "nightly", base + "nightly/", "BitChord Nightly", "app.bitchord.source.nightly", nightly, "nightly",
      "Early access: new features first, with less testing."
      if nightly is not stable else "There is no newer nightly right now, so this is the current release.")
shutil.copy("artwork/readme/icon.png", out)
