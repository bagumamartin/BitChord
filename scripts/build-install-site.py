"""Generate only public Pages files from the latest stable GitHub release."""
import hashlib
import html
import io
import json
import plistlib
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


def asset(name):
    item, = (a for a in release["assets"] if a["name"] == name)
    require(item["state"] == "uploaded", name)
    return item


def download(item):
    data = subprocess.check_output(["curl", "-fsSL", "--retry", "3", "--proto", "=https",
                                    item["browser_download_url"]])
    require(len(data) == item["size"], "Incomplete download")
    return data


release = json.loads(subprocess.check_output(["gh", "api", f"repos/{repo}/releases/latest"]))
manifest = json.loads(download(asset("release.json")))
version, build = manifest["version"], str(manifest["build"])
require(release["tag_name"] == "v" + version and manifest["schema"] == 1, "Release mismatch")
artifact, = (a for a in manifest["artifacts"] if a["platform"] == "ios")
ipa = asset(f"BitChord-{version}-build{build}-ios-unsigned.ipa")
require(artifact["name"] == ipa["name"], "Unexpected IPA")
data = download(ipa)
require(hashlib.sha256(data).hexdigest() == artifact["sha256"], "IPA checksum mismatch")
with zipfile.ZipFile(io.BytesIO(data)) as archive:
    info = plistlib.loads(archive.read("Payload/BitChord.app/Info.plist"))
    require(not any(p.endswith("embedded.mobileprovision") for p in archive.namelist()), "Embedded profile")
require((info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"])
        == ("app.bitchord.BitChord", version, build), "IPA identity mismatch")
privacy = {k: v for k, v in info.items() if k.endswith("UsageDescription")}
notes = release["body"] or ""
entry = dict(version=version, buildVersion=build, date=release["published_at"],
             localizedDescription=notes, downloadURL=ipa["browser_download_url"],
             size=ipa["size"], minOSVersion=info["MinimumOSVersion"])
app = dict(name="BitChord", bundleIdentifier=info["CFBundleIdentifier"], developerName="BitChord",
           localizedDescription="Play YouTube Music and your local library on iPhone and iPad.",
           iconURL=icon, versions=[entry], appPermissions=dict(entitlements=[], privacy=privacy),
           version=version, versionDate=entry["date"], versionDescription=notes,
           downloadURL=entry["downloadURL"], size=entry["size"])
source = dict(name="BitChord", identifier="app.bitchord.source", sourceURL=base + "source.json",
              website=base, iconURL=icon, apps=[app], news=[])
out = Path(sys.argv[1])
out.mkdir()
shutil.copy("artwork/readme/icon.png", out)
(out / "source.json").write_text(json.dumps(source, indent=2, ensure_ascii=False))
page = Path("install/index.html").read_text()
for key, value in dict(version=version, build=build, os=entry["minOSVersion"],
                       ipa=entry["downloadURL"], encoded=quote(entry["downloadURL"], safe=""),
                       source=source["sourceURL"],
                       size=f'{ipa["size"]/1e6:.1f}', release=release["html_url"]).items():
    page = page.replace("@"+key+"@", html.escape(value))
(out / "index.html").write_text(page)
print("Verified and staged", ipa["name"])
