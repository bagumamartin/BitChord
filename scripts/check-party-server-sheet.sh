#!/usr/bin/env bash
#
# Regression check for #28: on the Mac, the party-server editor must never be
# raised as a second sheet over the Listen Together screen.
#
# # Why this exists
#
# On macOS 27.3 (1.0.9), opening Listen Together from the player bar's people
# button raised the "Party server" sheet over the "Listen together" sheet, and
# AppKit's layout pass over the two sheet windows raised an exception mid-pass
# (EXC_BREAKPOINT / SIGTRAP) or hung with no control clickable. The fix makes the
# Mac drill into the editor as a page inside the one sheet instead, and keeps the
# iOS sheet exactly as it was. This check guards that contract at the source
# level, because the failure it prevents is a window-server layout crash that no
# unit test hosts:
#
# - every use of the server-editor sheet flag compiles for iOS only, so the Mac
#   build has no code path that can raise the editor as a sheet at all;
# - the Mac row is a PushLink drilldown, and the screen it drills inside is
#   presented in a navigation stack (the drilldown's prerequisite);
# - the one Mac sheet keeps a visible Done control, and the editor keeps Cancel
#   and Save that pop;
# - PartyServerEditor carries no NavigationStack of its own, so it can be pushed
#   onto the stack the party screen already sits in.
#
# Source-contract only: no build, no window server, nothing to sign.

set -euo pipefail

cd "$(dirname "$0")/.."

VIEW=AppleApp/Sources/UI/ListenTogetherView.swift
SHEETS=AppleApp/Sources/UI/ListenTogetherSheets.swift
ROOT=AppleApp/Sources/UI/RootView.swift

failures=0

require() {
  local file="$1" needle="$2" description="$3"
  if grep -Fq -- "$needle" "$file"; then
    printf '  ok   %s\n' "$description"
  else
    printf '  FAIL %s\n' "$description" >&2
    failures=1
  fi
}

require "$VIEW" 'PushLink { PartyServerEditor() }' \
  'Mac server row drills into the editor instead of raising a sheet'
require "$VIEW" 'Button("Done") { dismiss() }' \
  'the one Mac sheet has a visible dismiss control'
require "$ROOT" 'NavigationStack { ListenTogetherView() }' \
  'Listen Together is presented inside a navigation stack (drilldown prerequisite)'

python3 - "$VIEW" "$SHEETS" <<'PY'
import re
import sys

view_path, sheets_path = sys.argv[1], sys.argv[2]
failures = []


def note(ok, description):
    print(("  ok   " if ok else "  FAIL ") + description)
    if not ok:
        failures.append(description)


def platform_uses(path, needle):
    """Lines containing `needle`, with the platforms each line compiles for.

    Tracks #if os(iOS) / #if os(macOS) / #elseif / #else / #endif nesting. An
    unrecognised condition narrows nothing, which fails closed: a line that
    cannot be proven iOS-only is reported.
    """
    stack = []  # [condition, in_else], condition in {'ios', 'macos', 'other'}
    uses = []
    with open(path) as f:
        for lineno, raw in enumerate(f, 1):
            line = raw.rstrip("\n")
            stripped = line.strip()
            directive = re.match(r"#\s*(if|elseif|else|endif)\b(.*)", stripped)
            if directive:
                kind, rest = directive.group(1), directive.group(2)
                if kind == "if":
                    cond = "other"
                    if "os(iOS)" in rest:
                        cond = "ios"
                    elif "os(macOS)" in rest:
                        cond = "macos"
                    stack.append([cond, False])
                elif kind == "elseif" and stack:
                    cond = "other"
                    if "os(iOS)" in rest:
                        cond = "ios"
                    elif "os(macOS)" in rest:
                        cond = "macos"
                    stack[-1] = [cond, True]
                elif kind == "else" and stack:
                    stack[-1][1] = True
                elif kind == "endif" and stack:
                    stack.pop()
                continue
            if needle in line and not stripped.startswith("//"):
                platforms = {"ios", "macos"}
                for cond, in_else in stack:
                    if cond == "other":
                        continue
                    effective = cond if not in_else else ("macos" if cond == "ios" else "ios")
                    platforms &= {effective}
                uses.append((lineno, line.strip(), frozenset(platforms)))
    return uses


# 1. Every use of the server-editor sheet flag must compile for iOS only, so the
#    Mac build has no code path that can raise the editor as a sheet.
uses = platform_uses(view_path, "serverEditorPresented")
note(bool(uses), "server-editor sheet flag still exists (iOS keeps its sheet)")
for lineno, line, platforms in uses:
    note(
        platforms == frozenset({"ios"}),
        f"{view_path}:{lineno} compiles for iOS only: {line}",
    )

# 2. The iOS sheet presentation itself must still be there.
presentations = platform_uses(view_path, ".sheet(isPresented: $serverEditorPresented)")
note(bool(presentations), "iOS still presents the server editor as a sheet")
for lineno, line, platforms in presentations:
    note(
        platforms == frozenset({"ios"}),
        f"{view_path}:{lineno} sheet modifier is iOS-only: {line}",
    )

# 3. PartyServerEditor must be pushable: no NavigationStack of its own, and the
#    Cancel/Save pop paths intact.
with open(sheets_path) as f:
    lines = f.read().split("\n")
start = next((i for i, l in enumerate(lines) if l.startswith("struct PartyServerEditor")), None)
note(start is not None, "PartyServerEditor still exists")
if start is not None:
    end = len(lines)
    for j in range(start + 1, len(lines)):
        l = lines[j]
        if l.startswith(("// MARK", "struct ", "enum ", "private struct ", "extension ")):
            end = j
            break
    region = "\n".join(lines[start:end])
    note("NavigationStack" not in region, "PartyServerEditor carries no NavigationStack of its own")
    note('Button("Cancel") { dismiss() }' in region, "server editor keeps a Cancel that pops")
    note('Button("Save")' in region and "dismiss()" in region, "server editor keeps a Save that pops")

if failures:
    print(f"\n{len(failures)} check(s) failed", file=sys.stderr)
    sys.exit(1)
print("\nall party-server sheet checks passed")
PY

exit "$failures"
