//! The images of this computer a conversation names, for a Web Shell page's Agents mode.
//!
//! The page never sends a path. Reading a conversation for it (`deckTranscript`), the server finds
//! the image files its replies name (`named_images`' rules), looks them up and puts them beside the
//! text that names them: `named: [{path, id, w, h}]` on a text step (on the turn, for one without
//! steps). `path` is as the text has it, for the page to place the image; `w` and `h` are its size,
//! so its place is kept before it loads (0: a kind whose size is not read). `deckNamedImage {pane,
//! id}` answers the file (`{media_type, data}`), and only for an `id` given out for that pane: a file
//! no reply names has none, and neither has one another conversation names.
//!
//! - A reply shows a file once, and six at most. Tool output, thinking and code blocks do not count.
//! - A prompt's own files show as before: inside the conversation's folder, or among the composer's
//!   uploads (`fugue_conversations::attachments::dir`: an image pasted on a page goes to the agent as `@path`).
//! - What a file is is told from its content, when it is found and again when it is sent. No SVG.
//! - An `id` is for one file as it was (`Identity`), at the place its path led to then. A path may be
//!   a link (`latest.png`); one put there later is not followed, and any other file there is not sent.
//!   A file written again has another `id`, in place of the one before, and is shown anew.
//! - Ids are made with a key of this run, dropped with the Web Shell's sessions (`forget`), and kept
//!   for an hour at most once their pane is closed (a page keeps the conversation it handed on).
//! - A file that does not answer (a disk that is gone, macOS asking the user first) holds up nothing
//!   but itself: see `Images::look_up`.
//! - The files of a remote host's conversation are not this computer's, and nor are those of a
//!   conversation only read off the screen (an agent over ssh): those get none.

use super::{same_page_id, NavOutcome};
use axum::http::StatusCode;
use fugue_conversations::named_images::{files_meant, image_kind, named_in_text};
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{File, Metadata};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{channel, RecvTimeoutError};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

/// The images one reply shows; Deck shows as many under a paragraph, a Feishu card in all.
const MAX_IN_REPLY: usize = 6;
/// The largest file sent to a page, which gets it as base64 in JSON.
const MAX_FILE_BYTES: u64 = 16 * 1024 * 1024;
/// The most pixels a page is asked to draw: a small file can hold far more than a phone can.
const MAX_PIXELS: u64 = 64_000_000;
/// Files looked up for one answer: those the end of the conversation names.
const MAX_LOOKUPS: usize = 300;
/// How long an answer waits for its files to be looked up; the page's next read has the others.
const LOOKUP_WAIT: Duration = Duration::from_millis(300);
/// How long a page waits for a file to be read; it asks again.
const SEND_WAIT: Duration = Duration::from_secs(10);
/// A file is looked at again after this.
const RECHECK: Duration = Duration::from_secs(1);
/// Files and ids remembered; past it those not used for longest go.
const MAX_REMEMBERED: usize = 8000;
/// How long the ids of a pane are good after it was last read, once it is closed.
const CLOSED_KEPT: Duration = Duration::from_secs(3600);
/// Threads looking files up for one answer, and for all; and those reading files to send.
const LOOKERS: usize = 4;
const MAX_LOOKERS: usize = 32;
const MAX_SENDERS: usize = 16;
/// Other files of its folder that may be looked at while a file is.
const IN_FOLDER: usize = 2;
/// How long a look at a file is waited for. After that it is given up on, and made once more: a thread
/// that never comes back is joined by one other at most.
const GIVEN_UP: Duration = Duration::from_secs(60);
const FOR_ONE_FILE: usize = 2;
/// The files of a folder that are given up on before the others in it wait, too: its disk is gone.
const FILES_GIVEN_UP: usize = 3;
/// Where nearly every image's size is; a JPEG may have it later, after its metadata.
const HEAD_BYTES: u64 = 64 * 1024;
const LONG_HEAD_BYTES: u64 = 4 * 1024 * 1024;

/// Which file, and as what: while this is the same, so is what is in it.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Identity {
    /// The device and the file's number on it (0 where the system has none).
    file: (u64, u64),
    len: u64,
    modified: Option<SystemTime>,
}

