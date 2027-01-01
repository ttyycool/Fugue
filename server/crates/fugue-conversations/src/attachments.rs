//! Files a client gives to an agent on the machine this runs on (`attachment.save`): a picture
//! pasted or a file picked on another computer, or on a Web Shell page. Each is kept in a folder of
//! its own and the prompt names its path, which the agent reads as it reads any other file.

use anyhow::{anyhow, bail, ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// The server takes `attachment.save`.
pub const FEATURE: &str = "attachments.v1";
pub const METHOD: &str = "attachment.save";
/// The largest file, in bytes.
pub const MAX_BYTES: usize = 12 * 1024 * 1024;
/// How much of a file `send` puts into one request: with base64 and JSON around it, well under what
/// a relay passes on at once, and a terminal's own traffic goes on between two of them.
const PIECE: usize = 256 * 1024;
/// How long a file stays (removed when the next one comes after that): the agent may read it again
/// later in its turn, and the conversation shows the picture from here.
const KEPT: Duration = Duration::from_secs(7 * 24 * 3600);

/// Where the files are kept. Not Fugue Agents' FugueDeck-pasted, which the Mac app empties at launch.
pub fn dir() -> PathBuf {
    std::env::temp_dir().join("FugueWeb-pasted")
}

/// Keeps `bytes` as a new file called `name`, and returns where.
pub fn save(name: &str, bytes: &[u8]) -> Result<PathBuf> {
    start(&dir(), name, bytes)
}

/// `attachment.save {name, data}` starts a file with the first piece of it (base64) and answers
/// `{path, size}`; `{path, offset, data}` adds the next piece, `offset` being the size so far.
pub fn answer(params: &Value) -> Result<Value> {
    answer_in(&dir(), params)
}

fn answer_in(dir: &Path, params: &Value) -> Result<Value> {
    let text = |key: &str| params.get(key).and_then(Value::as_str);
    let bytes = STANDARD.decode(text("data").ok_or_else(|| anyhow!("data required"))?)?;
    ensure!(!bytes.is_empty(), "empty file");
    let path = match text("path") {
        None => start(dir, text("name").unwrap_or_default(), &bytes)?,
        Some(path) => {
            let offset = params.get("offset").and_then(Value::as_u64).ok_or_else(|| anyhow!("offset required"))?;
            append(dir, Path::new(path), offset, &bytes)?
        }
    };
    let size = std::fs::metadata(&path)?.len();
    Ok(json!({ "path": path.to_string_lossy(), "size": size }))
}

/// Gives a file to another machine, piece by piece: `call` makes one `attachment.save` there.
/// Returns its path on that machine.
pub fn send(name: &str, bytes: &[u8], mut call: impl FnMut(Value) -> Result<Value>) -> Result<String> {
    ensure!(!bytes.is_empty(), "empty file");
    ensure!(bytes.len() <= MAX_BYTES, "the file is too large");
    let mut path: Option<String> = None;
    for (i, piece) in bytes.chunks(PIECE).enumerate() {
        let data = STANDARD.encode(piece);
        let reply = call(match &path {
            None => json!({ "name": name, "data": data }),
            Some(path) => json!({ "path": path, "offset": i * PIECE, "data": data }),
        })?;
        let sent = i * PIECE + piece.len();
        ensure!(reply["size"].as_u64() == Some(sent as u64), "the file did not arrive whole");
        path = Some(reply["path"].as_str().filter(|p| !p.is_empty()).context("no path")?.to_string());
    }
    path.context("no path")
}

fn start(dir: &Path, name: &str, bytes: &[u8]) -> Result<PathBuf> {
    ensure!(bytes.len() <= MAX_BYTES, "the file is too large");
    private_dir(dir)?;
    prune(dir, KEPT);
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let own = dir.join(format!("{:x}-{:04x}", now.as_millis(), (now.subsec_nanos() ^ std::process::id()) as u16));
    private_dir(&own)?;
    let path = own.join(safe_name(name));
    std::fs::OpenOptions::new().write(true).create_new(true).open(&path)?.write_all(bytes)?;
    Ok(path)
}

/// Adds to a file `start` made, never to another one.
fn append(dir: &Path, path: &Path, offset: u64, bytes: &[u8]) -> Result<PathBuf> {
    let real = path.canonicalize()?;
    if real.parent().and_then(Path::parent) != Some(dir.canonicalize()?.as_path()) {
        bail!("not an attachment: {}", path.display());
    }
    let mut file = std::fs::OpenOptions::new().append(true).open(&real)?;
    ensure!(file.metadata()?.len() == offset, "a piece is missing");
    ensure!(offset + bytes.len() as u64 <= MAX_BYTES as u64, "the file is too large");
    file.write_all(bytes)?;
    Ok(path.to_path_buf())
}

/// A folder only this user can look into: on Linux the temporary folder is everyone's.
fn private_dir(path: &Path) -> std::io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(path)
}

