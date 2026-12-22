use std::{env, path::Path, process::Command};
fn main() {
    let target = env::var("TARGET").unwrap();
    if target.ends_with("windows-msvc") {
        println!("cargo:rustc-link-arg-bin=main=/STACK:8388608");
    }
    if !target.ends_with("apple-darwin") {
        return;
    }
    let mut dir = Path::new("ray");
    if !dir.is_dir() {
        dir = Path::new("../../package/src/hop/native/ray");
    }
    for file in ["metal.mm", "thunder_ray.h"] {
        println!("cargo:rerun-if-changed={}", dir.join(file).display());
    }
    let out = Path::new(&env::var_os("OUT_DIR").unwrap()).join("ray.o");
    let arch = if target.starts_with("aarch64") {
        "arm64"
    } else {
        "x86_64"
    };
    let status = Command::new("xcrun")
        .args([
            "--sdk",
            "macosx",
            "clang++",
            "-arch",
            arch,
            "-fobjc-arc",
            "-std=c++20",
            "-mmacosx-version-min=14",
            "-c",
        ])
        .arg(dir.join("metal.mm"))
        .arg("-o")
        .arg(&out)
        .status()
        .expect("Install Xcode Command Line Tools to build the Metal bridge");
    assert!(status.success(), "Metal bridge compilation failed");
    println!("cargo:rustc-link-arg={}", out.display());
    for lib in ["framework=Metal", "framework=Foundation", "objc", "c++"] {
        println!("cargo:rustc-link-lib={lib}");
    }
}
