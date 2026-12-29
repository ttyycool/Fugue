use super::*;
use std::os::unix::fs::symlink;

/// A PNG's header, of this size, with `tail` after it.
fn png(width: u32, height: u32, tail: &[u8]) -> Vec<u8> {
    [b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".as_slice(), &width.to_be_bytes(), &height.to_be_bytes(), &[8, 2, 0, 0, 0], tail].concat()
}

/// For answers that are to have every image, however busy the computer is.
fn patient() -> Images {
    Images::with(look_at, read_image, Duration::from_secs(10))
}

/// A folder of its own (the home, with a `proj` in it), gone at the end, and a Web Shell's images.
struct Scratch(PathBuf, Images);

impl Scratch {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("fg-named-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(dir.join("proj/shots")).unwrap();
        std::fs::create_dir_all(dir.join("uploads")).unwrap();
        Self(dir.canonicalize().unwrap(), patient())
    }
    fn write(&self, name: &str, bytes: &[u8]) -> String {
        std::fs::write(self.0.join(name), bytes).unwrap();
        self.at(name)
    }
    fn at(&self, name: &str) -> String {
        self.0.join(name).to_string_lossy().into_owned()
    }
    /// The conversation as a page gets it.
    fn read(&self, block: &str, mut read: Value) -> Value {
        self.1.name_in(&mut read, block, &self.at("proj"), &self.at(""), &self.0.join("uploads"));
        read
    }
    /// The id of the one image a reply that says `text` shows.
    fn id(&self, block: &str, text: &str) -> String {
        id(&self.read(block, conversation(json!([said(&[text])])))["turns"][0]["steps"][0])
    }
    /// What `deckNamedImage` answers: its type and the bytes.
    fn sent(&self, pane: &str, id: &str) -> Option<(String, Vec<u8>)> {
        answered(self.1.send(&super::super::page_id(pane), id, true))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn block() -> String {
    format!("block:{}", uuid::Uuid::new_v4().to_string().to_uppercase())
}

fn conversation(turns: Value) -> Value {
    json!({ "source": "track_a_claude", "turns": turns })
}

fn said(texts: &[&str]) -> Value {
    let steps: Vec<Value> = texts.iter().enumerate().map(|(k, text)| json!({ "id": format!("s{k}"), "kind": "text", "text": text })).collect();
    json!({ "id": "a1", "kind": "assistant", "text": texts.last(), "steps": steps })
}

/// `[path, w, h]` of what is named beside a text.
fn named(holder: &Value) -> Vec<(String, u64, u64)> {
    let one = |n: &Value| (n["path"].as_str().unwrap().to_string(), n["w"].as_u64().unwrap(), n["h"].as_u64().unwrap());
    holder["named"].as_array().into_iter().flatten().map(one).collect()
}

fn id(holder: &Value) -> String {
    holder["named"][0]["id"].as_str().unwrap_or_default().to_string()
}

fn answered(out: NavOutcome) -> Option<(String, Vec<u8>)> {
    use base64::Engine;
    let extra = out.extra.filter(|_| out.error.is_none())?;
    Some((extra["media_type"].as_str()?.to_string(), base64::engine::general_purpose::STANDARD.decode(extra["data"].as_str()?).unwrap()))
}

#[test]
fn a_reply_carries_the_images_it_names_wherever_they_are() {
    let dir = Scratch::new();
    let pane = block();
    let wide = png(1680, 944, b"wide");
    let (outside, inside) = (dir.write("outside.png", &wide), dir.write("proj/shots/in.png", &png(300, 200, b"")));
    let read = dir.read(&pane, conversation(json!([said(&[&format!("在{outside}里"), "`~/outside.png`, ![in](shots/in.png)", &format!("[in]({inside})")])])));
    let steps = &read["turns"][0]["steps"];
    assert_eq!(named(&steps[0]), [(outside, 1680, 944)]);
    assert_eq!(named(&steps[1]), [("shots/in.png".to_string(), 300, 200)], "the first is shown already");
    assert!(steps[2].get("named").is_none() && read["turns"][0].get("named").is_none());
    assert_eq!(dir.sent(&pane, &id(&steps[0])), Some(("image/png".into(), wide)));

    // A turn without steps is drawn from its text; a side chat's answer from its own.
    let read = dir.read(&pane, json!({ "source": "track_a_codex", "side_chat": { "answer": "~/outside.png" }, "turns": [{ "id": "a", "kind": "assistant", "text": "~/outside.png", "steps": [] }] }));
    assert_eq!((named(&read["turns"][0]).len(), named(&read["side_chat"]).len()), (1, 1));
}

#[test]
fn a_reply_shows_six_at_most_and_what_is_not_the_reply_none() {
    let dir = Scratch::new();
    let paths: Vec<String> = (0..9).map(|n| dir.write(&format!("{n}.png"), &png(10, 10, &[n]))).collect();
    let tool = json!({ "id": "t", "kind": "tool", "tool": { "name": "Bash", "detail": paths[0], "output": paths[0] } });
    let thought = json!({ "id": "h", "kind": "thinking", "text": paths[1] });
    let mut turn = said(&[&paths[..4].join("\n"), &paths[4..].join(" ")]);
    turn["steps"].as_array_mut().unwrap().splice(0..0, [tool, thought]);
    let read = dir.read(&block(), conversation(json!([turn, said(&[&format!("```\n{}\n```", paths[0])]), { "id": "n", "kind": "notice", "text": paths[0] }])));
    let steps = &read["turns"][0]["steps"];
    assert_eq!((named(&steps[2]).len(), named(&steps[3]).len()), (4, 2));
    for other in [&steps[0], &steps[1], &read["turns"][1]["steps"][0], &read["turns"][2]] {
        assert!(other.get("named").is_none(), "{other}");
    }
}

/// A prompt's own files show as they did: those of the folder, and what was pasted on a page.
#[test]
fn a_prompt_shows_its_folders_images_and_uploads_only() {
    let dir = Scratch::new();
    let (outside, inside, pasted) = (dir.write("a.png", &png(1, 1, b"")), dir.write("proj/b.png", &png(1, 1, b"")), dir.write("uploads/c.png", &png(1, 1, b"")));
    symlink(dir.at("a.png"), dir.at("proj/link.png")).unwrap();
    let text = format!("{outside} ../a.png ~/a.png @link.png {inside} @{pasted}");
    let read = dir.read(&block(), conversation(json!([{ "id": "u", "kind": "user", "text": text, "steps": [] }])));
    assert_eq!(named(&read["turns"][0]).into_iter().map(|n| n.0).collect::<Vec<_>>(), [inside, pasted]);
}

#[test]
fn only_an_id_given_out_for_the_pane_gets_a_file() {
    let dir = Scratch::new();
    let (one, other) = (block(), block());
    let (a, b) = (dir.write("a.png", &png(2, 1, b"")), dir.write("b.png", &png(1, 2, b"")));
    let first = id(&dir.read(&one, conversation(json!([said(&[&a])])))["turns"][0]["steps"][0]);
    let second = id(&dir.read(&other, conversation(json!([said(&[&b])])))["turns"][0]["steps"][0]);
    assert!(dir.sent(&one, &first).is_some() && dir.sent(&other, &second).is_some());
    assert_eq!((dir.sent(&one, &second), dir.sent(&other, &first)), (None, None), "another conversation's");
    assert_eq!(dir.sent(&format!("{one}@A1B2"), &first), None, "a remote host's pane of the same id");
    dir.write("unnamed.png", &png(1, 1, b""));
    let encoded = a.replace('/', "%2F");
    for no_id in ["", &a, &format!("{a}/../b.png"), &encoded, &dir.at("unnamed.png"), "../../etc/passwd", &first[..31], &first.to_uppercase()] {
        assert_eq!(dir.sent(&one, no_id), None, "{no_id}");
    }
}

#[test]
fn what_is_no_image_is_never_sent() {
    let dir = Scratch::new();
    let pane = block();
    let secret = b"-----BEGIN OPENSSH PRIVATE KEY-----";
    dir.write("key", secret);
    dir.write("text.png", secret);
    dir.write("bm.png", b"BMW, a list of cars and their keys, longer than a header");
    dir.write("empty.png", b"");
    dir.write("drawing.png", b"<svg xmlns='http://www.w3.org/2000/svg'><script>alert(1)</script></svg>");
    dir.write("drawing.svg", b"<svg xmlns='http://www.w3.org/2000/svg'><script>alert(1)</script></svg>");
    dir.write("bomb.png", &png(60_000, 60_000, b""));
    std::fs::create_dir(dir.0.join("folder.png")).unwrap();
    symlink(dir.at("key"), dir.at("link.png")).unwrap();
    symlink(dir.at("gone"), dir.at("dangling.png")).unwrap();
    let big = std::fs::File::create(dir.0.join("big.png")).unwrap();
    std::io::Write::write_all(&mut &big, &png(100, 100, b"")).unwrap();
    big.set_len(MAX_FILE_BYTES + 1).unwrap();
    let names = ["text.png", "bm.png", "empty.png", "drawing.png", "drawing.svg", "bomb.png", "folder.png", "link.png", "dangling.png", "big.png", "missing.png"];
    let text: Vec<String> = names.iter().map(|name| dir.at(name)).collect();
    let read = dir.read(&pane, conversation(json!([said(&[&text.join("\n")])])));
    assert!(read["turns"][0]["steps"][0].get("named").is_none(), "{read}");

    // An image when it was found, and something else since.
    let a = dir.write("a.png", &png(3, 3, b""));
    let was = id(&dir.read(&pane, conversation(json!([said(&[&a])])))["turns"][0]["steps"][0]);
    assert!(dir.sent(&pane, &was).is_some());
    dir.write("a.png", secret);
    assert_eq!(dir.sent(&pane, &was), None);
    std::fs::remove_file(&a).unwrap();
    symlink(dir.at("key"), &a).unwrap();
    assert_eq!(dir.sent(&pane, &was), None);
    std::fs::remove_file(&a).unwrap();
    assert_eq!(dir.sent(&pane, &was), None);
}

/// A `/btw` answer from the agent's log names images as a reply does; one off the screen, or of another
/// computer, does not.
#[test]
fn a_side_answer_from_the_log_names_its_images() {
    let dir = Scratch::new();
    let pane = block();
    let a = dir.write("a.png", &png(3, 3, b""));
    let key = dir.write("key.png", b"-----BEGIN OPENSSH PRIVATE KEY-----");
    let asked = |markdown: bool| json!({ "id": "q", "question": a, "state": "answered", "answer": format!("See {a} and {key}"), "markdown": markdown });
    let from_log = dir.1.name_answer(asked(true), &pane, &dir.at("proj"));
    assert_eq!(named(&from_log), [(a.clone(), 3, 3)]);
    assert!(dir.sent(&pane, &id(&from_log)).is_some());
    assert_eq!(dir.1.name_answer(asked(false), &pane, &dir.at("proj")), asked(false));
    assert_eq!(dir.1.name_answer(asked(true), &format!("{pane}@A1B2"), &dir.at("proj")), asked(true));
    assert_eq!(dir.1.name_answer(Value::Null, &pane, &dir.at("proj")), Value::Null);
}

#[test]
fn the_files_of_another_computer_are_not_read_here() {
    let dir = Scratch::new();
    let a = dir.write("a.png", &png(3, 3, b""));
    let turns = json!([said(&[&a])]);
    let remote = dir.read(&format!("{}@A1B2", block()), conversation(turns.clone()));
    let screen = dir.read(&block(), json!({ "source": "track_b_terminal", "turns": turns }));
    for read in [remote, screen] {
        assert!(!read.to_string().contains("\"named\""), "{read}");
    }
}

#[test]
fn a_file_written_again_has_another_id() {
    let dir = Scratch::new();
    let pane = block();
    let a = dir.write("a.png", &png(3, 3, b"one"));
    let read = || dir.read(&pane, conversation(json!([said(&[&a])])))["turns"][0]["steps"][0].clone();
    let first = read();
    assert_eq!(read(), first, "the same while it does not change");
    dir.write("a.png", &png(30, 20, b"another"));
    std::thread::sleep(RECHECK + Duration::from_millis(100));
    let second = read();
    assert_ne!(id(&first), id(&second));
    assert_eq!(named(&second), [(a, 30, 20)]);
    assert_eq!(dir.sent(&pane, &id(&second)).unwrap().1, png(30, 20, b"another"));
}

/// A photo's size may come after more metadata than is read at first.
#[test]
fn a_size_far_into_the_file_is_found() {
    let dir = Scratch::new();
    let segment = [[0xFF, 0xE2, 0xFF, 0xFF].as_slice(), &[0; 65_533]].concat();
    let frame = [0xFF, 0xC0, 0, 17, 8, 1, 44, 1, 144, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    let a = dir.write("photo.jpg", &[[0xFF, 0xD8].as_slice(), &segment.repeat(3), &frame].concat());
    let read = dir.read(&block(), conversation(json!([said(&[&a])])));
    assert_eq!(named(&read["turns"][0]["steps"][0]), [(a, 400, 300)]);
}

/// A path the agent wrote may be a link, and so may a folder on its way.
#[test]
fn a_link_the_reply_names_shows_the_image_it_leads_to() {
    let dir = Scratch::new();
    let pane = block();
    let shot = png(4, 2, b"shot");
    dir.write("proj/shots/7.png", &shot);
    symlink("7.png", dir.0.join("proj/shots/latest.png")).unwrap();
    symlink(dir.at("proj/shots"), dir.at("recent")).unwrap();
    for name in ["proj/shots/latest.png", "recent/7.png", "recent/latest.png"] {
        assert_eq!(dir.sent(&pane, &dir.id(&pane, &dir.at(name))), Some(("image/png".into(), shot.clone())), "{name}");
    }
}

/// An id is for the file it was given out for, not for whatever is in its place now.
#[test]
fn nothing_that_took_the_place_of_a_file_is_sent() {
    type Swap = fn(&Scratch);
    let swaps: [(&str, Swap); 6] = [
        ("a link to another image", |dir| {
            std::fs::remove_file(dir.at("sub/a.png")).unwrap();
            symlink(dir.at("secret/a.png"), dir.at("sub/a.png")).unwrap();
        }),
        ("a link in place of its folder", |dir| {
            std::fs::remove_dir_all(dir.at("sub")).unwrap();
            symlink(dir.at("secret"), dir.at("sub")).unwrap();
        }),
        ("a link in place of its folder, to the same file", |dir| {
            std::fs::rename(dir.at("sub"), dir.at("moved")).unwrap();
            symlink(dir.at("moved"), dir.at("sub")).unwrap();
        }),
        ("a hard link to another image", |dir| {
            std::fs::remove_file(dir.at("sub/a.png")).unwrap();
            std::fs::hard_link(dir.at("secret/a.png"), dir.at("sub/a.png")).unwrap();
        }),
        ("another image", |dir| drop(dir.write("sub/a.png", &png(5, 5, b"another")))),
        ("a pipe", |dir| {
            std::fs::remove_file(dir.at("sub/a.png")).unwrap();
            pipe(&dir.at("sub/a.png"));
        }),
    ];
    for (name, swap) in swaps {
        let dir = Scratch::new();
        let pane = block();
        for folder in ["sub", "secret"] {
            std::fs::create_dir(dir.0.join(folder)).unwrap();
        }
        dir.write("secret/a.png", &png(9, 9, b"secret"));
        let a = dir.write("sub/a.png", &png(3, 3, b"mine"));
        let was = dir.id(&pane, &a);
        assert!(dir.sent(&pane, &was).is_some());
        swap(&dir);
        let began = Instant::now();
        assert_eq!(dir.sent(&pane, &was), None, "{name}");
        assert!(began.elapsed() < SEND_WAIT / 2, "{name} was waited for");
    }
}

/// Nor does a prompt's image in the folder become a way out of it.
#[test]
fn a_prompts_image_stays_the_one_in_the_folder() {
    let dir = Scratch::new();
    let pane = block();
    let secret = dir.write("secret.png", &png(9, 9, b"secret"));
    let mine = dir.write("proj/mine.png", &png(3, 3, b"mine"));
    let prompt = || dir.read(&pane, conversation(json!([{ "id": "u", "kind": "user", "text": mine, "steps": [] }])))["turns"][0].clone();
    let was = id(&prompt());
    assert!(dir.sent(&pane, &was).is_some());
    std::fs::remove_file(&mine).unwrap();
    symlink(&secret, &mine).unwrap();
    assert_eq!(dir.sent(&pane, &was), None);
    std::thread::sleep(RECHECK + Duration::from_millis(100));
    assert!(prompt().get("named").is_none(), "and gets no other id");
}

/// How large an image is is asked again of what is sent.
#[test]
fn an_image_of_too_many_pixels_is_not_sent() {
    let dir = Scratch::new();
    let pane = block();
    // Where a TIFF says its size is past what is read of it at first.
    let tiff = |side: u32| {
        let entry = |tag: u16| [tag.to_le_bytes().as_slice(), &4u16.to_le_bytes(), &1u32.to_le_bytes(), &side.to_le_bytes()].concat();
        [b"II*\0".as_slice(), &100_000u32.to_le_bytes(), &vec![0; 100_000 - 8], &2u16.to_le_bytes(), &entry(0x0100), &entry(0x0101)].concat()
    };
    let (fine, bomb) = (dir.write("fine.tiff", &tiff(300)), dir.write("bomb.tiff", &tiff(60_000)));
    assert_eq!(dir.sent(&pane, &dir.id(&pane, &fine)).map(|sent| sent.0), Some("image/tiff".into()));
    let was = dir.id(&pane, &bomb);
    assert!(!was.is_empty() && dir.sent(&pane, &was).is_none());

    // One whose size is known, had it been given out.
    let bomb = PathBuf::from(dir.write("bomb.png", &png(60_000, 60_000, b"")));
    let identity = Identity::of(&bomb.metadata().unwrap());
    assert_eq!(read_image(&Found { path: bomb, identity, size: (10, 10) }), None);
}

fn pipe(path: &str) {
    let path = std::ffi::CString::new(path).unwrap();
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
}

/// There is no moment between asking what a file is and opening it.
#[test]
fn a_pipe_or_a_device_is_not_waited_for() {
    let dir = Scratch::new();
    pipe(&dir.at("pipe.png"));
    for path in [dir.0.join("pipe.png"), "/dev/zero".into(), "/dev/null".into(), dir.0.join("proj")] {
        let (done, wait) = channel();
        let name = path.display().to_string();
        std::thread::spawn(move || done.send(open(&path).is_none()));
        assert_eq!(wait.recv_timeout(Duration::from_secs(2)), Ok(true), "{name}");
    }
}

/// Images whose look-up waits for as long as `stuck` says so of a file, and answers that wait for `wait`.
fn slow(wait: Duration, stuck: impl Fn(&Path) -> bool + Send + Sync + 'static) -> Images {
    let look = move |file: &Path, before| {
        while stuck(file) {
            std::thread::sleep(Duration::from_millis(5));
        }
        look_at(file, before)
    };
    Images::with(look, read_image, wait)
}

/// The names of the images an answer shows, each named in a reply of its own.
fn names(dir: &Scratch, images: &Images, pane: &str, files: &[String]) -> Vec<String> {
    let turns: Vec<Value> = files.iter().map(|file| said(&[file])).collect();
    let mut read = conversation(json!(turns));
    images.name_in(&mut read, pane, &dir.at("proj"), &dir.at(""), &dir.0.join("uploads"));
    let turns = read["turns"].as_array().unwrap().iter();
    turns.flat_map(|turn| named(&turn["steps"][0])).map(|(path, ..)| path.rsplit('/').next().unwrap().to_string()).collect()
}

/// Answers are asked for until one shows `expected`, as a page does.
fn shows(dir: &Scratch, images: &Images, pane: &str, files: &[String], expected: &[&str]) {
    let began = Instant::now();
    while names(dir, images, pane, files) != expected {
        assert!(began.elapsed() < Duration::from_secs(20), "{:?}, not {expected:?}", names(dir, images, pane, files));
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// And until `file` was looked at as it is now, `side` pixels wide.
fn sees(dir: &Scratch, images: &Images, pane: &str, files: &[String], file: &str, side: u32) {
    let began = Instant::now();
    while images.0.book.lock().files.get(&dir.0.join(file)).and_then(|looked| looked.found.as_ref()).map(|found| found.size.0) != Some(side) {
        assert!(began.elapsed() < Duration::from_secs(20), "{file} is not looked at again");
        names(dir, images, pane, files);
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn a_file_that_does_not_answer_holds_up_only_itself() {
    use std::sync::atomic::AtomicBool;
    let dir = Scratch::new();
    let pane = block();
    let files: Vec<String> = ["stuck.png", "a.png", "b.png", "proj/c.png", "proj/d.png"].iter().map(|name| dir.write(name, &png(2, 2, name.as_bytes()))).collect();
    let answers = Arc::new(AtomicBool::new(false));
    let answers_now = Arc::clone(&answers);
    let images = slow(Duration::from_secs(4), move |file| file.ends_with("stuck.png") && !answers_now.load(Ordering::SeqCst));
    // The end of the conversation is looked at first: the stuck one, too.
    let files: Vec<String> = files.into_iter().rev().collect();
    assert_eq!(names(&dir, &images, &pane, &files), ["d.png", "c.png", "b.png", "a.png"], "in the first answer");
    // Later answers do not wait for it, nor send another thread after it.
    std::thread::sleep(RECHECK + Duration::from_millis(100));
    assert_eq!(names(&dir, &images, &pane, &files).len(), 4);
    assert_eq!(images.0.book.lock().flights.iter().filter(|flight| flight.file.ends_with("stuck.png")).count(), 1);
    answers.store(true, Ordering::SeqCst);
    shows(&dir, &images, &pane, &files, &["d.png", "c.png", "b.png", "a.png", "stuck.png"]);
}

/// A folder that never answers costs a few threads and no more, and is tried again after a while.
#[test]
fn folders_that_do_not_answer_leave_threads_for_the_others() {
    let dir = Scratch::new();
    let pane = block();
    let mut files = vec![dir.write("fine.png", &png(2, 2, b""))];
    for folder in 0..4 {
        std::fs::create_dir(dir.0.join(format!("dead{folder}"))).unwrap();
        files.extend((0..20).map(|n| dir.write(&format!("dead{folder}/{n}.png"), &png(2, 2, b""))));
    }
    let images = slow(Duration::from_millis(100), |file| file.to_string_lossy().contains("/dead"));
    let at_work = || images.0.lookers.at_work.load(Ordering::SeqCst);
    let give_up = || images.0.book.lock().flights.iter_mut().for_each(|flight| flight.until = Instant::now());
    for _ in 0..12 {
        names(&dir, &images, &pane, &files);
    }
    shows(&dir, &images, &pane, &files, &["fine.png"]);
    assert!((4..=4 * (IN_FOLDER + 1)).contains(&at_work()), "{}", at_work());
    for _ in 0..12 {
        give_up();
        names(&dir, &images, &pane, &files);
    }
    std::thread::sleep(RECHECK + Duration::from_millis(100));
    dir.write("fine.png", &png(7, 7, b"again"));
    sees(&dir, &images, &pane, &files, "fine.png", 7);
    assert!(at_work() <= 4 * (FILES_GIVEN_UP + 1) * FOR_ONE_FILE && at_work() < MAX_LOOKERS, "{}", at_work());
}

/// One file that never answers takes nothing from the others beside it, however long it lasts.
#[test]
fn a_file_given_up_on_leaves_its_folder_alone() {
    let dir = Scratch::new();
    let pane = block();
    let files: Vec<String> = ["stuck.png", "a.png"].iter().map(|name| dir.write(name, &png(2, 2, b""))).collect();
    let images = slow(Duration::from_millis(100), |file| file.ends_with("stuck.png"));
    for side in 3..6 {
        names(&dir, &images, &pane, &files);
        images.0.book.lock().flights.iter_mut().for_each(|flight| flight.until = Instant::now());
        dir.write("a.png", &png(side, side, b""));
        sees(&dir, &images, &pane, &files, "a.png", side);
        shows(&dir, &images, &pane, &files, &["a.png"]);
    }
    assert_eq!(images.0.book.lock().flights.iter().filter(|flight| flight.file.ends_with("stuck.png")).count(), FOR_ONE_FILE);
}

#[test]
fn a_look_up_that_fails_is_over() {
    use std::sync::atomic::AtomicBool;
    let dir = Scratch::new();
    let pane = block();
    let files = [dir.write("a.png", &png(2, 2, b"")), dir.write("bad.png", &png(2, 2, b""))];
    let failed = AtomicBool::new(false);
    let look = move |file: &Path, before| {
        assert!(!file.ends_with("bad.png") || failed.swap(true, Ordering::SeqCst), "the first look at it fails");
        look_at(file, before)
    };
    let images = Images::with(look, read_image, Duration::from_secs(10));
    assert!(!names(&dir, &images, &pane, &files).contains(&"bad.png".to_string()));
    std::thread::sleep(RECHECK + Duration::from_millis(100));
    shows(&dir, &images, &pane, &files, &["a.png", "bad.png"]);
    assert!(images.0.book.lock().flights.is_empty());
}

#[test]
fn the_ids_not_used_for_longest_go_first() {
    let images = Images::default();
    let file = |n: usize| Found { path: format!("/tmp/{n}.png").into(), identity: Identity { file: (1, n as u64), len: 1, modified: None }, size: (1, 1) };
    let give = |pane: &str, files: std::ops::Range<usize>| -> Vec<String> {
        let mut book = images.0.book.lock();
        let ids = files.map(|n| book.give(pane, &file(n))).collect();
        book.trim();
        ids
    };
    let (old, handed_on) = (give("block:OLD", 0..10), give("block:KEPT", 0..10));
    give("block:BUSY", 0..MAX_REMEMBERED - 20);
    // Still looked at, one way or the other.
    assert!(handed_on.iter().all(|id| images.given("KEPT", id, true).is_some()));
    let newest = give("block:NEW", 0..10);
    assert!(old.iter().all(|id| images.given("OLD", id, true).is_none()), "the oldest");
    assert!(handed_on.iter().all(|id| images.given("KEPT", id, true).is_some()));
    assert!(newest.iter().all(|id| images.given("NEW", id, true).is_some()));
    let book = images.0.book.lock();
    assert_eq!((book.given.len(), book.ids.len()), (MAX_REMEMBERED * 9 / 10, MAX_REMEMBERED * 9 / 10));
}

#[test]
fn a_file_written_again_takes_the_place_of_its_id() {
    let dir = Scratch::new();
    let pane = block();
    let a = dir.write("a.png", &png(1, 1, b""));
    for n in 2..5 {
        let was = dir.id(&pane, &a);
        dir.write("a.png", &png(n, n, &vec![0; n as usize]));
        std::thread::sleep(RECHECK + Duration::from_millis(100));
        let is = dir.id(&pane, &a);
        assert!(dir.sent(&pane, &was).is_none() && dir.sent(&pane, &is).is_some());
        let book = dir.1 .0.book.lock();
        assert_eq!((book.given.len(), book.ids.len()), (1, 1));
    }
}

#[test]
fn ids_end_with_the_sessions_they_went_to_and_an_hour_after_their_pane() {
    let dir = Scratch::new();
    let pane = block();
    let a = dir.write("a.png", &png(1, 1, b""));
    let was = dir.id(&pane, &a);
    // Of no use to work out: another run, or another Web Shell, has others.
    assert_ne!(was, { let other = Scratch(dir.0.clone(), patient()); let id = other.id(&pane, &a); std::mem::forget(other); id });
    dir.1.forget();
    assert_eq!(dir.sent(&pane, &was), None);
    let is = dir.id(&pane, &a);
    assert!(is != was && dir.sent(&pane, &is).is_some() && dir.sent(&pane, &was).is_none());

    let closed = || answered(dir.1.send(&super::super::page_id(&pane), &is, false));
    assert!(closed().is_some(), "a page keeps the conversation it handed on");
    dir.1 .0.book.lock().panes.values_mut().for_each(|until| *until = Instant::now());
    assert!(closed().is_none() && dir.sent(&pane, &is).is_some(), "over, but for a pane that is there");
}

/// Reads that never end are not joined by others without end, and leave room for the other files.
#[test]
fn reads_that_do_not_end_leave_threads_for_the_others() {
    let dir = Scratch::new();
    std::fs::create_dir(dir.0.join("dead")).unwrap();
    let read = |file: &Found| {
        while file.path.to_string_lossy().contains("/dead/") && !file.path.ends_with("fine.png") {
            std::thread::sleep(Duration::from_millis(5));
        }
        read_image(file)
    };
    let dir = { let path = dir.0.clone(); std::mem::forget(dir); Scratch(path, Images::with(look_at, read, Duration::from_secs(10))) };
    let (pane, other) = (block(), block());
    let dead: Vec<String> = (0..8).map(|n| dir.id(&pane, &dir.write(&format!("dead/{n}.png"), &png(1, 1, b"")))).collect();
    let fine = dir.id(&other, &dir.write("a.png", &png(1, 1, b"")));
    let beside = dir.id(&other, &dir.write("dead/fine.png", &png(1, 1, b"")));
    let ask = |id: &String| {
        let (images, pane, id) = (dir.1.clone(), super::super::page_id(&pane), id.clone());
        std::thread::spawn(move || images.send(&pane, &id, true).error)
    };
    let at_work = || dir.1 .0.senders.at_work.load(Ordering::SeqCst);
    // One file, asked for by many at once: it keeps two threads, and the one beside it is sent.
    let mut asked: Vec<_> = (0..6).map(|_| ask(&dead[0])).collect();
    std::thread::sleep(Duration::from_millis(100));
    let give_up = || dir.1 .0.book.lock().flights.iter_mut().for_each(|flight| flight.until = Instant::now());
    give_up();
    assert_eq!(at_work(), FOR_ONE_FILE);
    assert!(dir.sent(&other, &beside).is_some() && dir.sent(&other, &fine).is_some());
    // All of a folder's.
    for id in dead.iter().chain(&dead) {
        asked.push(ask(id));
        std::thread::sleep(Duration::from_millis(30));
        give_up();
    }
    assert!(at_work() <= FILES_GIVEN_UP * FOR_ONE_FILE, "{}", at_work());
    assert!(dir.sent(&other, &fine).is_some());
    assert!(asked.into_iter().all(|answer| answer.join().unwrap() == Some("busy")), "and it is said in time");
}

#[test]
fn a_file_no_thread_is_left_for_is_asked_for_again() {
    let dir = Scratch::new();
    let pane = block();
    let id = dir.id(&pane, &dir.write("a.png", &png(1, 1, b"")));
    dir.1 .0.senders.at_work.store(MAX_SENDERS, Ordering::SeqCst);
    let out = dir.1.send(&super::super::page_id(&pane), &id, true);
    assert_eq!((out.error, out.status), (Some("busy"), StatusCode::SERVICE_UNAVAILABLE));
    dir.1 .0.senders.at_work.store(0, Ordering::SeqCst);
    assert!(dir.sent(&pane, &id).is_some());
}
