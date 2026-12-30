use super::*;
use std::time::{Duration, Instant, SystemTime};

fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("fugue-fs-{tag}-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    // Canonical: macOS' temp dir is behind /var → /private/var. As clients name it: Windows'
    // canonical paths start with `\\?\`.
    PathBuf::from(path_string(&std::fs::canonicalize(&dir).unwrap()))
}

fn set_mtime(path: &Path, secs_ago: u64) {
    let t = SystemTime::now() - Duration::from_secs(secs_ago);
    std::fs::File::options().write(true).open(path).unwrap().set_modified(t).unwrap();
}

#[test]
fn feature_is_listed() {
    assert!(crate::state::SERVER_FEATURES.contains(&FEATURE));
    assert_eq!(FEATURE, "fs.dirs");
    for m in ["fs.dir_info", "fs.list_dirs", "fs.recent_dirs", "fs.make_dir"] {
        assert!(handles(m), "{m}");
    }
    assert!(!handles("fs.read_file"));
}

#[test]
fn tilde_and_relative_paths_resolve_against_the_given_home() {
    let home = Path::new("/home/dev");
    assert_eq!(expand_path("~", Some(home)).unwrap(), PathBuf::from("/home/dev"));
    assert_eq!(expand_path("  ~/proj  ", Some(home)).unwrap(), PathBuf::from("/home/dev/proj"));
    assert_eq!(expand_path("~/a/../b/./c/", Some(home)).unwrap(), PathBuf::from("/home/dev/b/c"));
    assert_eq!(expand_path("work/x", Some(home)).unwrap(), PathBuf::from("/home/dev/work/x"));
    assert_eq!(expand_path("/srv/app/", Some(home)).unwrap(), PathBuf::from("/srv/app"));
    assert_eq!(expand_path("/../..", Some(home)).unwrap(), PathBuf::from("/"));
    assert!(expand_path("~", None).is_err(), "no home to resolve ~ against");
    assert!(expand_path("   ", Some(home)).is_err());
    // An absolute path needs no home.
    assert_eq!(expand_path("/tmp/x", None).unwrap(), PathBuf::from("/tmp/x"));
}

#[test]
fn dir_info_tells_missing_file_and_folder_apart() {
    let root = scratch("info");
    let file = root.join("notes.txt");
    std::fs::write(&file, "x").unwrap();

    let info = dir_info(&root);
    assert_eq!(info["path"], json!(path_string(&root)));
    assert_eq!((info["exists"].clone(), info["is_dir"].clone(), info["readable"].clone()), (json!(true), json!(true), json!(true)));

    let missing = dir_info(&root.join("nope"));
    assert_eq!((missing["exists"].clone(), missing["is_dir"].clone(), missing["readable"].clone()), (json!(false), json!(false), json!(false)));

    let f = dir_info(&file);
    assert_eq!((f["exists"].clone(), f["is_dir"].clone()), (json!(true), json!(false)));
    let _ = std::fs::remove_dir_all(&root);
}

