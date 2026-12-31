//! The holder code's fingerprint (`FUGUE_HOLDER_FINGERPRINT`): a hash of everything a PTY holder
//! runs that this crate controls. A server compares a running holder's fingerprint with its own
//! to tell whether restarting the holder would change anything (`outdated`); the binary's
//! revision changes with every build, the holder code rarely.
//!
//! What goes in, erring toward too much: every source file of this crate (the holder modules,
//! and `pty.rs`, `burst.rs` and the rest it is compiled with), its manifest, and the locked
//! versions of the crates it depends on. Not the rest of the server binary: a holder runs only
//! `holder::run` and what it calls.

use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};

fn main() {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let mut files = Vec::new();
    collect(&manifest_dir.join("src"), &mut files);
    files.sort();
    let mut hash = Sha256::new();
    for file in &files {
        let rel = file.strip_prefix(&manifest_dir).unwrap_or(file);
        hash.update(rel.to_string_lossy().as_bytes());
        hash.update([0]);
        hash.update(std::fs::read(file).unwrap_or_default());
        hash.update([0]);
    }
    // The private launch socket also serves the app-server workers. Rotate the
    // host when that implementation changes, even if the PTY protocol hasn't.
    let keeper = manifest_dir.join("../fugue-server/src/app_server/keeper.rs");
    if let Ok(bytes) = std::fs::read(&keeper) {
        hash.update(bytes);
        println!("cargo:rerun-if-changed={}", keeper.display());
    }
    // Windows ownership and pipe transport live beside the server handoff.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        for source in ["windows_holder.rs", "windows_holder/host.rs", "windows_holder/shared.rs", "../app_server/keeper_windows.rs", "../app_server/keeper_types.rs"] {
            let path = manifest_dir.join("../fugue-server/src/state").join(source);
            if let Ok(bytes) = std::fs::read(&path) {
                hash.update(bytes);
                println!("cargo:rerun-if-changed={}", path.display());
            }
        }
    }
    let manifest = manifest_dir.join("Cargo.toml");
    hash.update(std::fs::read(&manifest).unwrap_or_default());
    // The locked versions of the crates this one uses (portable-pty, libc, serde…).
    let lock = manifest_dir.join("../../Cargo.lock");
    if let Ok(text) = std::fs::read_to_string(&lock) {
        for package in dependency_versions(&text, &["portable-pty", "libc", "serde", "serde_json", "thiserror", "tracing"]) {
            hash.update(package.as_bytes());
            hash.update([0]);
        }
    }
    let digest = hash.finalize();
    let hex: String = digest.iter().take(8).map(|b| format!("{b:02x}")).collect();
    println!("cargo:rustc-env=FUGUE_HOLDER_FINGERPRINT={hex}");
    println!("cargo:rerun-if-changed=src");
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-changed=../../Cargo.lock");
}

fn collect(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect(&path, out);
        } else if path.extension().is_some_and(|e| e == "rs") {
            out.push(path);
        }
    }
}

/// `name@version` for each locked package named in `names` (every version, sorted).
fn dependency_versions(lock: &str, names: &[&str]) -> Vec<String> {
    let mut found = Vec::new();
    let mut name: Option<&str> = None;
    for line in lock.lines() {
        if line.starts_with("[[package]]") {
            name = None;
        } else if let Some(n) = line.strip_prefix("name = ") {
            name = Some(n.trim_matches('"'));
        } else if let (Some(n), Some(v)) = (name, line.strip_prefix("version = ")) {
            if names.contains(&n) {
                found.push(format!("{n}@{}", v.trim_matches('"')));
            }
        }
    }
    found.sort();
    found
}
