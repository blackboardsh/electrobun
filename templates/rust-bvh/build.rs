use std::{env, path::Path};
fn main() {
    let target = env::var("TARGET").unwrap();
    if target.ends_with("windows-msvc") {
        println!("cargo:rustc-link-arg-bin=main=/STACK:8388608");
    }
    let dir = if Path::new("ray").is_dir() {
        Path::new("ray")
    } else {
        Path::new("../../package/src/hop/native/ray")
    };
    println!("cargo:rerun-if-changed={}", dir.display());
    let mut build = cc::Build::new();
    build.cpp(true).std("c++17").warnings(false);
    if target.ends_with("apple-darwin") {
        build
            .file(dir.join("metal.mm"))
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=14");
        for lib in ["framework=Metal", "framework=Foundation", "objc"] {
            println!("cargo:rustc-link-lib={lib}");
        }
    } else {
        build.file(dir.join("bvh.cpp"));
        if target.contains("linux") {
            println!("cargo:rustc-link-lib=dl");
        }
    }
    build.compile("thunder_bvh");
}
