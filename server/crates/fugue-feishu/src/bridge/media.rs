//! Images, files and voice messages sent to the bot, made into a prompt: a port of the app's
//! `FeishuInboundImageDownloader`, `FeishuInboundAttachmentDownloader` and the media part of
//! `FeishuBridgeAuthorization` (`resolveImagesForBoundMessage`, `composePrompt`, the per-message
//! cache a quoting reply reads, `postMediaDownloadErrorCard`).
//!
//! Downloads go to the server's runtime media directory (`<media>/images`,
//! `<media>/attachments`; the directory 0700 and the files 0600 on Unix), never above the size
//! caps (images 20 MB, files 50 MB), and files older than an hour are swept on the next
//! download. A message's media is cached by message id for an hour so a reply that quotes it
//! reuses the files; otherwise the quoted message is fetched and its media downloaded.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use fugue_protocol::FeishuConfigDto;
use parking_lot::Mutex;
use tracing::warn;
use uuid::Uuid;

use super::auth;
use crate::card20;
use crate::inbound::{FeishuAttachmentKind, FeishuFileReference, FeishuInboundMessage};
use crate::FeishuService;
use fugue_conversations::i18n::l;

/// The feature string: the server downloads the images, files and voice messages sent to the
/// bot (and those of the messages a reply quotes) into prompts.
pub const FEATURE: &str = "feishu_media.v1";

/// `FeishuInboundImageDownloader.defaultMaxBytes`.
pub const MAX_IMAGE_BYTES: usize = 20 * 1_048_576;
/// `FeishuInboundAttachmentDownloader.defaultMaxBytes`.
pub const MAX_ATTACHMENT_BYTES: usize = 50 * 1_048_576;
/// `defaultMaxAge`: downloads and cached message media older than this are dropped.
pub const MAX_AGE: Duration = Duration::from_secs(3600);
/// `defaultMaxImagesPerMessage` / `defaultMaxAttachmentsPerMessage`.
pub const MAX_PER_MESSAGE: usize = 8;
/// `maxCachedImageEntries`.
const MAX_CACHED_MESSAGES: usize = 128;

/// Why a download failed (`FeishuImageDownloadError` / `FeishuAttachmentDownloadError`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DownloadError {
    NotConfigured,
    InvalidReference,
    HttpStatus(u16),
    UnexpectedContentType(String),
    TooLarge(usize),
    EmptyBody,
    Storage(String),
    Unsupported,
}

impl DownloadError {
    /// The app's message for it, for an image or an attachment.
    pub fn describe(&self, image: bool) -> String {
        let what = if image { "image" } else { "attachment" };
        match self {
            Self::NotConfigured => l("Feishu bot credentials are not configured."),
            Self::InvalidReference => {
                if image {
                    l("Image message is missing a valid message_id or image_key.")
                } else {
                    l("Attachment message is missing a valid message_id or file_key.")
                }
            }
            Self::HttpStatus(code) if *code == 401 || *code == 403 => fugue_conversations::lf!(
                &format!("Feishu denied {what} download (HTTP %d). Check that the bot has the im:resource permission."),
                i64::from(*code)
            ),
            Self::HttpStatus(code) => fugue_conversations::lf!(&format!("Feishu {what} download failed with HTTP %d."), i64::from(*code)),
            Self::UnexpectedContentType(raw) => fugue_conversations::lf!(
                "Feishu returned a non-image response (%@). Check that the bot has the im:resource permission.",
                if raw.is_empty() { "unknown" } else { raw.as_str() }
            ),
            Self::TooLarge(max) => {
                let mb = (max / 1_048_576).max(1) as i64;
                if image {
                    fugue_conversations::lf!("Image exceeds the %d MB size limit.", mb)
                } else {
                    fugue_conversations::lf!("Attachment exceeds the %d MB size limit.", mb)
                }
            }
            Self::EmptyBody => {
                if image {
                    l("Feishu returned an empty image body.")
                } else {
                    l("Feishu returned an empty attachment body.")
                }
            }
            Self::Storage(detail) => {
                if image {
                    fugue_conversations::lf!("Failed to save downloaded image locally: %@", detail.as_str())
                } else {
                    fugue_conversations::lf!("Failed to save downloaded attachment locally: %@", detail.as_str())
                }
            }
            Self::Unsupported => {
                if image {
                    l("Image download is not supported by the active Feishu transport.")
                } else {
                    l("Attachment download is not supported by the active Feishu transport.")
                }
            }
        }
    }
}