/// A file name with no folders and nothing a shell or `@path` would trip on.
pub fn safe_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or("");
    let clean: String = base.chars().map(|c| if c.is_alphanumeric() || "._-".contains(c) { c } else { '-' }).take(80).collect();
    let clean = clean.trim_start_matches('.').to_string();
    if clean.is_empty() { "pasted.png".into() } else { clean }
}

fn prune(dir: &Path, age: Duration) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for e in entries.flatten() {
        let old = e.metadata().and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok()).is_some_and(|d| d > age);
        if old {
            let _ = std::fs::remove_dir_all(e.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Scratch(PathBuf);
    impl Scratch {
        fn new() -> Self {
            Self(std::env::temp_dir().join(format!("fugue-attachments-{}", uuid::Uuid::new_v4())))
        }
    }
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn a_file_arrives_whole_in_pieces_in_a_folder_of_its_own() {
        let dir = Scratch::new();
        let bytes: Vec<u8> = (0..PIECE * 2 + 7).map(|i| (i % 251) as u8).collect();
        let mut calls = 0;
        let mut give = |name: &str| {
            send(name, &bytes, |params| {
                calls += 1;
                answer_in(&dir.0, &params)
            })
            .unwrap()
        };
        let (one, two) = (give("../shot 1.png"), give("../shot 1.png"));
        assert_eq!(calls, 6);
        assert_ne!(one, two, "the same name twice");
        for path in [&one, &two] {
            assert!(path.ends_with("shot-1.png") && Path::new(path).starts_with(&dir.0), "{path}");
            assert_eq!(std::fs::read(path).unwrap(), bytes);
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&dir.0).unwrap().permissions().mode() & 0o777, 0o700);
        }
    }

    #[test]
    fn a_piece_goes_only_where_it_belongs() {
        let dir = Scratch::new();
        let data = STANDARD.encode(b"abc");
        let path = answer_in(&dir.0, &json!({ "name": "a.png", "data": data })).unwrap()["path"].as_str().unwrap().to_string();
        // Twice, or out of order.
        assert!(answer_in(&dir.0, &json!({ "path": path, "offset": 0, "data": data })).is_err());
        assert!(answer_in(&dir.0, &json!({ "path": path, "data": data })).is_err());
        // Any other file of this machine.
        let other = dir.0.join("notes.txt");
        std::fs::write(&other, "").unwrap();
        for outside in [other.to_string_lossy().into_owned(), format!("{path}/../../notes.txt")] {
            assert!(answer_in(&dir.0, &json!({ "path": outside, "offset": 0, "data": data })).is_err(), "{outside}");
        }
        assert_eq!(std::fs::read(&path).unwrap(), b"abc");
        assert!(answer_in(&dir.0, &json!({ "name": "a.png", "data": "" })).is_err());
        assert!(send("a.png", &vec![0; MAX_BYTES + 1], |_| unreachable!()).is_err());
        // A server that lost a piece.
        assert!(send("a.png", b"abc", |_| Ok(json!({ "path": "/x", "size": 1 }))).is_err());
    }

    #[test]
    fn names_hold_nothing_a_prompt_would_trip_on() {
        assert_eq!(safe_name("a b'c\".png"), "a-b-c-.png");
        assert_eq!(safe_name(r"C:\Users\me\..\图 1.png"), "图-1.png");
        assert_eq!(safe_name("../.."), "pasted.png");
        assert_eq!(safe_name(""), "pasted.png");
    }
}