impl Identity {
    fn of(meta: &Metadata) -> Self {
        #[cfg(unix)]
        let file = (std::os::unix::fs::MetadataExt::dev(meta), std::os::unix::fs::MetadataExt::ino(meta));
        #[cfg(not(unix))]
        let file = (0, 0);
        Self { file, len: meta.len(), modified: meta.modified().ok() }
    }
}

/// An image file as it was when it was looked at.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Found {
    /// With no link left in it.
    path: PathBuf,
    identity: Identity,
    size: (u32, u32),
}

struct Looked {
    at: Instant,
    found: Option<Found>,
}

/// A file a thread is at now: looked up, or read to be sent.
struct Flight {
    number: u64,
    file: PathBuf,
    to_send: bool,
    /// When it is given up on.
    until: Instant,
}

struct Given {
    block: String,
    file: Found,
    used: Instant,
}

struct Book {
    key: [u8; 32],
    files: HashMap<PathBuf, Looked>,
    flights: Vec<Flight>,
    next_flight: u64,
    /// The files given out, by id; and the id each has, by its pane and path.
    given: HashMap<String, Given>,
    ids: HashMap<(String, PathBuf), String>,
    /// Until when a pane's ids are good without it.
    panes: HashMap<String, Instant>,
}

impl Book {
    fn start(&mut self, file: &Path, to_send: bool, until: Instant) -> u64 {
        self.next_flight += 1;
        self.flights.push(Flight { number: self.next_flight, file: file.to_path_buf(), to_send, until });
        self.next_flight
    }

    fn end(&mut self, number: u64) {
        self.flights.retain(|flight| flight.number != number);
    }

    /// Whether `file` may be read to be sent.
    fn may_send(&self, file: &Path) -> bool {
        let [of_it, given_up, _] = self.in_the_way(file, true);
        of_it < FOR_ONE_FILE && given_up < FILES_GIVEN_UP
    }

    /// Whether a thread may look at `file` now: no other is, and there is room in its folder.
    fn may_look(&self, file: &Path) -> bool {
        let [of_it, given_up, waited_for] = self.in_the_way(file, false);
        let now = Instant::now();
        let looked_at = self.flights.iter().any(|flight| !flight.to_send && flight.until > now && flight.file == file);
        !looked_at && of_it < FOR_ONE_FILE && given_up < FILES_GIVEN_UP && waited_for < IN_FOLDER
    }

    /// The threads at `file`; and of the other files in its folder, those given up on and those waited for.
    fn in_the_way(&self, file: &Path, to_send: bool) -> [usize; 3] {
        let now = Instant::now();
        let (of_it, others): (Vec<_>, Vec<_>) = self.flights.iter().filter(|flight| flight.to_send == to_send && flight.file.parent() == file.parent()).partition(|flight| flight.file == file);
        let (given_up, waited_for): (Vec<_>, Vec<_>) = others.into_iter().partition(|flight| flight.until <= now);
        let files = |flights: Vec<&Flight>| flights.into_iter().map(|flight| &flight.file).collect::<HashSet<_>>().len();
        [of_it.len(), files(given_up), files(waited_for)]
    }

    /// The id of `file` for the pane `block`; the one an earlier state of it had is good no more.
    fn give(&mut self, block: &str, file: &Found) -> String {
        let id = id_of(&self.key, block, file);
        if let Some(given) = self.given.get_mut(&id) {
            given.used = Instant::now();
            return id;
        }
        if let Some(before) = self.ids.insert((block.to_string(), file.path.clone()), id.clone()) {
            self.given.remove(&before);
        }
        self.given.insert(id.clone(), Given { block: block.to_string(), file: file.clone(), used: Instant::now() });
        id
    }

    /// Drops what was not used for longest once there is too much.
    fn trim(&mut self) {
        for id in oldest(&self.given, |given| given.used) {
            if let Some(given) = self.given.remove(&id) {
                self.ids.remove(&(given.block, given.file.path));
            }
        }
        for file in oldest(&self.files, |looked| looked.at) {
            self.files.remove(&file);
        }
        let now = Instant::now();
        self.panes.retain(|_, until| *until > now);
    }
}