/// A downloaded resource's body (at most the cap the caller asked for).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ResourceBody {
    /// The `Content-Type` header as sent.
    pub content_type: String,
    pub bytes: Vec<u8>,
}

/// A file or voice message saved locally (`FeishuDownloadedAttachment`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DownloadedAttachment {
    pub path: PathBuf,
    pub file_name: String,
    pub content_type: String,
    pub byte_count: usize,
    pub kind: FeishuAttachmentKind,
    pub duration_ms: Option<i64>,
}

/// `normalizedContentType`: the media type, lowercased, without parameters.
pub fn normalized_content_type(raw: &str) -> String {
    raw.split(';').next().unwrap_or("").trim().to_lowercase()
}

/// `FeishuInboundImageDownloader.fileExtension(for:)`.
pub fn image_extension(content_type: &str) -> &'static str {
    match content_type {
        "image/jpeg" | "image/jpg" => "jpg",
        "image/png" => "png",
        "image/gif" => "gif",
        "image/webp" => "webp",
        "image/heic" | "image/heif" => "heic",
        "image/bmp" => "bmp",
        "image/tiff" => "tiff",
        _ => "img",
    }
}

/// `FeishuInboundAttachmentDownloader.defaultExtension(for:kind:)`.
pub fn default_attachment_extension(content_type: &str, kind: FeishuAttachmentKind) -> &'static str {
    match content_type {
        "audio/ogg" | "audio/opus" => "opus",
        "audio/mpeg" | "audio/mp3" => "mp3",
        "audio/wav" | "audio/x-wav" => "wav",
        "audio/mp4" | "audio/m4a" => "m4a",
        "application/pdf" => "pdf",
        "application/zip" => "zip",
        "application/json" => "json",
        "text/plain" => "txt",
        "text/markdown" => "md",
        "text/csv" => "csv",
        "video/mp4" => "mp4",
        _ if kind == FeishuAttachmentKind::Audio => "opus",
        _ => "bin",
    }
}

/// `inferFeishuUploadFileType`: Feishu's `file_type` for an upload, from the extension.
pub fn upload_file_type(path: &Path) -> &'static str {
    let ext = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    match ext.as_str() {
        "opus" | "ogg" => "opus",
        "mp4" => "mp4",
        "pdf" => "pdf",
        "doc" | "docx" => "doc",
        "xls" | "xlsx" => "xls",
        "ppt" | "pptx" => "ppt",
        _ => "stream",
    }
}

/// `sanitizedFileName`: one safe path component (no separators, control characters or `..`),
/// keeping the original name and extension where it can.
pub fn sanitized_file_name(preferred: Option<&str>, content_type: &str, kind: FeishuAttachmentKind) -> String {
    let raw_base = preferred
        .filter(|p| !p.trim().is_empty())
        .map(|p| p.rsplit(['/', '\\']).find(|c| !c.is_empty()).unwrap_or("").to_string())
        .unwrap_or_default();
    let cleaned: String = raw_base
        .chars()
        .map(|c| if (c as u32) < 0x20 || c as u32 == 0x7F || matches!(c, '/' | '\\' | ':') { '_' } else { c })
        .collect();
    let mut sanitized = cleaned.trim_matches(|c: char| c.is_whitespace() || c == '.').to_string();
    if sanitized.is_empty() || sanitized == "." || sanitized == ".." {
        let ext = default_attachment_extension(content_type, kind);
        sanitized = if kind == FeishuAttachmentKind::Audio { format!("voice.{ext}") } else { format!("attachment.{ext}") };
    } else if !sanitized.contains('.') && kind == FeishuAttachmentKind::Audio {
        sanitized = format!("{sanitized}.{}", default_attachment_extension(content_type, kind));
    }
    if sanitized.chars().count() > 120 {
        let (stem, ext) = match sanitized.rfind('.') {
            Some(i) if i > 0 => (sanitized[..i].to_string(), sanitized[i + 1..].to_string()),
            _ => (sanitized.clone(), String::new()),
        };
        sanitized = if !ext.is_empty() && ext.chars().count() <= 12 {
            format!("{}.{ext}", stem.chars().take(100).collect::<String>())
        } else {
            sanitized.chars().take(120).collect()
        };
    }
    sanitized
}

