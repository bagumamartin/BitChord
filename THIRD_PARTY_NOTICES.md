# Third-party notices

BitChord for Apple platforms is derived from the Android project [BitChord by Kushagra Singh](https://github.com/kushagrasinghx/BitChord), pinned at `7fea3d11` in the `vendor/bitchord-upstream` submodule. The port, Apple-specific implementation, and original additions are Copyright © 2026 Martin BAGUMA. Upstream per-file notices and the upstream GPLv3 license remain in force for material derived from that project.

This inventory describes software and resources included in the Apple app or linked into its frameworks. Development-only test dependencies, build tools, and the uninitialized source-comparison submodule are not runtime app dependencies. The app packages the files in `AppleApp/Resources/AudioLicenses/`; full license texts and source-level notices are also retained in the locations below.

## Main project and derived code

- The project is licensed under GPLv3; the complete text is [`LICENSE`](LICENSE).
- `vendor/innertubex` is vendored at revision `8d6cfd71e7342a3b6741a382d9fc6edf92a1fdde` (v0.14.0). It is GPLv3.
- `vendor/quackjs`, the JavaScript interpreter InnerTubeX runs player scripts in, is vendored at revision `d867d98f9f2562009399cdfecd67e626a086f878` (0.1.4). It is GPL-3.0-only; `vendor/quackjs/THIRD_PARTY_NOTICES.md` covers its test fixtures, which are not shipped.
- Files ported from Orchard in `native-core/src/analyzer/` retain their source headers and AGPL-3.0-or-later terms. [`LICENSES/AGPL-3.0.txt`](LICENSES/AGPL-3.0.txt) contains the license text. AGPLv3 section 13 permits combining AGPLv3-covered code with GPLv3 code into one work: the AGPL terms continue to govern the Orchard-derived part, and the combined work's GPLv3 part remains under GPLv3. Section 13 also describes source access for remote network interaction when that condition applies.
- `native-core/src/sound.rs` ports clarity-filter specifications and preset stage trims from LastWave-native, revision `ec11a430fcf6e7f06bbae450e768d48f1d97d161`; the source header records the attribution. Its GPLv3 license text is bundled as `AppleApp/Resources/AudioLicenses/Lastwave-license.txt`.
- The lyrics animation credit to `binimum/am-lyrics` is preserved from upstream. No separate am-lyrics source or asset is packaged by this Apple port.

## Runtime dependency inventory

| Shipped component | Source / version | License and retained text |
| --- | --- | --- |
| InnerTubeX YouTube Music client | Vendored source revision above | GPLv3; `vendor/innertubex/LICENSE` |
| QuackJS JavaScript interpreter | Vendored source revision above | GPL-3.0-only; `vendor/quackjs/LICENSE` |
| YouTube player solver | yt-dlp/ejs 0.8.0 in `AppleApp/Resources/YouTubeSolver`; bundled JavaScript runs locally in JavaScriptCore | Core: Unlicense; `yt.solver.lib.js` bundles meriyah (ISC) and astring (MIT). Full notices: `AppleApp/Resources/AudioLicenses/yt-ejs-dependencies.txt`; source notices also appear in the JS file. |
| Sparkle updater (macOS only) | Sparkle 2.10.0, pinned in `AppleApp/BitChord.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` | MIT plus included external notices; the complete upstream notice is in `AppleApp/Resources/AudioLicenses/Sparkle-LICENSE.txt`. |
| Shared Kotlin framework | Kotlin Multiplatform; kotlinx serialization 1.13.0 and coroutines 1.11.0; Ktor 3.6.3; KMP-NativeCoroutines 1.0.8 | Apache-2.0; package versions and source sets are listed in `shared/build.gradle.kts` and `vendor/innertubex/build.gradle.kts`. The license text is bundled in `AppleApp/Resources/AudioLicenses/Apache-2.0.txt`; package-specific copyright notices remain with the dependency source distributions. |
| Rust native audio framework | `native-core/Cargo.lock` | The lockfile pins the full graph. Runtime direct dependencies include CPAL 0.18.2; objc2 CoreAudio/CoreFoundation 0.3.2; Symphonia 0.6.1; its Opus adapter 0.3.0 and opusic-sys/libopus 0.7.5; UniFFI 0.33.0; Lofty 0.26.0; ureq 3.x; rten 0.28.0; and ebur128 0.1.10. Transitive packages retain their package-specific source notices. Selected texts are in `LICENSES/third-party/` and `AppleApp/Resources/AudioLicenses/`. |
| libsoxr resampler | Vendored libsoxr 0.1.3 | LGPL-2.1-or-later; `AppleApp/Resources/AudioLicenses/libsoxr-LGPL-2.1.txt`, `libsoxr-notice.txt`, and source `native-core/vendor/soxr-0.1.3/`. The Rust build statically links it; distributors must provide the relinkable application materials and installation information required by LGPL-2.1. |
| EBU R128 measurement | ebur128 0.1.10, pinned in Cargo.lock | MIT; `AppleApp/Resources/AudioLicenses/ebur128-MIT.txt`. |

`native-core/Cargo.lock` pins the Rust dependency graph; crates declare their own license expressions in package metadata and source notices, not in the lockfile. A Cargo metadata resolution for `aarch64-apple-darwin` covered 101 third-party crates. Where a crate offers an `OR` choice, this inventory selects MIT or Apache-2.0; conjunctive terms remain applicable. The selected expression set includes MIT, Apache-2.0, ISC, BSD-3-Clause, MPL-2.0, Unicode-3.0, CDLA-Permissive-2.0, and Zlib. The Apple-targeted graph includes Unicode data, `webpki-roots` 0.26.11 and 1.0.9 under CDLA-Permissive-2.0, and zlib-rs 0.6.7 under the zlib License. Their full texts are bundled in `AppleApp/Resources/AudioLicenses/Cargo-data-licenses.txt` (the ISC terms also appear with the bundled solver dependencies). MPL-2.0-covered Symphonia and UniFFI files remain MPL-covered within the larger GPLv3 work; the full text is in `LICENSES/third-party/MPL-2.0-Symphonia.txt` and `AppleApp/Resources/AudioLicenses/MPL-2.0.txt`. The Opus adapter's selected MIT option and libopus BSD-3-Clause notice are in `LICENSES/third-party/MIT-Symphonia-Opus-Adapter.txt` and `BSD-3-Clause-Opus.txt`. CPAL's Apache-2.0 notice is in `LICENSES/third-party/Apache-2.0-CPAL.txt`; the selected MIT notice for objc2 is in `LICENSES/third-party/MIT-objc2.txt` (the upstream project notes that Apple SDK terms can also apply to SDK-derived bindings). The native framework statically links libsoxr; the repository keeps its full source, build scripts, and pinned dependency specifications so the relinkable application materials can be rebuilt with `scripts/build-native-core.sh` and the Apple app build. The applicable texts are also included in the app's `AudioLicenses` resources.

Ktor, Kotlin, kotlinx, and other transitive dependencies have their own upstream package notices. Their development/test-only artifacts are not included in the shipped Apple framework. The app's source manifests and pinned version files identify the selected release graph; check each package's license metadata and source notice when updating a dependency.

## Models and network-provided resources

- **Beat This! beat/downbeat model:** downloaded on demand from the project's GitHub release asset `model-beat-this-final0-v1`; dynamic int8 quantization of CPJKU's `final0` checkpoint, MIT. The model is optional and is not bundled. Provenance and digest are recorded in `AppleApp/Sources/PlaybackSession/AutomixModelStore.swift`.
- **Beat This! Core ML accelerator:** downloaded on demand from the project's GitHub release asset `model-beat-this-final0-coreml-v1` (`beat_this_final0_coreml.aar`); the same MIT-licensed final0 checkpoint compiled for Core ML and packaged as an Apple Archive. The model is optional, accelerates the beat graph on the CPU and Neural Engine, and is not bundled. Provenance and digest are recorded in `AppleApp/Sources/PlaybackSession/AutomixModelStore.swift`.
- **open-unmix vocal model:** downloaded on demand from the project's GitHub release asset `model-umxhq-vocals-v1` (`vocals_umxhq_int8.onnx`, 23,209,009 B, sha256 `7eba6beb…f21ef`); derived from the MIT-licensed official SigSep `umxhq` vocals checkpoint by Stöter and Liutkus (Zenodo record 3370489, original file `vocals-b62c91ce.pth`). The model is optional and is not bundled. Export and digest details are documented in `AppleApp/Sources/PlaybackSession/AutomixModelStore.swift`. The MIT license text is [`AppleApp/Resources/AudioLicenses/MIT-Model-Weights.txt`](AppleApp/Resources/AudioLicenses/MIT-Model-Weights.txt).
- The app bundles software but no analysis models: all three Automix models are downloaded at runtime. It does not bundle third-party music or song audio.

## Icons, artwork, and translations

- Settings icon assets include Material Icons Rounded, Apache-2.0 (`AppleApp/Resources/AudioLicenses/material-icons.txt`), and Phosphor Icons, MIT (`AppleApp/Resources/AudioLicenses/PhosphorIcons-MIT.txt`). The custom frame-rate/performance icons and Dolby mark adapted from upstream remain subject to upstream notices; Dolby is a trademark of Dolby Laboratories.
- `AppleApp/Resources/Localization/Localizable.xcstrings` contains translations carried over from upstream where the English source strings match. The strings remain part of the GPLv3-derived project and are attributed to the upstream project above.
- The app does not bundle custom font files. Cover exports and device-frame mockups under `artwork/` are repository documentation/marketing assets, not app resources. Their asset provenance and Hoverify usage limits are documented in [`artwork/Sources.md`](artwork/Sources.md).

## In-app acknowledgements

Settings → About → **Open-source licenses** lists the shipped components and provides access to the corresponding license text and upstream notices. The same license files are available in the repository under `LICENSES/` and `AppleApp/Resources/AudioLicenses/`; individual source files retain their own copyright and license headers.

The original Apple port was based on upstream revision `fe198ac0`. The current reference tracks the v1.11.1 source tree.