/// The keys of the oldest entries, once there are more than `MAX_REMEMBERED`: a tenth and what is over.
fn oldest<K: Clone, V>(entries: &HashMap<K, V>, at: impl Fn(&V) -> Instant) -> Vec<K> {
    if entries.len() <= MAX_REMEMBERED {
        return Vec::new();
    }
    let mut by_age: Vec<(Instant, &K)> = entries.iter().map(|(key, entry)| (at(entry), key)).collect();
    by_age.sort_unstable_by_key(|(at, _)| *at);
    by_age[..entries.len() - MAX_REMEMBERED * 9 / 10].iter().map(|(_, key)| (*key).clone()).collect()
}

fn new_key() -> [u8; 32] {
    rand::random()
}

fn id_of(key: &[u8], block: &str, file: &Found) -> String {
    let Identity { file: (device, number), len, modified } = &file.identity;
    let modified = modified.and_then(|at| at.duration_since(SystemTime::UNIX_EPOCH).ok()).map_or(0, |at| at.as_nanos());
    let text = format!("{block}\0{}\0{device}\0{number}\0{len}\0{modified}", file.path.display());
    crate::web_shell::hex(&crate::web_shell::hmac_sha256(key, text.as_bytes()))[..32].to_string()
}

/// Threads for what a disk may never answer, `most` at once: one that waits for good is not joined by
/// others without end.
struct Crew {
    at_work: Arc<AtomicUsize>,
    most: usize,
}

impl Crew {
    fn new(most: usize) -> Self {
        Self { at_work: Arc::default(), most }
    }

    /// False when there is no thread for it.
    fn start(&self, work: impl FnOnce() + Send + 'static) -> bool {
        struct Leaves(Arc<AtomicUsize>);
        impl Drop for Leaves {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::AcqRel);
            }
        }
        let before = self.at_work.fetch_add(1, Ordering::AcqRel);
        let leaves = Leaves(Arc::clone(&self.at_work));
        if before >= self.most {
            return false;
        }
        let started = std::thread::Builder::new().name("deck-images".into()).spawn(move || {
            let _leaves = leaves;
            work();
        });
        started.map_err(|error| tracing::warn!(%error, "no thread to read an image a conversation names")).is_ok()
    }
}