#[cfg(unix)]
#[test]
fn an_unreadable_folder_says_so() {
    use std::os::unix::fs::PermissionsExt;
    if unsafe { libc::geteuid() } == 0 {
        return; // root reads everything
    }
    let root = scratch("unreadable");
    let locked = root.join("locked");
    std::fs::create_dir(&locked).unwrap();
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000)).unwrap();
    let info = dir_info(&locked);
    assert_eq!((info["exists"].clone(), info["is_dir"].clone(), info["readable"].clone()), (json!(true), json!(true), json!(false)));
    let err = required_cwd(&json!({ "cwd": path_string(&locked), "require_cwd": true })).unwrap_err().to_string();
    assert!(err.starts_with("cwd_unreadable: "), "{err}");
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o755)).unwrap();
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn list_dirs_completes_folder_names_only() {
    let root = scratch("list");
    for d in ["alpha", "Apple", "beta", ".hidden", ".config"] {
        std::fs::create_dir(root.join(d)).unwrap();
    }
    std::fs::write(root.join("afile.txt"), "x").unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(root.join("beta"), root.join("blink")).unwrap();

    let (all, truncated) = list_dirs(&root, "", 50).unwrap();
    let mut expected = vec!["alpha", "Apple", "beta"];
    if cfg!(unix) {
        expected.push("blink");
    }
    assert_eq!(all, expected, "folders only (a symlinked one too), hidden ones left out");
    assert!(!truncated);

    // Case-insensitive, exact case first.
    assert_eq!(list_dirs(&root, "a", 50).unwrap().0, vec!["alpha", "Apple"]);
    assert_eq!(list_dirs(&root, "A", 50).unwrap().0, vec!["Apple", "alpha"]);
    // A dot asks for hidden folders.
    assert_eq!(list_dirs(&root, ".", 50).unwrap().0, vec![".config", ".hidden"]);
    assert_eq!(list_dirs(&root, ".h", 50).unwrap().0, vec![".hidden"]);
    // Capped.
    let (one, truncated) = list_dirs(&root, "", 1).unwrap();
    assert_eq!(one, vec!["alpha"]);
    assert!(truncated);
    // Not a folder.
    assert!(list_dirs(&root.join("afile.txt"), "", 10).is_err());
    assert!(list_dirs(&root.join("missing"), "", 10).is_err());
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn make_dir_creates_parents_and_refuses_a_file() {
    let root = scratch("mkdir");
    let deep = root.join("a/b/c");
    let info = make_dir(&deep).unwrap();
    assert_eq!(info["is_dir"], json!(true));
    assert_eq!(info["path"], json!(path_string(&deep)));
    assert!(deep.is_dir());
    // Again: nothing to do.
    assert_eq!(make_dir(&deep).unwrap()["is_dir"], json!(true));
    let file = root.join("f");
    std::fs::write(&file, "x").unwrap();
    assert!(make_dir(&file).unwrap_err().to_string().contains("not a folder"));
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn require_cwd_refuses_a_missing_folder_and_changes_nothing_without_it() {
    let root = scratch("require");
    let missing = path_string(&root.join("gone"));
    let file = root.join("f");
    std::fs::write(&file, "x").unwrap();

    // Without require_cwd: the folder as given, as before (the server starts in home).
    assert_eq!(required_cwd(&json!({ "cwd": missing })).unwrap(), Some(missing.clone()));
    assert_eq!(required_cwd(&json!({ "cwd": missing, "require_cwd": false })).unwrap(), Some(missing.clone()));
    assert_eq!(required_cwd(&json!({})).unwrap(), None);
    assert_eq!(required_cwd(&json!({ "cwd": "" })).unwrap(), Some(String::new()), "as given");
    assert_eq!(required_cwd(&json!({ "cwd": "", "require_cwd": true })).unwrap(), Some(String::new()));

    let err = required_cwd(&json!({ "cwd": missing, "require_cwd": true })).unwrap_err().to_string();
    assert_eq!(err, format!("cwd_missing: {missing}"));
    let err = required_cwd(&json!({ "cwd": path_string(&file), "require_cwd": true })).unwrap_err().to_string();
    assert!(err.starts_with("cwd_not_dir: "), "{err}");
    let ok = required_cwd(&json!({ "cwd": format!("{}/./", path_string(&root)), "require_cwd": true })).unwrap();
    assert_eq!(ok, Some(path_string(&root)));
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn recent_dirs_merge_newest_first_existing_only_once_each() {
    let root = scratch("merge");
    let a = root.join("a");
    let b = root.join("b");
    std::fs::create_dir_all(&a).unwrap();
    std::fs::create_dir_all(&b).unwrap();
    let s = |p: &Path| path_string(p);
    let merged = merge_recent(
        vec![
            RecentDir { path: s(&a), used_at_ms: 10, source: "server" },
            RecentDir { path: format!("{}/", s(&b)), used_at_ms: 20, source: "claude" },
            RecentDir { path: s(&root.join("gone")), used_at_ms: 99, source: "codex" },
            RecentDir { path: s(&a), used_at_ms: 30, source: "codex" },
            RecentDir { path: "relative/x".into(), used_at_ms: 50, source: "codex" },
        ],
        10,
    );
    assert_eq!(
        merged.iter().map(|d| (d.path.clone(), d.used_at_ms, d.source)).collect::<Vec<_>>(),
        vec![(s(&a), 30, "codex"), (s(&b), 20, "claude")],
        "deduplicated (newest use kept, trailing slash folded), missing and relative left out"
    );
    assert_eq!(merge_recent(merged.clone(), 1).len(), 1);
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn the_server_keeps_the_folders_its_sessions_started_in() {
    let state_dir = scratch("keep");
    let work = scratch("keep-work");
    note_started_dir(&state_dir, Some(&path_string(&work)), &work);
    // Started in home because the folder asked for was missing: not kept.
    note_started_dir(&state_dir, Some("/definitely/not/here"), Path::new("/Users/someone"));
    note_started_dir(&state_dir, None, &work);
    let kept = load_recent(&state_dir);
    assert_eq!(kept.len(), 1);
    assert_eq!(kept[0].0, path_string(&work));

    // Newest first, each once, at most 50.
    std::fs::remove_file(state_dir.join(RECENT_FILE)).unwrap();
    let many: Vec<String> = (0..60).map(|i| format!("/p/{i}")).collect();
    for (i, p) in many.iter().enumerate() {
        note_recent_dirs(&state_dir, &[p.clone()], 1_000 + i as i64);
    }
    note_recent_dirs(&state_dir, &["/p/10".to_string()], 5_000);
    let kept = load_recent(&state_dir);
    assert_eq!(kept.len(), RECENT_KEEP);
    assert_eq!(kept[0], ("/p/10".to_string(), 5_000));
    assert_eq!(kept[1].0, "/p/59");
    assert_eq!(kept.iter().filter(|(p, _)| p == "/p/10").count(), 1);
    let _ = std::fs::remove_dir_all(&state_dir);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn agent_histories_give_their_latest_folders() {
    let home = scratch("hist-home");
    let older = scratch("hist-older");
    let newer = scratch("hist-newer");
    let codex_dir = scratch("hist-codex");

    // Claude Code: the first record may carry no cwd (a summary); the next one does.
    let p1 = home.join(".claude/projects/-older");
    let p2 = home.join(".claude/projects/-newer");
    std::fs::create_dir_all(&p1).unwrap();
    std::fs::create_dir_all(&p2).unwrap();
    let log1 = p1.join("s1.jsonl");
    let log2 = p2.join("s2.jsonl");
    std::fs::write(&log1, format!("{{\"type\":\"summary\"}}\n{{\"type\":\"user\",\"cwd\":{}}}\n", json!(path_string(&older)))).unwrap();
    std::fs::write(&log2, format!("{{\"type\":\"user\",\"cwd\":{}}}\n", json!(path_string(&newer)))).unwrap();
    set_mtime(&log1, 3_600);
    set_mtime(&log2, 60);
    let deadline = Instant::now() + Duration::from_secs(5);
    let claude = claude_history_dirs(&home, deadline);
    assert_eq!(claude.iter().map(|d| d.path.clone()).collect::<Vec<_>>(), vec![path_string(&newer), path_string(&older)]);
    assert!(claude.iter().all(|d| d.source == "claude"));

    // Codex: sessions/YYYY/MM/DD/rollout-*.jsonl, session_meta.cwd.
    let day = codex_dir.join("sessions/2026/12/10");
    std::fs::create_dir_all(&day).unwrap();
    let rollout = day.join("rollout-2026-12-10T10-00-00-abc.jsonl");
    std::fs::write(
        &rollout,
        format!("{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"t1\",\"cwd\":{}}}}}\n", json!(path_string(&older))),
    )
    .unwrap();
    let codex = codex_history_dirs(&codex_dir, deadline);
    assert_eq!(codex.len(), 1);
    assert_eq!((codex[0].path.clone(), codex[0].source), (path_string(&older), "codex"));

    // Out of time: nothing is read.
    assert!(claude_history_dirs(&home, Instant::now() - Duration::from_millis(1)).is_empty());

    // All of it together: live terminals first, then by last use; the live folder is kept.
    let state_dir = scratch("hist-state");
    let live = scratch("hist-live");
    let dirs = recent_dirs(&state_dir, &[path_string(&live)], Some(&home), 10);
    // Only this test's folders (a CODEX_HOME set on this machine may add its own).
    let paths: Vec<String> = dirs
        .iter()
        .map(|d| d["path"].as_str().unwrap().to_string())
        .filter(|p| p.contains("fugue-fs-hist-"))
        .collect();
    assert_eq!(paths, vec![path_string(&live), path_string(&newer), path_string(&older)]);
    assert_eq!(dirs[0]["source"], json!("session"));
    assert_eq!(load_recent(&state_dir)[0].0, path_string(&live));

    for d in [&home, &older, &newer, &codex_dir, &state_dir, &live] {
        let _ = std::fs::remove_dir_all(d);
    }
}

#[test]
fn web_shell_dirs_sort_like_finder_and_never_fail_on_a_missing_folder() {
    use std::cmp::Ordering;
    assert_eq!(natural_cmp("v2", "v10"), Ordering::Less);
    assert_eq!(natural_cmp("Beta", "alpha"), Ordering::Greater);
    assert_eq!(natural_cmp("file007", "file7"), Ordering::Less, "equal numbers fall back to the bytes");
    assert_eq!(natural_cmp("a", "ab"), Ordering::Less);

    let dir = scratch("webdirs");
    for name in ["v10", "v2", "Beta", "alpha", ".hidden", "v1"] {
        std::fs::create_dir_all(dir.join(name)).unwrap();
    }
    std::fs::write(dir.join("vfile"), b"x").unwrap();
    let path = dir.to_string_lossy().into_owned();
    let all = web_shell_dirs(&path, "").unwrap();
    assert_eq!(all["dirs"], json!(["alpha", "Beta", "v1", "v2", "v10"]));
    assert_eq!((all["exists"].as_bool(), all["is_dir"].as_bool()), (Some(true), Some(true)));
    assert_eq!(all["path"], path.as_str());
    assert!(!all["home"].as_str().unwrap_or("").is_empty());
    assert_eq!(web_shell_dirs(&path, "V").unwrap()["dirs"].clone(), json!(["v1", "v2", "v10"]));
    assert_eq!(web_shell_dirs(&path, ".").unwrap()["dirs"].clone(), json!([".hidden"]));
    // Insert Path: the other entries, by the same prefix rule.
    std::fs::write(dir.join("File 2"), b"x").unwrap();
    std::fs::write(dir.join(".dotfile"), b"x").unwrap();
    assert_eq!(all["files"], json!(["vfile"]));
    assert_eq!(web_shell_dirs(&path, "").unwrap()["files"].clone(), json!(["File 2", "vfile"]));
    assert_eq!(web_shell_dirs(&path, "f").unwrap()["files"].clone(), json!(["File 2"]));
    assert_eq!(web_shell_dirs(&path, ".").unwrap()["files"].clone(), json!([".dotfile"]));
    let missing = web_shell_dirs(&format!("{path}/nope"), "").unwrap();
    assert_eq!((missing["exists"].as_bool(), missing["is_dir"].as_bool()), (Some(false), Some(false)));
    assert_eq!(missing["dirs"], json!([]));
    assert_eq!(missing["files"], json!([]));
    let file = web_shell_dirs(&format!("{path}/vfile"), "").unwrap();
    assert_eq!((file["exists"].as_bool(), file["is_dir"].as_bool(), file["dirs"].clone()), (Some(true), Some(false), json!([])));
    let _ = std::fs::remove_dir_all(&dir);
}
