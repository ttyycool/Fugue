use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

fn compile_windows_resources(manifest_dir: &Path, bin: &str) {
    let res_dir = manifest_dir.join("resources");
    let rc_file = res_dir.join(format!("{bin}.rc"));
    let ico_file = res_dir.join("fugue-server.ico");
    let app_manifest = res_dir.join("fugue-server.manifest");

    println!("cargo:rerun-if-env-changed=FUGUE_ZIG_BIN");
    println!("cargo:rerun-if-changed={}", rc_file.display());
    println!("cargo:rerun-if-changed={}", ico_file.display());
    println!("cargo:rerun-if-changed={}", app_manifest.display());

    if !rc_file.exists() {
        return;
    }

    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let out_res = out_dir.join(format!("{bin}.res"));

    // 1) Prefer Zig's built-in drop-in resource compiler (`zig rc`) when available
    //    (used by macOS/Linux cross-builds and works identically on Windows).
    let zig_candidates: Vec<String> = env::var("FUGUE_ZIG_BIN")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .into_iter()
        .chain(std::iter::once("zig".to_string()))
        .collect();

    for zig in &zig_candidates {
        if let Ok(status) = Command::new(zig)
            .arg("rc")
            .arg("/fo")
            .arg(&out_res)
            .arg("/i")
            .arg(&res_dir)
            .arg("--")
            .arg(&rc_file)
            .status()
        {
            if status.success() && out_res.exists() {
                println!("cargo:rustc-link-arg-bin={bin}={}", out_res.display());
                return;
            }
        }
    }

    // 2) Fallback to native Windows SDK `rc.exe`
    if let Ok(status) = Command::new("rc.exe")
        .arg("/nologo")
        .arg("/fo")
        .arg(&out_res)
        .arg("/i")
        .arg(&res_dir)
        .arg(&rc_file)
        .status()
    {
        if status.success() && out_res.exists() {
            println!("cargo:rustc-link-arg-bin={bin}={}", out_res.display());
            return;
        }
    }

    // 3) Fallback to MinGW `windres`
    let out_obj = out_dir.join(format!("{bin}-res.o"));
    for tool in ["x86_64-w64-mingw32-windres", "windres"] {
        if let Ok(status) = Command::new(tool)
            .arg("-I")
            .arg(&res_dir)
            .arg("-i")
            .arg(&rc_file)
            .arg("-O")
            .arg("coff")
            .arg("-o")
            .arg(&out_obj)
            .status()
        {
            if status.success() && out_obj.exists() {
                println!("cargo:rustc-link-arg-bin={bin}={}", out_obj.display());
                return;
            }
        }
    }

    println!(
        "cargo:warning=Could not compile Windows icon resource ({}); {bin}.exe will have no embedded icon",
        rc_file.display()
    );
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let ghostty_dir = env::var("FUGUE_GHOSTTY_VT_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| manifest_dir.join("../../../.cache/ghostty-vt"));
    let lib_dir = ghostty_dir.join("lib");

    println!("cargo:rerun-if-env-changed=FUGUE_GHOSTTY_VT_DIR");
    println!("cargo:rerun-if-env-changed=FUGUE_GHOSTTY_STATIC");
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let link_static = env::var("FUGUE_GHOSTTY_STATIC").ok().as_deref() == Some("1");
    if !link_static {
        if target_os == "macos" {
            println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../Frameworks");
            // The server runs from `Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS`
            // (its own TCC identity, see `permissions_rpc`): Fugue.app's Frameworks from there.
            println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../../../../Frameworks");
            println!("cargo:rustc-link-arg=-Wl,-rpath,{}", lib_dir.display());
        } else if target_os == "linux" {
            println!("cargo:rustc-link-arg=-Wl,-rpath,$ORIGIN/../lib");
            println!("cargo:rustc-link-arg=-Wl,-rpath,{}", lib_dir.display());
        }
    }

    if target_os == "windows" {
        compile_windows_resources(&manifest_dir, "fugue-server");
        compile_windows_resources(&manifest_dir, "fugue-host");
    }
}