type Look = dyn Fn(&Path, Option<Found>) -> Option<Found> + Send + Sync;
type ReadImage = dyn Fn(&Found) -> Option<(&'static str, Vec<u8>)> + Send + Sync;

struct Inner {
    book: Mutex<Book>,
    lookers: Crew,
    senders: Crew,
    look: Box<Look>,
    read: Box<ReadImage>,
    /// `LOOKUP_WAIT`; longer in tests, which may run on a busy computer.
    wait: Duration,
}

/// A Web Shell's images: the files looked up for its pages, and the ids given out.
#[derive(Clone)]
pub(super) struct Images(Arc<Inner>);

impl Default for Images {
    fn default() -> Self {
        Self::with(look_at, read_image, LOOKUP_WAIT)
    }
}

/// A file being looked at, until it is dropped: with what was found, or with nothing when that failed.
struct Looking {
    images: Images,
    number: u64,
    file: PathBuf,
    found: Option<Found>,
}

impl Drop for Looking {
    fn drop(&mut self) {
        let mut book = self.images.0.book.lock();
        book.end(self.number);
        book.files.insert(std::mem::take(&mut self.file), Looked { at: Instant::now(), found: self.found.take() });
    }
}

/// A file being read to be sent, until it is dropped.
struct Reading(Images, u64);

impl Reading {
    /// None when it is not to be read now.
    fn of(images: &Images, file: &Found) -> Option<Self> {
        let mut book = images.0.book.lock();
        let number = book.may_send(&file.path).then(|| book.start(&file.path, true, Instant::now() + SEND_WAIT))?;
        Some(Self(images.clone(), number))
    }
}

impl Drop for Reading {
    fn drop(&mut self) {
        self.0 .0.book.lock().end(self.1);
    }
}

/// A text of a conversation, and the files its paths may mean.
struct Text {
    turn: usize,
    /// None: the turn's own text.
    step: Option<usize>,
    prompt: bool,
    /// By path as written.
    names: Vec<(String, Vec<PathBuf>)>,
}

impl Images {
    fn with(look: impl Fn(&Path, Option<Found>) -> Option<Found> + Send + Sync + 'static, read: impl Fn(&Found) -> Option<(&'static str, Vec<u8>)> + Send + Sync + 'static, wait: Duration) -> Self {
        let book = Book { key: new_key(), files: HashMap::new(), flights: Vec::new(), next_flight: 0, given: HashMap::new(), ids: HashMap::new(), panes: HashMap::new() };
        Self(Arc::new(Inner { book: Mutex::new(book), lookers: Crew::new(MAX_LOOKERS), senders: Crew::new(MAX_SENDERS), look: Box::new(look), read: Box::new(read), wait }))
    }

    /// Every id given out so far is good no more, and none is made again: the sessions they went to are
    /// over (Web Shell turned off, or its link made anew).
    pub(super) fn forget(&self) {
        let mut book = self.0.book.lock();
        book.key = new_key();
        book.given.clear();
        book.ids.clear();
    }

    /// Puts the images the texts of `read` name beside them (`named`), for the pane `block`.
    pub(super) fn name(&self, read: &mut Value, block: &str, cwd: &str) {
        self.name_in(read, block, cwd, &fugue_conversations::named_images::home_dir(), &fugue_conversations::attachments::dir());
    }

    /// The same for a `/btw` answer read apart from the conversation (`side_question`): one from the
    /// agent's log, which is Markdown. Off the screen, it names none.
    pub(super) fn name_answer(&self, asked: Value, block: &str, cwd: &str) -> Value {
        if asked["markdown"] != true {
            return asked;
        }
        let mut read = json!({ "side_chat": asked });
        self.name(&mut read, block, cwd);
        read["side_chat"].take()
    }

    fn name_in(&self, read: &mut Value, block: &str, cwd: &str, home: &str, uploads: &Path) {
        let from_log = read.get("source").and_then(Value::as_str).is_none_or(|source| source.starts_with("track_a"));
        if super::remote::is_remote_id(block) || !from_log {
            return;
        }
        self.0.book.lock().panes.insert(block.to_string(), Instant::now() + CLOSED_KEPT);
        let texts = texts_of(read, |path| {
            let files = files_meant(path, home).into_iter();
            files.filter_map(|file| if file.is_absolute() { Some(file) } else { (!cwd.is_empty()).then(|| Path::new(cwd).join(file)) }).collect()
        });
        let mut wanted: Vec<&PathBuf> = Vec::new();
        let mut seen = HashSet::new();
        for file in texts.iter().rev().flat_map(|text| &text.names).flat_map(|(_, files)| files) {
            if wanted.len() < MAX_LOOKUPS && seen.insert(file) {
                wanted.push(file);
            }
        }
        if wanted.is_empty() {
            return;
        }
        let found = self.look_up(wanted);
        let prompt_dirs: Vec<PathBuf> = [Path::new(cwd), uploads].into_iter().filter(|dir| dir.is_absolute()).filter_map(|dir| dir.canonicalize().ok()).collect();

        let mut book = self.0.book.lock();
        let mut shown: (usize, HashSet<PathBuf>) = (usize::MAX, HashSet::new());
        for text in texts {
            if shown.0 != text.turn {
                shown = (text.turn, HashSet::new());
            }
            let mut named = Vec::new();
            for (path, files) in text.names {
                let Some(file) = files.iter().find_map(|file| found.get(file)) else { continue };
                if text.prompt && !prompt_dirs.iter().any(|dir| file.path.starts_with(dir)) {
                    continue;
                }
                if shown.1.len() < MAX_IN_REPLY && shown.1.insert(file.path.clone()) {
                    named.push(json!({ "path": path, "id": book.give(block, file), "w": file.size.0, "h": file.size.1 }));
                }
            }
            let turn = if text.turn == SIDE_CHAT { &mut read["side_chat"] } else { &mut read["turns"][text.turn] };
            let holder = match text.step {
                Some(step) => &mut turn["steps"][step],
                None => turn,
            };
            if !named.is_empty() {
                holder["named"] = Value::Array(named);
            }
        }
        book.trim();
    }

    /// The images among `files`, as they are now or were a moment ago.
    ///
    /// A few threads take the files one by one, and only a file a thread is at is held back from the
    /// next answer. Only a few are at the files of one folder (`Book::may_look`): with a folder whose
    /// disk does not answer, the threads left over do the others, now and in later answers.
    fn look_up(&self, files: Vec<&PathBuf>) -> HashMap<PathBuf, Found> {
        let due: VecDeque<PathBuf> = {
            let book = self.0.book.lock();
            files.iter().filter(|file| book.files.get(**file).is_none_or(|looked| looked.at.elapsed() > RECHECK) && book.may_look(file)).map(|file| (*file).clone()).collect()
        };
        if !due.is_empty() {
            let (done, wait) = channel::<()>();
            let lookers = LOOKERS.min(due.len());
            let due = Arc::new(Mutex::new(due));
            for _ in 0..lookers {
                let (images, due, done) = (self.clone(), Arc::clone(&due), done.clone());
                self.0.lookers.start(move || {
                    let _done = done;
                    while let Some((mut looking, before)) = images.next(&due) {
                        looking.found = (images.0.look)(&looking.file, before);
                    }
                });
            }
            drop(done);
            // Nothing is sent: it is over when the last of them leaves.
            let _ = wait.recv_timeout(self.0.wait);
        }
        let book = self.0.book.lock();
        files.into_iter().filter_map(|file| Some((file.clone(), book.files.get(file)?.found.clone()?))).collect()
    }

    /// The next of `due` there is room for, with what it was before.
    fn next(&self, due: &Mutex<VecDeque<PathBuf>>) -> Option<(Looking, Option<Found>)> {
        let mut book = self.0.book.lock();
        let mut due = due.lock();
        let at = due.iter().position(|file| book.may_look(file))?;
        let file = due.remove(at)?;
        let number = book.start(&file, false, Instant::now() + GIVEN_UP);
        let before = book.files.get(&file).and_then(|looked| looked.found.clone());
        Some((Looking { images: self.clone(), number, file, found: None }, before))
    }

    /// `deckNamedImage`: the file given out as `id` for `pane` (`open`: it is there), if it still is
    /// that file.
    pub(super) fn send(&self, pane: &str, id: &str, open: bool) -> NavOutcome {
        use base64::Engine;
        let gone = || NavOutcome::failure("image", StatusCode::NOT_FOUND);
        let Some(file) = self.given(pane, id, open) else { return gone() };
        let (done, wait) = channel();
        let started = Reading::of(self, &file).is_some_and(|reading| {
            self.0.senders.start(move || {
                let _ = done.send((reading.0 .0.read)(&file));
            })
        });
        match if started { wait.recv_timeout(SEND_WAIT) } else { Err(RecvTimeoutError::Timeout) } {
            Ok(Some((media_type, bytes))) => NavOutcome::with(json!({ "media_type": media_type, "data": base64::engine::general_purpose::STANDARD.encode(bytes) })),
            Err(RecvTimeoutError::Timeout) => NavOutcome::failure("busy", StatusCode::SERVICE_UNAVAILABLE),
            Ok(None) | Err(RecvTimeoutError::Disconnected) => gone(),
        }
    }

    fn given(&self, pane: &str, id: &str, open: bool) -> Option<Found> {
        let mut book = self.0.book.lock();
        let now = Instant::now();
        let block = book.given.get(id).map(|given| given.block.clone()).filter(|block| same_page_id(block, pane))?;
        if !open && book.panes.get(&block).is_none_or(|until| *until <= now) {
            return None;
        }
        let given = book.given.get_mut(id)?;
        given.used = now;
        Some(given.file.clone())
    }
}