/// Strict percent-encoding of one URL path segment (`FeishuEndpoint.messageResource`).
pub fn encode_path_segment(raw: &str) -> String {
    let mut out = String::new();
    for b in raw.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// `/open-apis/im/v1/messages/{id}/resources/{key}?type=…`, or None when an id is blank.
pub fn resource_path(message_id: &str, key: &str, resource_type: &str) -> Option<String> {
    let (id, key) = (message_id.trim(), key.trim());
    if id.is_empty() || key.is_empty() {
        return None;
    }
    Some(format!(
        "/open-apis/im/v1/messages/{}/resources/{}?type={resource_type}",
        encode_path_segment(id),
        encode_path_segment(key)
    ))
}

/// Where downloads are written, and their sweeping.
#[derive(Debug, Clone)]
pub struct MediaStore {
    pub images_dir: PathBuf,
    pub attachments_dir: PathBuf,
    pub max_age: Duration,
}

impl MediaStore {
    pub fn new(media_dir: &Path) -> Self {
        Self { images_dir: media_dir.join("images"), attachments_dir: media_dir.join("attachments"), max_age: MAX_AGE }
    }

    /// An image body saved as `feishu-img-<uuid>.<ext>`: its path. Only `image/*` bodies.
    pub fn save_image(&self, body: &ResourceBody) -> Result<PathBuf, DownloadError> {
        let content_type = normalized_content_type(&body.content_type);
        if !content_type.starts_with("image/") {
            return Err(DownloadError::UnexpectedContentType(body.content_type.clone()));
        }
        if body.bytes.is_empty() {
            return Err(DownloadError::EmptyBody);
        }
        prepare_dir(&self.images_dir, self.max_age)?;
        let path = self.images_dir.join(format!("feishu-img-{}.{}", Uuid::new_v4(), image_extension(&content_type)));
        write_new_private(&path, &body.bytes)?;
        Ok(path)
    }

    /// A file or voice body saved as `<8 hex>-<sanitized name>`.
    pub fn save_attachment(&self, body: &ResourceBody, reference: &FeishuFileReference) -> Result<DownloadedAttachment, DownloadError> {
        if body.bytes.is_empty() {
            return Err(DownloadError::EmptyBody);
        }
        let content_type = normalized_content_type(&body.content_type);
        prepare_dir(&self.attachments_dir, self.max_age)?;
        let name = sanitized_file_name(reference.file_name.as_deref(), &content_type, reference.kind);
        let prefix: String = Uuid::new_v4().simple().to_string().chars().take(8).collect();
        let path = self.attachments_dir.join(format!("{prefix}-{name}"));
        write_new_private(&path, &body.bytes)?;
        Ok(DownloadedAttachment {
            path,
            file_name: name,
            content_type,
            byte_count: body.bytes.len(),
            kind: reference.kind,
            duration_ms: reference.duration_ms,
        })
    }
}

/// The directory (0700 on Unix) with files older than `max_age` removed.
fn prepare_dir(dir: &Path, max_age: Duration) -> Result<(), DownloadError> {
    std::fs::create_dir_all(dir).map_err(|e| DownloadError::Storage(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    sweep_stale_files(dir, max_age, SystemTime::now());
    Ok(())
}

/// `sweepStaleFiles`: removes the directory's files last modified before `now - max_age`.
pub fn sweep_stale_files(dir: &Path, max_age: Duration, now: SystemTime) {
    if max_age.is_zero() {
        return;
    }
    let Some(cutoff) = now.checked_sub(max_age) else { return };
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.to_string_lossy().starts_with('.') {
            continue;
        }
        let Ok(meta) = entry.metadata() else { continue };
        if !meta.is_file() {
            continue;
        }
        if meta.modified().is_ok_and(|m| m < cutoff) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

fn write_new_private(path: &Path, bytes: &[u8]) -> Result<(), DownloadError> {
    use std::io::Write;
    let result = fugue_conversations::private_file::open_private(path).and_then(|mut f| f.write_all(bytes));
    if let Err(err) = result {
        let _ = std::fs::remove_file(path);
        return Err(DownloadError::Storage(err.to_string()));
    }
    Ok(())
}

/// One message's media as cached for a reply that quotes it.
#[derive(Debug, Clone)]
struct CachedMedia {
    chat_id: String,
    images: Option<Vec<String>>,
    attachments: Option<Vec<DownloadedAttachment>>,
    saved_at: SystemTime,
}

/// The per-message cache (`recentInboundImages` / `recentInboundAttachments`).
#[derive(Default)]
pub struct MediaState {
    cache: Mutex<HashMap<String, CachedMedia>>,
}

impl MediaState {
    fn prune(cache: &mut HashMap<String, CachedMedia>, now: SystemTime) {
        cache.retain(|_, v| now.duration_since(v.saved_at).map_or(true, |age| age <= MAX_AGE));
        if cache.len() > MAX_CACHED_MESSAGES {
            let mut by_age: Vec<(String, SystemTime)> = cache.iter().map(|(k, v)| (k.clone(), v.saved_at)).collect();
            by_age.sort_by_key(|(_, t)| *t);
            let overflow = cache.len() - MAX_CACHED_MESSAGES;
            for (key, _) in by_age.into_iter().take(overflow) {
                cache.remove(&key);
            }
        }
    }

    fn store_images(&self, message_id: &str, chat_id: &str, paths: &[String]) {
        let id = message_id.trim();
        if id.is_empty() {
            return;
        }
        let mut cache = self.cache.lock();
        Self::prune(&mut cache, SystemTime::now());
        let entry = cache.entry(id.to_string()).or_insert_with(|| CachedMedia {
            chat_id: chat_id.to_string(),
            images: None,
            attachments: None,
            saved_at: SystemTime::now(),
        });
        entry.images = Some(paths.to_vec());
        entry.saved_at = SystemTime::now();
    }

    fn store_attachments(&self, message_id: &str, chat_id: &str, items: &[DownloadedAttachment]) {
        let id = message_id.trim();
        if id.is_empty() {
            return;
        }
        let mut cache = self.cache.lock();
        Self::prune(&mut cache, SystemTime::now());
        let entry = cache.entry(id.to_string()).or_insert_with(|| CachedMedia {
            chat_id: chat_id.to_string(),
            images: None,
            attachments: None,
            saved_at: SystemTime::now(),
        });
        entry.attachments = Some(items.to_vec());
        entry.saved_at = SystemTime::now();
    }

    /// The cached images of `message_id` in `chat_id`: None when unknown (or their files are
    /// gone), `[]` when it had none.
    fn cached_images(&self, message_id: &str, chat_id: &str) -> Option<Vec<String>> {
        let id = message_id.trim();
        let mut cache = self.cache.lock();
        Self::prune(&mut cache, SystemTime::now());
        let entry = cache.get_mut(id)?;
        if !entry.chat_id.is_empty() && !chat_id.is_empty() && entry.chat_id != chat_id {
            return None;
        }
        let images = entry.images.clone()?;
        if images.is_empty() {
            return Some(images);
        }
        let existing: Vec<String> = images.into_iter().filter(|p| Path::new(p).exists()).collect();
        if existing.is_empty() {
            entry.images = None;
            return None;
        }
        Some(existing)
    }

    fn cached_attachments(&self, message_id: &str, chat_id: &str) -> Option<Vec<DownloadedAttachment>> {
        let id = message_id.trim();
        let mut cache = self.cache.lock();
        Self::prune(&mut cache, SystemTime::now());
        let entry = cache.get_mut(id)?;
        if !entry.chat_id.is_empty() && !chat_id.is_empty() && entry.chat_id != chat_id {
            return None;
        }
        let items = entry.attachments.clone()?;
        if items.is_empty() {
            return Some(items);
        }
        let existing: Vec<DownloadedAttachment> = items.into_iter().filter(|a| a.path.exists()).collect();
        if existing.is_empty() {
            entry.attachments = None;
            return None;
        }
        Some(existing)
    }
}

/// The media of one message, downloaded (`InboundImageResolution`).
#[derive(Debug, Clone, Default)]
pub struct MediaResolution {
    pub direct_paths: Vec<String>,
    pub quoted_paths: Vec<String>,
    pub direct_attachments: Vec<DownloadedAttachment>,
    pub quoted_attachments: Vec<DownloadedAttachment>,
    pub attempted_images: usize,
    pub attempted_attachments: usize,
    /// The first failure, and whether it was an image's.
    pub first_error: Option<(DownloadError, bool)>,
}

impl MediaResolution {
    pub fn all_paths(&self) -> Vec<String> {
        self.direct_paths.iter().chain(&self.quoted_paths).cloned().collect()
    }
    pub fn all_attachments(&self) -> Vec<DownloadedAttachment> {
        self.direct_attachments.iter().chain(&self.quoted_attachments).cloned().collect()
    }
    /// Something was to be downloaded and nothing was.
    pub fn failed_entirely(&self) -> bool {
        self.direct_paths.is_empty()
            && self.quoted_paths.is_empty()
            && self.direct_attachments.is_empty()
            && self.quoted_attachments.is_empty()
            && self.attempted_images + self.attempted_attachments > 0
    }
    /// The quoted message's media as context lines: its images, then its attachments.
    pub fn quoted_media_lines(&self) -> Vec<String> {
        self.quoted_paths.iter().cloned().chain(self.quoted_attachments.iter().map(attachment_descriptor)).collect()
    }
    /// The prompt for `text` with this message's own media only.
    pub fn direct_prompt(&self, text: &str) -> String {
        compose_prompt(text, &self.direct_paths, &self.direct_attachments)
    }
    /// The prompt for `text` with this media (`composePrompt`).
    pub fn prompt(&self, text: &str) -> String {
        compose_prompt(text, &self.all_paths(), &self.all_attachments())
    }
    /// The error card's title and body (`postMediaDownloadErrorCard`): the first failure's
    /// message, else the generic one, for an attachment when no image was attempted.
    pub fn error_text(&self) -> (String, String) {
        let attachment_only = self.attempted_images == 0;
        let (title, default_body) = if attachment_only {
            (l("Attachment Download Failed"), l("Could not download the attachment from Feishu. Please try sending it again."))
        } else {
            (l("Image Download Failed"), l("Could not download the image from Feishu. Please try sending it again."))
        };
        let body = self
            .first_error
            .as_ref()
            .map(|(err, image)| err.describe(*image))
            .filter(|d| !d.trim().is_empty())
            .unwrap_or(default_body);
        (title, body)
    }
    fn note_error(&mut self, error: DownloadError, image: bool) {
        if self.first_error.is_none() {
            self.first_error = Some((error, image));
        }
    }
}

/// `composePrompt(text:imagePaths:attachments:)`.
pub fn compose_prompt(text: &str, image_paths: &[String], attachments: &[DownloadedAttachment]) -> String {
    let clean = text.trim();
    let mut paths: Vec<&str> = Vec::new();
    for p in image_paths {
        let p = p.trim();
        if !p.is_empty() && !paths.contains(&p) {
            paths.push(p);
        }
    }
    let mut unique: Vec<&DownloadedAttachment> = Vec::new();
    for a in attachments {
        if !unique.iter().any(|u| u.path == a.path) {
            unique.push(a);
        }
    }
    if paths.is_empty() && unique.is_empty() {
        return clean.to_string();
    }
    if unique.is_empty() {
        if clean.is_empty() {
            let prefix = if paths.len() == 1 { l("Please inspect this image:") } else { l("Please inspect these images:") };
            return format!("{prefix} {}", paths.join(" "));
        }
        if clean.contains('\n') || clean.contains('\r') {
            return format!("{clean}\n{}", paths.join("\n"));
        }
        return format!("{clean} {}", paths.join(" "));
    }
    let parts: Vec<String> =
        paths.iter().map(|p| p.to_string()).chain(unique.iter().map(|a| attachment_descriptor(a))).collect();
    if clean.is_empty() {
        let prefix = if parts.len() == 1 { l("Please inspect this attachment:") } else { l("Please inspect these attachments:") };
        return format!("{prefix}\n{}", parts.join("\n"));
    }
    format!("{clean}\n{}", parts.join("\n"))
}

/// `formatAttachmentDescriptor`.
pub fn attachment_descriptor(a: &DownloadedAttachment) -> String {
    let path = a.path.to_string_lossy();
    match a.kind {
        FeishuAttachmentKind::Audio => match a.duration_ms.filter(|ms| *ms > 0) {
            Some(ms) => format!("[Attached audio ({:.1}s): {path}]", ms as f64 / 1000.0),
            None => format!("[Attached audio: {path}]"),
        },
        FeishuAttachmentKind::File => format!("[Attached file ({}): {path}]", a.file_name),
    }
}

/// A snapshot's files and voice messages as download references.
fn file_references(snapshot: &super::quoted::QuotedMessageSnapshot) -> Vec<FeishuFileReference> {
    snapshot
        .file_refs
        .iter()
        .map(|f| FeishuFileReference {
            message_id: f.message_id.clone(),
            file_key: f.file_key.clone(),
            file_name: f.file_name.clone(),
            kind: match f.kind {
                super::quoted::FileKind::Audio => FeishuAttachmentKind::Audio,
                super::quoted::FileKind::File => FeishuAttachmentKind::File,
            },
            duration_ms: f.duration_ms,
        })
        .collect()
}

/// The first `MAX_PER_MESSAGE` distinct non-blank references.
fn unique_images(refs: &[(String, String)]) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    for (id, key) in refs {
        if id.trim().is_empty() || key.trim().is_empty() {
            continue;
        }
        let r = (id.clone(), key.clone());
        if !out.contains(&r) && out.len() < MAX_PER_MESSAGE {
            out.push(r);
        }
    }
    out
}

fn unique_files(refs: &[FeishuFileReference]) -> Vec<FeishuFileReference> {
    let mut out: Vec<FeishuFileReference> = Vec::new();
    for r in refs {
        if r.message_id.trim().is_empty() || r.file_key.trim().is_empty() {
            continue;
        }
        if !out.contains(r) && out.len() < MAX_PER_MESSAGE {
            out.push(r.clone());
        }
    }
    out
}

/// Whether a message carries something to type (`messageHasDeliverableContent`): text, its own
/// media, or a parent (quoted message) that is not one of the topic's cards.
pub fn has_deliverable_content(msg: &FeishuInboundMessage, text: &str, topic_message: &(dyn Fn(&str) -> bool + Sync)) -> bool {
    if !text.trim().is_empty() || !msg.image_keys.is_empty() || !msg.file_attachments.is_empty() {
        return true;
    }
    quoted_parent(msg).is_some_and(|parent| !topic_message(&parent))
}

/// The message a reply quotes, when it is not the message itself.
fn quoted_parent(msg: &FeishuInboundMessage) -> Option<String> {
    let parent = msg.parent_id.as_deref().map(str::trim).filter(|p| !p.is_empty())?;
    (parent != msg.message_id).then(|| parent.to_string())
}

impl FeishuService {
    fn media_store(&self) -> MediaStore {
        MediaStore::new(&self.media_dir)
    }

    async fn download_images(&self, cfg: &FeishuConfigDto, refs: &[(String, String)], out: &mut MediaResolution) -> Vec<String> {
        let refs = unique_images(refs);
        out.attempted_images += refs.len();
        let mut paths = Vec::new();
        for (message_id, key) in refs {
            let fetched = if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
                Err(DownloadError::NotConfigured)
            } else {
                self.messenger().fetch_resource(cfg, &message_id, &key, "image", MAX_IMAGE_BYTES).await
            };
            match fetched.and_then(|body| self.media_store().save_image(&body)) {
                Ok(path) => paths.push(path.to_string_lossy().into_owned()),
                Err(err) => {
                    warn!(message_id, key, error = %err.describe(true), "failed to download a Feishu image");
                    out.note_error(err, true);
                }
            }
        }
        paths
    }

    async fn download_files(&self, cfg: &FeishuConfigDto, refs: &[FeishuFileReference], out: &mut MediaResolution) -> Vec<DownloadedAttachment> {
        let refs = unique_files(refs);
        out.attempted_attachments += refs.len();
        let mut items = Vec::new();
        for reference in refs {
            let fetched = if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
                Err(DownloadError::NotConfigured)
            } else {
                self.messenger()
                    .fetch_resource(cfg, &reference.message_id, &reference.file_key, "file", MAX_ATTACHMENT_BYTES)
                    .await
            };
            match fetched.and_then(|body| self.media_store().save_attachment(&body, &reference)) {
                Ok(item) => items.push(item),
                Err(err) => {
                    warn!(message_id = %reference.message_id, key = %reference.file_key, error = %err.describe(false), "failed to download a Feishu attachment");
                    out.note_error(err, false);
                }
            }
        }
        items
    }

    /// The message's own images and attachments, downloaded (and cached for a reply that
    /// quotes it). A new message's media: the launcher's first prompt.
    pub(crate) async fn download_direct_media(&self, msg: &FeishuInboundMessage) -> MediaResolution {
        let cfg = self.get_config();
        let mut out = MediaResolution::default();
        let image_refs: Vec<(String, String)> = msg.image_keys.iter().map(|k| (msg.message_id.clone(), k.clone())).collect();
        if !image_refs.is_empty() {
            out.direct_paths = self.download_images(&cfg, &image_refs, &mut out).await;
            if !out.direct_paths.is_empty() {
                self.media.store_images(&msg.message_id, &msg.chat_id, &out.direct_paths);
            }
        }
        if !msg.file_attachments.is_empty() {
            out.direct_attachments = self.download_files(&cfg, &msg.file_attachments, &mut out).await;
            if !out.direct_attachments.is_empty() {
                self.media.store_attachments(&msg.message_id, &msg.chat_id, &out.direct_attachments);
            }
        }
        out
    }

    /// `resolveImagesForBoundMessage`: the message's own media, and the media of the message it
    /// quotes (from the cache, else fetched) unless that is one of the topic's cards
    /// (`topic_message`).
    pub(crate) async fn resolve_message_media(&self, msg: &FeishuInboundMessage, topic_message: &(dyn Fn(&str) -> bool + Sync)) -> MediaResolution {
        let cfg = self.get_config();
        let mut out = MediaResolution::default();
        let image_refs: Vec<(String, String)> = msg.image_keys.iter().map(|k| (msg.message_id.clone(), k.clone())).collect();
        if !image_refs.is_empty() {
            out.direct_paths = self.download_images(&cfg, &image_refs, &mut out).await;
            if !out.direct_paths.is_empty() {
                self.media.store_images(&msg.message_id, &msg.chat_id, &out.direct_paths);
            }
        } else {
            self.media.store_images(&msg.message_id, &msg.chat_id, &[]);
        }
        if !msg.file_attachments.is_empty() {
            out.direct_attachments = self.download_files(&cfg, &msg.file_attachments, &mut out).await;
            if !out.direct_attachments.is_empty() {
                self.media.store_attachments(&msg.message_id, &msg.chat_id, &out.direct_attachments);
            }
        } else {
            self.media.store_attachments(&msg.message_id, &msg.chat_id, &[]);
        }

        let Some(parent) = quoted_parent(msg) else { return out };
        let cached_images = self.media.cached_images(&parent, &msg.chat_id);
        let cached_files = self.media.cached_attachments(&parent, &msg.chat_id);
        if let Some(images) = &cached_images {
            out.quoted_paths = images.clone();
        }
        if let Some(files) = &cached_files {
            out.quoted_attachments = files.clone();
        }
        if (cached_images.is_some() && cached_files.is_some()) || topic_message(&parent) {
            return out;
        }
        // The quoted message as `fetchMessageSnapshot` reads it (`bridge::quoted`).
        let snapshot = if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            None
        } else {
            self.fetch_message_snapshot(&parent).await
        };
        let Some(snapshot) = snapshot else {
            if cached_images.is_none() {
                self.media.store_images(&parent, &msg.chat_id, &[]);
            }
            if cached_files.is_none() {
                self.media.store_attachments(&parent, &msg.chat_id, &[]);
            }
            return out;
        };
        let images: Vec<(String, String)> = snapshot.image_refs.iter().map(|r| (r.message_id.clone(), r.image_key.clone())).collect();
        let files = file_references(&snapshot);
        if cached_images.is_none() {
            out.quoted_paths = self.download_images(&cfg, &images, &mut out).await;
            self.media.store_images(&parent, &msg.chat_id, &out.quoted_paths);
        }
        if cached_files.is_none() {
            out.quoted_attachments = self.download_files(&cfg, &files, &mut out).await;
            self.media.store_attachments(&parent, &msg.chat_id, &out.quoted_attachments);
        }
        out
    }

    /// The media of a quoted or forwarded message outside any topic
    /// (`handleUnboundQuotedOrForwardedMessage`): the quoted message's (from the cache, else
    /// the snapshot's references) as `quoted_*`, and the message's own as `direct_*`.
    pub(crate) async fn quoted_message_media(
        &self,
        msg: &FeishuInboundMessage,
        reference: &str,
        snapshot: Option<&super::quoted::QuotedMessageSnapshot>,
    ) -> MediaResolution {
        let cfg = self.get_config();
        let mut out = MediaResolution::default();
        let reference = reference.trim();
        match self.media.cached_images(reference, &msg.chat_id).filter(|c| !reference.is_empty() && !c.is_empty()) {
            Some(cached) => out.quoted_paths = cached,
            None => {
                let refs: Vec<(String, String)> =
                    snapshot.map(|s| s.image_refs.iter().map(|r| (r.message_id.clone(), r.image_key.clone())).collect()).unwrap_or_default();
                if !refs.is_empty() {
                    out.quoted_paths = self.download_images(&cfg, &refs, &mut out).await;
                    if !out.quoted_paths.is_empty() && !reference.is_empty() {
                        self.media.store_images(reference, &msg.chat_id, &out.quoted_paths);
                    }
                }
            }
        }
        match self.media.cached_attachments(reference, &msg.chat_id).filter(|c| !reference.is_empty() && !c.is_empty()) {
            Some(cached) => out.quoted_attachments = cached,
            None => {
                let refs: Vec<FeishuFileReference> = snapshot.map(file_references).unwrap_or_default();
                if !refs.is_empty() {
                    out.quoted_attachments = self.download_files(&cfg, &refs, &mut out).await;
                    if !out.quoted_attachments.is_empty() && !reference.is_empty() {
                        self.media.store_attachments(reference, &msg.chat_id, &out.quoted_attachments);
                    }
                }
            }
        }
        let direct = self.download_direct_media(msg).await;
        out.direct_paths = direct.direct_paths;
        out.direct_attachments = direct.direct_attachments;
        out.attempted_images += direct.attempted_images;
        out.attempted_attachments += direct.attempted_attachments;
        if out.first_error.is_none() {
            out.first_error = direct.first_error;
        }
        out
    }

    /// `postMediaDownloadErrorCard` for a topic: in the topic of `topic_root` (or the reply's
    /// own), mentioning the sender (or the owner). A new message's goes through
    /// `reply_status_card` with `media_error_text`.
    pub(crate) async fn post_media_download_error(&self, msg: &FeishuInboundMessage, resolution: &MediaResolution, topic_root: Option<&str>) {
        let (title, body) = resolution.error_text();
        let settings = self.auth_settings();
        let bot = self.runtime.read().bot_identity.bot_open_id.clone();
        let mention = auth::resolved_mention_open_id(Some(&msg.sender_open_id), true, &settings, bot.as_deref());
        let card = card20::build_launcher_status_card_object(
            &format!("⚠️ {title}"),
            &l("Error"),
            "red",
            card20::DEFAULT_STATUS_SUBTITLE,
            &body,
            mention.as_deref(),
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        let cfg = self.get_config();
        let root = msg.root_id.as_deref().filter(|r| !r.is_empty()).or(topic_root.filter(|r| !r.is_empty()));
        let sent = match root {
            Some(root) => self.messenger().reply_card_in_thread(&cfg, root, &card).await,
            None => self.messenger().reply_card(&cfg, &msg.message_id, &card, false).await,
        };
        if let Err(err) = sent {
            warn!(message_id = %msg.message_id, error = %err, "failed to post a media download error");
        }
    }

    /// The prompt a reply in the topic of `block_id` becomes: its text with its media and the
    /// media it quotes. None when the media could not be downloaded at all (the error card was
    /// posted, nothing is typed).
    pub(crate) async fn topic_prompt_with_media(self: &Arc<Self>, msg: &FeishuInboundMessage, text: &str, block_id: Option<&str>) -> Option<String> {
        let binding = block_id.and_then(|b| self.topics.read().binding(b).cloned());
        let root = binding.as_ref().map(|t| t.root_message_id.clone());
        let is_topic_message = |id: &str| binding.as_ref().is_some_and(|t| t.matches_message_id(id));
        let resolution = self.resolve_message_media(msg, &is_topic_message).await;
        if resolution.failed_entirely() {
            self.post_media_download_error(msg, &resolution, root.as_deref()).await;
            return None;
        }
        Some(resolution.prompt(text))
    }
}

#[cfg(test)]
#[path = "media_tests.rs"]
mod tests;
