//! The images of this computer a reply names, in its topic's cards: the files are looked up and
//! uploaded here, `local_images` finds their paths and puts them in the card.
//!
//! A reply never waits long for them. A card goes out with the images Feishu has by then, the
//! others shown as text, as every card was before; when they are there, that card is updated
//! once. A card Feishu refuses with its images goes out as it was without them.
//!
//! One file is uploaded once for each bot (a key is only good for the bot that uploaded it), as
//! long as it does not change; a card is updated many times while its turn goes on.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use anyhow::{anyhow, Result};
use fugue_protocol::FeishuConfigDto;
use parking_lot::Mutex;
use serde_json::Value;
use tokio::sync::watch;
use tokio::time::{timeout, timeout_at, Instant};
use tracing::{debug, warn};

use super::is_rejection;
use crate::bridge::local_images::{image_file, named_in, with_images, CardImage, ImageFile, MAX_CARD_IMAGES};
use crate::bridge::messenger::FeishuMessenger;
use crate::FeishuService;
use fugue_conversations::named_images::files_meant;

/// Larger files are not read (Deck's bound for an image it shows).
const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;
/// Paths of one card that are looked up.
const MAX_LOOKUPS: usize = 60;
/// How long looking the files up may take (a disk that does not answer).
const LOOKUP_LIMIT: Duration = Duration::from_secs(2);
/// How long an upload may take, reading the file and redrawing it included.
const UPLOAD_LIMIT: Duration = Duration::from_secs(60);
/// How long an image may take to be read once its folder has opened (`folder_wait`).
const FILE_WAIT: Duration = Duration::from_secs(15);
/// When an upload that failed is tried again, if a card is still being updated: one Feishu
/// refused, and any other.
const RETRY_REFUSED: Duration = Duration::from_secs(3600);
const RETRY_FAILED: Duration = Duration::from_secs(60);
/// Files remembered; the finished ones are forgotten beyond it.
const MAX_REMEMBERED: usize = 500;

/// A file as it is now, for one bot.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct FileKey {
    bot: String,
    path: PathBuf,
    modified: Option<SystemTime>,
    len: u64,
}

#[derive(Debug, Clone, PartialEq)]
enum Upload {
    Running,
    Done(CardImage),
    /// Not an image, or not taken: text until then.
    Failed { until: Instant },
}

struct Tracked {
    since: Instant,
    state: Arc<watch::Sender<Upload>>,
}

/// A card sent while an image of it was still on its way, without that image.
struct LateCard {
    block_id: String,
    card: Value,
    uploads: Vec<watch::Receiver<Upload>>,
}

/// The images uploaded, and the cards that wait for one.
#[derive(Default)]
pub(crate) struct CardImages {
    uploads: Mutex<HashMap<FileKey, Tracked>>,
    late: Mutex<HashMap<String, LateCard>>,
    /// How long cards have waited for images in this pass: the topics are synced one after
    /// another, and each would add its own wait.
    waited: Mutex<Duration>,
}