/// The turn number of the `/btw` side chat's answer, which is beside the turns.
const SIDE_CHAT: usize = usize::MAX - 1;

/// The texts of a conversation that name files: the prompts, and of the replies what the agent
/// says (not its thinking and tools).
fn texts_of(read: &Value, files: impl Fn(&str) -> Vec<PathBuf>) -> Vec<Text> {
    let mut out = Vec::new();
    let mut add = |turn: usize, step: Option<usize>, prompt: bool, text: &Value| {
        let mut seen = HashSet::new();
        let named = named_in_text(text.as_str().unwrap_or(""), true, |_| true).into_iter().map(|named| named.path);
        let names: Vec<_> = named.filter(|path| seen.insert(path.clone())).map(|path| (path.clone(), files(&path))).collect();
        if !names.is_empty() {
            out.push(Text { turn, step, prompt, names });
        }
    };
    for (at, turn) in read["turns"].as_array().into_iter().flatten().enumerate() {
        let steps = turn["steps"].as_array().map(Vec::as_slice).unwrap_or_default();
        match turn["kind"].as_str() {
            Some("user") => add(at, None, true, &turn["text"]),
            Some("assistant") if steps.is_empty() => add(at, None, false, &turn["text"]),
            Some("assistant") => {
                for (k, step) in steps.iter().enumerate().filter(|(_, step)| matches!(step["kind"].as_str(), Some("text" | "commentary"))) {
                    add(at, Some(k), false, &step["text"]);
                }
            }
            _ => {}
        }
    }
    add(SIDE_CHAT, None, false, &read["side_chat"]["answer"]);
    out
}

