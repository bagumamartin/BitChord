#!/usr/bin/env python3
"""Prepare one paired Apple release; never uploads or marks a release latest."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import zipfile

BUNDLE_ID = 'app.bitchord.BitChord'


def identity(plist):
    version = plist.get('CFBundleShortVersionString', '')
    build = str(plist.get('CFBundleVersion', ''))
    if not re.fullmatch(r'\d+\.\d+\.\d+', version) or not build.isdecimal() or int(build) <= 0:
        raise ValueError('Each app must have a stable version and a positive numeric build')
    if plist.get('CFBundleIdentifier') != BUNDLE_ID:
        raise ValueError('Both installers must use the existing BitChord app identity')
    return version, int(build)


def digest(path):
    with path.open('rb') as handle:
        hasher = hashlib.sha256()
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            hasher.update(chunk)
        return hasher.hexdigest()


def prepare(ipa, dmg, ios, mac, output, intel_dmg=None, intel=None):
    version, build = identity(ios)
    macs = [mac] + ([intel] if intel_dmg else [])
    if any(identity(app) != (version, build) for app in macs):
        raise ValueError('iOS and Mac must have the same version AND build; no release files were written')
    revisions = {app.get('BitChordRevision', 'unknown') for app in [ios] + macs}
    if len(revisions) != 1:
        raise ValueError('iOS and Mac must be built from the same revision')
    revision = revisions.pop()
    if not re.fullmatch(r'[a-fA-F0-9]{7,40}', revision):
        raise ValueError('Both installers must embed the same clean source revision; unknown or dirty builds cannot form a published release')
    if ipa.suffix.lower() != '.ipa' or dmg.suffix.lower() != '.dmg':
        raise ValueError('Expected one IPA and one DMG')
    if intel_dmg and (intel_dmg.name == dmg.name or not intel_dmg.name.endswith('-intel.dmg')):
        raise ValueError('The Intel DMG must be a separate file named -intel.dmg')
    for package in [ipa, dmg] + ([intel_dmg] if intel_dmg else []):
        if package.name != Path(package.name).name or any(c in package.name for c in '\n\r'):
            raise ValueError('Invalid artifact name')
    artifacts = [
        dict(platform='ios', name=ipa.name, sha256=digest(ipa), minimumOS='iOS ' + ios.get('MinimumOSVersion', '18.0'), installation='sign-and-install'),
        dict(platform='macos', name=dmg.name, sha256=digest(dmg), minimumOS='macOS ' + mac.get('LSMinimumSystemVersion', '15.0'), installation='sparkle-or-dmg'),
    ]
    if intel_dmg:
        # Its own platform name: installed apps accept exactly one 'macos' entry.
        artifacts.append(dict(platform='macos-intel', name=intel_dmg.name, sha256=digest(intel_dmg), minimumOS='macOS ' + intel.get('LSMinimumSystemVersion', '15.0'), installation='sparkle-or-dmg'))
    contents = 'one iOS IPA, one Apple Silicon Mac DMG and one Intel Mac DMG' if intel_dmg else 'one iOS IPA and one Apple Silicon Mac DMG'
    mac_choice = f'open `{dmg.name}` on an Apple Silicon Mac or `{intel_dmg.name}` on an Intel Mac' if intel_dmg else f'open `{dmg.name}`'
    manifest = dict(schema=1, version=version, build=build, revision=revision, artifacts=artifacts)
    instructions = f'''# BitChord {version} (build {build})

This release contains {contents}, built from revision {revision}.

- **First iPhone/iPad install:** follow https://bagumamartin.github.io/BitChord/ for signing app setup and installation.
- **iPhone/iPad update:** download `{ipa.name}`, then sign and install it with the same signing app and identity used for the installed BitChord. Keep the existing bundle identity to retain local data.
- **Mac update:** use Version & Updates in BitChord and open the Mac updater. The signed Sparkle feed must name this exact build and DMG.
- **First Mac install/manual recovery:** {mac_choice} and move BitChord to Applications, replacing the installed app. Do not uninstall the app or delete its data first.

The latest release page is the permanent entry point: https://github.com/bagumamartin/BitChord/releases/latest
The in-app build number distinguishes packages that share a marketing version. Downloading an installer does not itself install it.

SHA-256 checksums are listed in SHA256.txt and release.json. Keep these artifacts immutable once published.
'''
    output.mkdir(parents=True, exist_ok=True)
    files = {'release.json': json.dumps(manifest, indent=2) + '\n',
             'SHA256.txt': ''.join(f"{item['sha256']}  {item['name']}\n" for item in artifacts),
             'INSTALL.md': instructions}
    for name, text in files.items():
        temporary = output / ('.' + name + '.tmp')
        temporary.write_text(text)
        temporary.replace(output / name)
    return manifest


def mac_plist(dmg):
    with tempfile.TemporaryDirectory(prefix='bitchord-release-') as temporary:
        mount = Path(temporary) / 'mount'
        mount.mkdir()
        subprocess.run(['hdiutil', 'attach', '-readonly', '-nobrowse', '-mountpoint', str(mount), str(dmg.resolve())], check=True, capture_output=True)
        try:
            return plistlib.loads((mount / 'BitChord.app/Contents/Info.plist').read_bytes())
        finally:
            subprocess.run(['diskutil', 'eject', str(mount)], check=True, capture_output=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ipa', required=True, type=Path)
    parser.add_argument('--dmg', required=True, type=Path)
    parser.add_argument('--intel-dmg', type=Path)
    parser.add_argument('--output-dir', required=True, type=Path)
    args = parser.parse_args()
    if not all(p.is_file() for p in (args.ipa, args.dmg, args.intel_dmg) if p):
        parser.error('Every named installer must exist')
    with zipfile.ZipFile(args.ipa) as archive:
        ios = plistlib.loads(archive.read('Payload/BitChord.app/Info.plist'))
    mac = mac_plist(args.dmg)
    intel = mac_plist(args.intel_dmg) if args.intel_dmg else None
    result = prepare(args.ipa, args.dmg, ios, mac, args.output_dir, args.intel_dmg, intel)
    print(f"Prepared BitChord {result['version']} build {result['build']}; no release was published")


if __name__ == '__main__':
    main()