/// Where a card goes.
pub(super) enum CardTarget<'a> {
    Thread { root: &'a str },
    Chat { receive_id: &'a str, receive_type: &'a str },
    /// The card that is there already.
    Card(&'a str),
}

/// A card with the images there are.
#[derive(Default)]
struct Shown {
    /// None: as it was.
    card: Option<Value>,
    states: Vec<Arc<watch::Sender<Upload>>>,
    running: Vec<watch::Receiver<Upload>>,
}

impl CardImages {
    /// The upload of `file`, started now unless it was before.
    fn upload(&self, messenger: &Arc<dyn FeishuMessenger>, cfg: &FeishuConfigDto, file: &FileKey) -> (Instant, Arc<watch::Sender<Upload>>) {
        let mut uploads = self.uploads.lock();
        if let Some(tracked) = uploads.get(file) {
            return (tracked.since, Arc::clone(&tracked.state));
        }
        if uploads.len() >= MAX_REMEMBERED {
            uploads.retain(|_, tracked| *tracked.state.borrow() == Upload::Running);
        }
        let since = Instant::now();
        let state = Arc::new(watch::Sender::new(Upload::Running));
        uploads.insert(file.clone(), Tracked { since, state: Arc::clone(&state) });
        let (messenger, cfg, path, done) = (Arc::clone(messenger), cfg.clone(), file.path.clone(), Arc::clone(&state));
        tokio::spawn(async move {
            let uploaded = timeout(UPLOAD_LIMIT, upload(&*messenger, &cfg, path)).await.unwrap_or_else(|_| Err(anyhow!("it took too long")));
            done.send_replace(match uploaded {
                Ok(Some(image)) => Upload::Done(image),
                Ok(None) => {
                    debug!("a file a reply names is no image Feishu takes; its path stays as text");
                    Upload::Failed { until: Instant::now() + RETRY_REFUSED }
                }
                Err(err) => {
                    warn!(error = %err, "an image a reply names could not be uploaded; its path stays as text");
                    Upload::Failed { until: Instant::now() + if is_rejection(&err) { RETRY_REFUSED } else { RETRY_FAILED } }
                }
            });
        });
        (since, state)
    }

    /// Whether `file` is to stay text; one that failed long enough ago is forgotten.
    fn stays_text(&self, file: &FileKey) -> bool {
        let mut uploads = self.uploads.lock();
        let until = match uploads.get(file).map(|tracked| tracked.state.borrow().clone()) {
            Some(Upload::Failed { until }) => until,
            _ => return false,
        };
        if until <= Instant::now() {
            uploads.remove(file);
            return false;
        }
        true
    }

    /// The card `message_id` is gone, or shows something else now.
    pub(super) fn forget_card(&self, message_id: &str) {
        self.late.lock().remove(message_id);
    }

    /// The block's topic is over: its cards are not to be updated with what they showed before.
    pub(super) fn forget_block(&self, block_id: &str) {
        self.late.lock().retain(|_, late| late.block_id != block_id);
    }

    pub(super) fn begin_pass(&self) {
        *self.waited.lock() = Duration::ZERO;
    }
}

/// The files `names` mean, with each name's number of its file.
fn look_up(names: Vec<String>, bot: &str) -> (Vec<FileKey>, HashMap<String, usize>) {
    let home = fugue_conversations::named_images::home_dir();
    let mut files: Vec<FileKey> = Vec::new();
    let mut numbers = HashMap::new();
    for name in names.into_iter().take(MAX_LOOKUPS) {
        let file = files_meant(&name, &home).into_iter().find_map(|path| {
            let meta = std::fs::metadata(&path).ok().filter(|m| m.is_file() && (1..=MAX_FILE_BYTES).contains(&m.len()))?;
            Some(FileKey { bot: bot.to_string(), path: path.canonicalize().ok()?, modified: meta.modified().ok(), len: meta.len() })
        });
        let Some(file) = file else { continue };
        let number = files.iter().position(|f| f.path == file.path).unwrap_or(files.len());
        if number == files.len() {
            files.push(file);
        }
        numbers.insert(name, number);
    }
    (files, numbers)
}

/// Uploads the image at `path`. None when it is not one Feishu takes.
async fn upload(messenger: &dyn FeishuMessenger, cfg: &FeishuConfigDto, path: PathBuf) -> Result<Option<CardImage>> {
    let folder = path.parent().unwrap_or(&path).to_path_buf();
    let mut bytes = fugue_conversations::folder_wait::within_async(&folder, FILE_WAIT, move || std::fs::read(path)).await??;
    let mut kind = image_file(&bytes);
    if let ImageFile::Redraw { longest } = kind {
        let Some(redrawn) = redraw(bytes, longest).await? else { return Ok(None) };
        bytes = redrawn;
        kind = image_file(&bytes);
    }
    let ImageFile::Fits { extension, width, height } = kind else { return Ok(None) };
    let key = messenger.upload_image(cfg, &format!("image.{extension}"), bytes).await?;
    Ok(Some(CardImage { key, width, height }))
}

/// `image` as a JPEG, its longer side `longest` if given, by the tool macOS has for it. None
/// where there is none, or when it cannot read the image.
#[cfg(target_os = "macos")]
async fn redraw(image: Vec<u8>, longest: Option<u32>) -> Result<Option<Vec<u8>>> {
    struct Scratch(PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }
    let scratch = |kind: &str| Scratch(std::env::temp_dir().join(format!("fugue-card-image-{}.{kind}", uuid::Uuid::new_v4())));
    let (from, to) = (scratch("in"), scratch("jpg"));
    tokio::fs::write(&from.0, image).await?;
    let mut sips = tokio::process::Command::new("/usr/bin/sips");
    sips.args(["-s", "format", "jpeg", "-s", "formatOptions", "85"]);
    if let Some(longest) = longest {
        sips.args(["-Z", &longest.to_string()]);
    }
    sips.arg(&from.0).arg("--out").arg(&to.0).kill_on_drop(true);
    if !sips.output().await?.status.success() {
        return Ok(None);
    }
    Ok(tokio::fs::read(&to.0).await.ok())
}

#[cfg(not(target_os = "macos"))]
async fn redraw(_: Vec<u8>, _: Option<u32>) -> Result<Option<Vec<u8>>> {
    Ok(None)
}

impl FeishuService {
    /// `card` with the images its reply names, once those that were just found have had a moment
    /// to upload.
    async fn show_images(&self, cfg: &FeishuConfigDto, block_id: &str, card: &Value) -> Shown {
        let names = named_in(card);
        // A path in a terminal of another host is a file of that host.
        if names.is_empty() || fugue_web::web_terminal::remote::is_remote_id(block_id) {
            return Shown::default();
        }
        let bot = format!("{} {}", cfg.domain.api_base_url(), cfg.app_id.trim());
        let lookup = tokio::task::spawn_blocking(move || look_up(names, &bot));
        let Ok(Ok((files, numbers))) = timeout(LOOKUP_LIMIT, lookup).await else { return Shown::default() };

        let messenger = self.messenger();
        let images = &self.sync.images;
        let wanted = files.iter().enumerate().filter(|(_, file)| !images.stays_text(file)).take(MAX_CARD_IMAGES);
        let uploads: Vec<_> = wanted.map(|(number, file)| (number, images.upload(&messenger, cfg, file))).collect();
        let patience = self.sync.timing().image_wait;
        let began = Instant::now();
        let give_up = began + patience.saturating_sub(*images.waited.lock());
        let mut shown = Shown::default();
        let mut there: HashMap<usize, CardImage> = HashMap::new();
        for (number, (since, state)) in uploads {
            let mut upload = state.subscribe();
            let _ = timeout_at(give_up.min(since + patience), upload.wait_for(|state| *state != Upload::Running)).await;
            let now = upload.borrow().clone();
            match now {
                Upload::Running => shown.running.push(upload),
                Upload::Done(image) => {
                    there.insert(number, image);
                    shown.states.push(state);
                }
                Upload::Failed { .. } => {}
            }
        }
        *images.waited.lock() += began.elapsed();
        let by_name = numbers.into_iter().filter_map(|(name, number)| Some((name, (number, there.get(&number)?.clone())))).collect();
        shown.card = with_images(card, &by_name);
        shown
    }

    /// Sends `card` of the block's topic with the images its reply names; its message id. A card
    /// that names none is sent as it is.
    pub(super) async fn send_card_showing_images(&self, cfg: &FeishuConfigDto, block_id: &str, to: CardTarget<'_>, card: &Value) -> Result<String> {
        let shown = self.show_images(cfg, block_id, card).await;
        let mut sent = self.send_card_to(cfg, &to, shown.card.as_ref().unwrap_or(card)).await;
        let refused = shown.card.is_some() && sent.as_ref().is_err_and(is_rejection);
        if refused {
            sent = self.send_card_to(cfg, &to, card).await;
            if sent.is_ok() {
                warn!("Feishu refused a card with its images; it went out with their paths");
                for state in shown.states {
                    state.send_replace(Upload::Failed { until: Instant::now() + RETRY_REFUSED });
                }
            }
        }
        match (&sent, &to) {
            (Ok(message_id), _) if !shown.running.is_empty() && !refused => {
                let late = LateCard { block_id: block_id.to_string(), card: card.clone(), uploads: shown.running };
                self.sync.images.late.lock().insert(message_id.clone(), late);
            }
            (Ok(message_id), _) => self.sync.images.forget_card(message_id),
            // It may be given up on; if not, its next update brings the images.
            (Err(_), CardTarget::Card(message_id)) => self.sync.images.forget_card(message_id),
            (Err(_), _) => {}
        }
        sent
    }

    async fn send_card_to(&self, cfg: &FeishuConfigDto, to: &CardTarget<'_>, card: &Value) -> Result<String> {
        match to {
            CardTarget::Thread { root } => self.messenger().reply_card_in_thread(cfg, root, card).await,
            CardTarget::Chat { receive_id, receive_type } => self.messenger().post_card(cfg, receive_id, receive_type, card).await,
            CardTarget::Card(id) => self.messenger().patch_card(cfg, id, card).await.map(|()| id.to_string()),
        }
    }

    /// Updates a card of the block's topic (`send_card_showing_images`).
    pub(super) async fn patch_session_card(&self, cfg: &FeishuConfigDto, block_id: &str, message_id: &str, card: &Value) -> Result<()> {
        self.send_card_showing_images(cfg, block_id, CardTarget::Card(message_id), card).await.map(|_| ())
    }

    /// Updates the cards that went out before their images were there, each once.
    pub(super) async fn show_late_images(&self, cfg: &FeishuConfigDto) {
        let ready: HashSet<String> = {
            let mut late = self.sync.images.late.lock();
            let state = |upload: &watch::Receiver<Upload>| upload.borrow().clone();
            // Nothing to add: every image it waited for failed.
            late.retain(|_, card| !card.uploads.iter().all(|upload| matches!(state(upload), Upload::Failed { .. })));
            late.iter().filter(|(_, card)| card.uploads.iter().all(|upload| state(upload) != Upload::Running)).map(|(id, _)| id.clone()).collect()
        };
        for message_id in ready {
            let Some(block_id) = self.sync.images.late.lock().get(&message_id).map(|late| late.block_id.clone()) else { continue };
            // Something else is at work on the topic: the next pass looks again.
            if !self.sync.locks.try_lock(&block_id, "late images") {
                continue;
            }
            let late = self.sync.images.late.lock().remove(&message_id);
            if let Some(late) = late {
                if let Err(err) = self.patch_session_card(cfg, &block_id, &message_id, &late.card).await {
                    warn!(card = %message_id, error = %err, "failed to add its images to a card");
                }
                self.sync.images.forget_card(&message_id);
            }
            self.sync.locks.unlock(&block_id);
        }
    }
}