/// The image at `file`, not read again when it is as it was `before`.
fn look_at(file: &Path, before: Option<Found>) -> Option<Found> {
    let path = file.canonicalize().ok()?;
    let now = std::fs::symlink_metadata(&path).ok()?;
    if let Some(before) = before.filter(|before| before.path == path && before.identity == Identity::of(&now)) {
        return Some(before);
    }
    let (opened, identity) = open(&path)?;
    let mut bytes = Vec::new();
    (&opened).take(HEAD_BYTES).read_to_end(&mut bytes).ok()?;
    let mut kind = image_kind(&bytes);
    if kind.is_none() && bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        (&opened).take(LONG_HEAD_BYTES - HEAD_BYTES).read_to_end(&mut bytes).ok()?;
        kind = image_kind(&bytes);
    }
    // A HEIC or TIFF may not say yet how large it is; it has to when it is sent.
    let kind = kind.filter(|kind| kind.pixels.is_none_or(|pixels| pixels <= MAX_PIXELS))?;
    Some(Found { path, identity, size: kind.size.unwrap_or((0, 0)) })
}

/// The bytes of `file` and what kind of image they are, if it still is the file it was.
fn read_image(file: &Found) -> Option<(&'static str, Vec<u8>)> {
    let (opened, identity) = open(&file.path).filter(|(_, identity)| *identity == file.identity)?;
    let mut bytes = Vec::new();
    (&opened).take(MAX_FILE_BYTES + 1).read_to_end(&mut bytes).ok()?;
    // Not one written to meanwhile.
    let as_was = bytes.len() as u64 == identity.len && Identity::of(&opened.metadata().ok()?) == identity;
    let kind = image_kind(&bytes).filter(|kind| as_was && kind.pixels.is_some_and(|pixels| pixels <= MAX_PIXELS))?;
    Some((kind.media_type, bytes))
}

/// The regular file at `path`, a path with no link in it: a link that took the place of the file or of
/// a folder on the way is not followed. What it is is asked of the open file, so nothing can take its
/// place in between, and a pipe or a device that did is not waited for. Opening it can still take for
/// ever: where a security program looks at each file first, that may wait for the pipe.
fn open(path: &Path) -> Option<(File, Identity)> {
    let mut options = File::options();
    options.read(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::custom_flags(&mut options, NO_LINKS | libc::O_NONBLOCK);
    let file = options.open(path).ok()?;
    // Linux's flag is for the last part of the path; where the file is says the rest.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    if std::fs::read_link(format!("/proc/self/fd/{}", std::os::fd::AsRawFd::as_raw_fd(&file))).ok()? != path {
        return None;
    }
    let meta = file.metadata().ok().filter(|meta| meta.is_file() && (1..=MAX_FILE_BYTES).contains(&meta.len()))?;
    Some((file, Identity::of(&meta)))
}

#[cfg(target_vendor = "apple")]
const NO_LINKS: i32 = libc::O_NOFOLLOW_ANY;
#[cfg(all(unix, not(target_vendor = "apple")))]
const NO_LINKS: i32 = libc::O_NOFOLLOW;

#[cfg(all(test, unix))]
#[path = "web_terminal_deck_images_tests.rs"]
mod tests;
