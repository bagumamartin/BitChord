"""Guard the adaptive tab declarations without requiring an iPad runtime."""
from pathlib import Path
import re
import sys

root = Path(__file__).resolve().parents[1]
source = Path(sys.argv[1]) if len(sys.argv) > 1 else root / "AppleApp/Sources/UI/RootView.swift"
swift = source.read_text()
shell = swift.split("private var tabShell: some View {", 1)[1]
ipad, compact = shell.split("\n            } else {", 1)
assert ipad.count('TabSection("Library")') == 1, "Missing Library group"
assert 'Tab("Library"' not in ipad, "Visible iPad Library tab"
assert ipad.count("value: RootPage.tab(.library)") == 1
landing = ipad.split("value: RootPage.tab(.library)", 1)[1].split("ForEach(Self.librarySections", 1)[0]
assert "LibraryView()" in landing
assert ".defaultVisibility(.hidden, for: .sidebar)" in landing
assert ".customizationBehavior(.disabled, for: .sidebar)" in landing
assert ".tabPlacement(.sidebarOnly)" in landing
assert "tab == .library ? .libraryYouTube" not in swift
assert 'Tab("Library"' in compact, "Missing compact Library tab"
sections = swift.split("private static let librarySections:", 1)[1].split("\n    ]", 1)[0]
rows = re.findall(r'\(\.(\w+),\s*"([^"]+)"', sections)
assert rows[0] == ("libraryYouTube", "Recently Played")
assert all(tab != "library" and title != "Library" for tab, title in rows)
assert "ForEach(Self.librarySections" in ipad
print("iPad Library rows:", ", ".join(title for _, title in rows))
