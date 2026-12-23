# One Apple release

BitChord ships on two channels. **Stable** is the reviewed track: full releases under `v*` tags, published by the Release workflow, offered through `appcast.xml` on the Mac and the repository's "latest" release everywhere else. **Nightly** is the early access track: prereleases under `nightly-v*` tags cut from the Nightly branch, published by the Nightly workflow, offered only through `appcast-nightly.xml` and only to listeners who selected the Nightly channel in Version & Updates. A GitHub prerelease never answers `/releases/latest`, so no stable listener is offered a nightly, and a stable listener who switches back to Stable is never rolled forward again by the nightly feed.

Nightlies carry plain sequential versions with fresh build numbers, stamped `BitChordUpdateChannel: nightly` at build time (`scripts/release-apple.sh --nightly`). When the Nightly branch is promoted, the stable release takes the next free version number; nightly numbers are never reused for a stable release.

The installed version is always the marketing version **and build number**. `AppleApp/project.yml` is the shared source for both platforms. The next candidate is 1.2.5 (build 25); this does not mean it has been published.

All installers belong to one immutable GitHub release. Use the same source revision, version and build for iOS and Mac. Build from a clean commit and pass `BITCHORD_BUILD_REVISION=$(git rev-parse --short=12 HEAD)` to Xcode; the iOS packaging script stamps this automatically and marks an uncommitted tree `-dirty`.

`scripts/release-apple.sh VERSION` runs steps 1–3 from a clean checkout (native core, shared framework, project, IPA, unsigned Apple silicon and Intel Mac archives with their dSYMs, two DMGs, manifest) into `build/release`. The **Release** and **Nightly** GitHub workflows run the same script in parts (`--part`): `.github/workflows/apple-build.yml` builds the Intel app on a second machine alongside the rest and opens it on an Intel Mac, and nothing is published unless all of that passes. Release notes live in `release-notes/VERSION.md`; `scripts/release-body.sh` adds the list of which file is for which device, so do not write one there.

Start a nightly from the Nightly branch, not by pushing a tag: `gh workflow run nightly.yml --ref Nightly -f version=VERSION -f mode=publish`. The workflow creates the `nightly-vVERSION` tag. The files in `.github/workflows` must be the same on `main`, or GitHub refuses to let the workflow create the release; the run checks this first. GitHub lets a run use only the caches of its own branch or tag and of `main`, so one started by a new tag builds everything from nothing. For the same reason a stable release is quicker when started from `main` in the Actions tab than by pushing its `v*` tag.

1. Generate the project and frameworks as usual. Archive the unsigned IPA with `scripts/package-ios-ipa.sh VERSION --output-dir build/release`.
2. For the Apple silicon app and again for the Intel one (`scripts/build-mac-intel.sh`), export the Mac Release app with the same build identity and revision, then run `scripts/package-mac-dmg.sh VERSION EXPORT_FOLDER --output-dir build/release`.
3. Run `python3 scripts/prepare-apple-release.py --ipa PATH_TO_IPA --dmg PATH_TO_DMG --intel-dmg PATH_TO_INTEL_DMG --output-dir build/release`. This reads the apps' Info.plists, refuses mismatched identities/revisions, and writes `release.json`, `SHA256.txt` and `INSTALL.md` for exactly those three files. The Intel DMG is listed as `macos-intel`; installed apps accept exactly one `macos` entry. It never uploads anything.
4. Attach the installers and these three metadata files to one draft release. Supply notes identifying the fixes and minimum OS versions. Keep old releases available for recovery, but use `/releases/latest` as the single public entry point.
5. Use the existing Sparkle signing workflow to generate the appcast for the **same** Mac build and DMG. Never hand-edit a signed appcast or publish a different file under an existing signed asset name. Verify installation before marking the paired release latest.

The app reads the latest release and its `release.json` to select the right installer. A malformed manifest cannot cause a fallback to an arbitrary file. Legacy releases without a manifest still show their notes and a unique platform installer, but cannot assert equality or offer a same-version update when the published build number is unknown.

Mac updates use Sparkle's download/signature/replace flow. A manual DMG install is the first-install/recovery path. On iOS the user signs the IPA with their existing signing app and identity; downloading an IPA is not an installation. Preserve `app.bitchord.BitChord` and its data rather than uninstalling first.

The existing private build 12 IPA/DMG are not regenerated or relabelled by this change. No release is published by the scripts above unless the separate, explicit publishing options/workflow are invoked.
