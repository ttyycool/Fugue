use std::env;
use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    // Default to <repo_root>/.cache/ghostty-vt
    let ghostty_dir = env::var("FUGUE_GHOSTTY_VT_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| manifest_dir.join("../../../.cache/ghostty-vt"));

    let include_dir = ghostty_dir.join("include");
    let lib_dir = ghostty_dir.join("lib");

    println!("cargo:rerun-if-env-changed=FUGUE_GHOSTTY_VT_DIR");
    println!("cargo:rerun-if-env-changed=FUGUE_GHOSTTY_STATIC");
    println!("cargo:rerun-if-changed=c_shim/fugue_vt_shim.c");
    println!("cargo:rerun-if-changed=c_shim/fugue_vt_shim.h");

    let link_static = env::var("FUGUE_GHOSTTY_STATIC").ok().as_deref() == Some("1");
    let mut build = cc::Build::new();
    build
        .file("c_shim/fugue_vt_shim.c")
        .include("c_shim")
        .include(&include_dir)
        .std("c11")
        .warnings(true);
    if link_static {
        build.define("GHOSTTY_STATIC", None);
    }
    build.compile("fugue_vt_shim");

    println!("cargo:rustc-link-search=native={}", lib_dir.display());
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if link_static {
        if target_os == "windows" {
            if lib_dir.join("ghostty-vt-static.lib").exists() {
                println!("cargo:rustc-link-lib=static:+verbatim=ghostty-vt-static.lib");
            } else {
                println!("cargo:rustc-link-lib=static=ghostty-vt-static");
            }
            println!("cargo:rustc-link-lib=dylib=ntdll");
            println!("cargo:rustc-link-lib=dylib=ws2_32");
        } else {
            println!("cargo:rustc-link-lib=static=ghostty-vt");
        }
        if target_os == "macos" {
            println!("cargo:rustc-link-lib=c++");
        } else if target_os == "linux" && target_env != "musl" {
            println!("cargo:rustc-link-lib=stdc++");
        }
    } else {
        println!("cargo:rustc-link-lib=dylib=ghostty-vt");
        if target_os == "macos" {
            println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../Frameworks");
            println!("cargo:rustc-link-arg=-Wl,-rpath,{}", lib_dir.display());
        } else if target_os == "linux" {
            println!("cargo:rustc-link-arg=-Wl,-rpath,$ORIGIN/../lib");
            println!("cargo:rustc-link-arg=-Wl,-rpath,{}", lib_dir.display());
        }
    }
}
