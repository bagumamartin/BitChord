use sha2::{Digest, Sha256};
fn main() {
    println!("cargo:rerun-if-changed=vendor/soxr-0.1.3");
    println!("cargo:rerun-if-changed=vendor/ggml");
    println!("cargo:rerun-if-changed=src/lyrics/lyrics_ggml.h");
    println!("cargo:rerun-if-changed=src/lyrics/lyrics_ggml.cpp");
    println!("cargo:rerun-if-changed=src");
    println!("cargo:rerun-if-changed=Cargo.lock");
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-changed=build.rs");
    // HEAD is usually a symbolic ref whose file does not change on commit.
    // Track the resolved branch ref too, including in managed worktrees, so
    // a release cannot carry an old commit label with newer source code.
    let mut git_paths = vec!["HEAD".to_owned()];
    if let Ok(branch) = std::process::Command::new("git")
        .args(["symbolic-ref", "-q", "HEAD"])
        .output()
    {
        if branch.status.success() {
            git_paths.push(String::from_utf8_lossy(&branch.stdout).trim().to_owned());
        }
    }
    git_paths.push("packed-refs".to_owned());
    for path in git_paths {
        if let Ok(result) = std::process::Command::new("git")
            .args(["rev-parse", "--git-path", &path])
            .output()
        {
            let path = String::from_utf8_lossy(&result.stdout);
            let path = path.trim();
            if result.status.success() && std::path::Path::new(path).exists() {
                println!("cargo:rerun-if-changed={path}");
            }
        }
    }
    println!("cargo:rerun-if-changed=src/decode/apple_aac.c");
    let target = std::env::var("TARGET").unwrap();
    let mut cfg = cmake::Config::new("vendor/soxr-0.1.3");
    for key in [
        "BUILD_SHARED_LIBS",
        "BUILD_TESTS",
        "BUILD_EXAMPLES",
        "BUILD_LSR_TESTS",
        "WITH_OPENMP",
        "WITH_LSR_BINDINGS",
        "WITH_PFFFT",
        "WITH_CR32S",
        "WITH_CR64S",
    ] {
        cfg.define(key, "OFF");
    }
    // Match the application's minimum deployment targets for every slice.
    if target.contains("apple") {
        cfg.define(
            "CMAKE_OSX_DEPLOYMENT_TARGET",
            if target.contains("ios") {
                "18.0"
            } else {
                "15.0"
            },
        );
        if target.contains("ios") {
            let sdk = if target.contains("sim") {
                "iphonesimulator"
            } else {
                "iphoneos"
            };
            let output = std::process::Command::new("xcrun")
                .args(["--sdk", sdk, "--show-sdk-path"])
                .output()
                .expect("xcrun SDK");
            assert!(output.status.success());
            cfg.define("CMAKE_SYSTEM_NAME", "iOS");
            cfg.define(
                "CMAKE_OSX_SYSROOT",
                String::from_utf8(output.stdout).unwrap().trim(),
            );
            cfg.define("CMAKE_OSX_ARCHITECTURES", "arm64");
        } else {
            // Cross-compiled for Intel on Apple silicon, so name the slice.
            cfg.define(
                "CMAKE_OSX_ARCHITECTURES",
                if target.starts_with("x86_64") {
                    "x86_64"
                } else {
                    "arm64"
                },
            );
        }
    }
    cfg.define("CMAKE_POLICY_VERSION_MINIMUM", "3.5");
    let dst = cfg.build();
    println!("cargo:rustc-link-search=native={}/lib", dst.display());
    println!("cargo:rustc-link-lib=static=soxr");

    // Build minimal vendored ggml (CPU + Metal on Apple Silicon) for the
    // zero-copy mmap wav2vec2 lyrics aligner.
    let use_metal = target == "aarch64-apple-darwin" || target == "aarch64-apple-ios";
    let mut gcfg = cmake::Config::new("vendor/ggml");
    gcfg.profile("Release")
        .define("BUILD_SHARED_LIBS", "OFF")
        .define("GGML_METAL", if use_metal { "ON" } else { "OFF" })
        .define("GGML_METAL_EMBED_LIBRARY", if use_metal { "ON" } else { "OFF" })
        .define("GGML_BLAS", "OFF")
        .define("GGML_OPENMP", "OFF")
        .define("GGML_NATIVE", "OFF")
        .define("GGML_BUILD_TESTS", "OFF")
        .define("GGML_BUILD_EXAMPLES", "OFF");
    if target.contains("apple") {
        gcfg.define(
            "CMAKE_OSX_DEPLOYMENT_TARGET",
            if target.contains("ios") { "18.0" } else { "15.0" },
        );
        if target.contains("ios") {
            let sdk = if target.contains("sim") {
                "iphonesimulator"
            } else {
                "iphoneos"
            };
            let output = std::process::Command::new("xcrun")
                .args(["--sdk", sdk, "--show-sdk-path"])
                .output()
                .expect("xcrun SDK");
            assert!(output.status.success());
            gcfg.define("CMAKE_SYSTEM_NAME", "iOS");
            gcfg.define(
                "CMAKE_OSX_SYSROOT",
                String::from_utf8(output.stdout).unwrap().trim(),
            );
            gcfg.define("CMAKE_OSX_ARCHITECTURES", "arm64");
        } else {
            gcfg.define(
                "CMAKE_OSX_ARCHITECTURES",
                if target.starts_with("x86_64") { "x86_64" } else { "arm64" },
            );
        }
    }
    let gdst = gcfg.build();
    println!("cargo:rustc-link-search=native={}/lib", gdst.display());
    println!("cargo:rustc-link-search=native={}/build/src", gdst.display());
    println!("cargo:rustc-link-search=native={}/build/src/ggml-metal", gdst.display());
    println!("cargo:rustc-link-lib=static=ggml");
    println!("cargo:rustc-link-lib=static=ggml-cpu");
    if use_metal {
        println!("cargo:rustc-link-lib=static=ggml-metal");
    }
    println!("cargo:rustc-link-lib=static=ggml-base");

    let mut lcc = cc::Build::new();
    lcc.cpp(true)
        .file("src/lyrics/lyrics_ggml.cpp")
        .include("vendor/ggml/include")
        .include("src/lyrics")
        .flag("-std=c++17")
        .flag("-fvisibility=hidden");
    if use_metal {
        lcc.define("GGML_USE_METAL", None);
    }
    lcc.compile("bitchord_lyrics_ggml");
    if use_metal {
        for framework in ["Metal", "MetalKit", "Foundation"] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
    if target.contains("apple") {
        cc::Build::new()
            .file("src/decode/apple_aac.c")
            .flag("-fvisibility=hidden")
            .compile("bitchord_apple_aac");
        println!("cargo:rustc-link-lib=framework=AudioToolbox");
        println!("cargo:rustc-link-lib=framework=Accelerate");
    }
    if target.ends_with("apple-darwin") {
        println!("cargo:rerun-if-changed=src/apple_spatial_output.m");
        cc::Build::new()
            .file("src/apple_spatial_output.m")
            .flag("-fobjc-arc")
            .flag("-fvisibility=hidden")
            .compile("bitchord_apple_spatial_output");
        for framework in ["AVFoundation", "CoreMedia", "Foundation"] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
    let revision = std::process::Command::new("git")
        .args(["rev-parse", "--short=12", "HEAD"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .unwrap_or_else(|| "unknown".into());
    fn files(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
        for e in std::fs::read_dir(dir).unwrap() {
            let p = e.unwrap().path();
            if p.is_dir() {
                files(&p, out);
            } else {
                out.push(p);
            }
        }
    }
    let mut paths = Vec::new();
    files(std::path::Path::new("src"), &mut paths);
    for path in ["Cargo.lock", "Cargo.toml", "build.rs"] {
        paths.push(path.into());
    }
    files(std::path::Path::new("vendor/soxr-0.1.3"), &mut paths);
    paths.sort();
    let mut hash = Sha256::new();
    for path in paths {
        hash.update(path.to_string_lossy().as_bytes());
        hash.update(std::fs::read(path).unwrap());
    }
    // sha2 0.11: the digest output is `hybrid_array::Array` which does not
    // implement `LowerHex`; encode the bytes manually.
    let digest_bytes = hash.finalize();
    let digest: String = digest_bytes.iter().map(|b| format!("{b:02x}")).collect();
    println!(
        "cargo:rustc-env=BITCHORD_CORE_REVISION={revision}+{}",
        &digest[..12]
    );
}
