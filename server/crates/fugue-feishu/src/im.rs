use crate::auth::FeishuAuthClient;
use crate::bridge::media::{self, DownloadError, ResourceBody};
use anyhow::{anyhow, Result};
use fugue_protocol::FeishuConfigDto;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::Arc;
use uuid::Uuid;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct FeishuBotIdentity {
    pub bot_name: Option<String>,
    pub bot_open_id: Option<String>,
    pub avatar_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeishuDiscoveredChat {
    pub chat_id: String,
    pub name: String,
    /// `group`, `topic` or `p2p`; empty when Feishu's list did not say (topic routing then asks
    /// for the chat itself, `fetch_chat_info`).
    pub chat_mode: String,
}

/// `FeishuChatInfo`: what Feishu reports about a chat the bot can see
/// (`GET /im/v1/chats/:chat_id`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FeishuChatInfo {
    pub chat_id: String,
    pub name: String,
    /// `group` (a regular group), `topic` (a topic-only group) or `p2p`; `None` when not reported.
    pub chat_mode: Option<String>,
    pub external: Option<bool>,
    pub user_count: Option<u64>,
}

pub struct FeishuIMClient {
    http: reqwest::Client,
    auth: Arc<FeishuAuthClient>,
}

impl FeishuIMClient {
    pub fn new(http: reqwest::Client, auth: Arc<FeishuAuthClient>) -> Self {
        Self { http, auth }
    }

    /// The caller owns idempotency and decides whether an ambiguous result can be retried.
    pub(crate) async fn post_as_user(&self, cfg: &FeishuConfigDto, token: &str, path: &str, body: Value) -> Result<(u16, Value)> {
        let url = format!("{}{path}", cfg.domain.api_base_url());
        let response = self.http.post(url).bearer_auth(token).json(&body).send().await?;
        Ok((response.status().as_u16(), response.json().await.unwrap_or(Value::Null)))
    }

    pub(crate) async fn authed_request(
        &self,
        cfg: &FeishuConfigDto,
        method: reqwest::Method,
        path_and_query: &str,
        body: Option<Value>,
    ) -> Result<Value> {
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return Err(anyhow!("Feishu App ID and App Secret are required"));
        }
        let base = cfg.domain.api_base_url();
        let token = self
            .auth
            .tenant_access_token(base, cfg.app_id.trim(), cfg.app_secret.trim())
            .await?;
        let url = format!("{base}{path_and_query}");
        let mut req = self.http.request(method, &url).bearer_auth(&token);
        if let Some(b) = body {
            req = req.json(&b);
        }
        let resp = req.send().await?;
        let status = resp.status();
        let val: Value = resp.json().await?;
        let code = val.get("code").and_then(|v| v.as_i64()).unwrap_or(-1);
        if code == 99991663 || code == 99991661 {
            self.auth.invalidate();
        }
        if !status.is_success() || code != 0 {
            let msg = val
                .get("msg")
                .and_then(|v| v.as_str())
                .unwrap_or("Feishu API error");
            return Err(anyhow!(
                "Feishu API error (http={}, code={code}): {msg}",
                status.as_u16()
            ));
        }
        Ok(val)
    }

    pub async fn validate_credentials(&self, cfg: &FeishuConfigDto) -> Result<()> {
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return Err(anyhow!("Feishu App ID and App Secret are required"));
        }
        let _ = self
            .auth
            .tenant_access_token(
                cfg.domain.api_base_url(),
                cfg.app_id.trim(),
                cfg.app_secret.trim(),
            )
            .await?;
        Ok(())
    }

    pub async fn fetch_bot_identity(&self, cfg: &FeishuConfigDto) -> Result<FeishuBotIdentity> {
        let val = self
            .authed_request(cfg, reqwest::Method::GET, "/open-apis/bot/v3/info", None)
            .await?;
        let bot = val.get("bot").unwrap_or(&Value::Null);
        Ok(FeishuBotIdentity {
            bot_name: bot
                .get("app_name")
                .and_then(|v| v.as_str())
                .map(String::from),
            bot_open_id: bot
                .get("open_id")
                .and_then(|v| v.as_str())
                .map(String::from),
            avatar_url: bot
                .get("avatar_url")
                .and_then(|v| v.as_str())
                .map(String::from),
        })
    }

    pub async fn list_chats(&self, cfg: &FeishuConfigDto, limit: usize) -> Result<Vec<FeishuDiscoveredChat>> {
        let val = self
            .authed_request(
                cfg,
                reqwest::Method::GET,
                &format!("/open-apis/im/v1/chats?page_size={}", limit.clamp(1, 100)),
                None,
            )
            .await?;
        let items = val
            .pointer("/data/items")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        Ok(items
            .into_iter()
            .filter_map(|item| {
                let chat_id = item.get("chat_id")?.as_str()?.to_string();
                let name = item
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or(&chat_id)
                    .to_string();
                let chat_mode = item
                    .get("chat_mode")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .unwrap_or("")
                    .to_string();
                Some(FeishuDiscoveredChat {
                    chat_id,
                    name,
                    chat_mode,
                })
            })
            .collect())
    }

    pub async fn post_card(
        &self,
        cfg: &FeishuConfigDto,
        card_json: &Value,
        receive_id: Option<&str>,
        receive_id_type: Option<&str>,
    ) -> Result<String> {
        let target_id = receive_id
            .filter(|s| !s.is_empty())
            .unwrap_or(cfg.receive_id.trim());
        let id_type = receive_id_type
            .filter(|s| !s.is_empty())
            .unwrap_or(cfg.receive_id_type.trim());
        if target_id.is_empty() {
            return Err(anyhow!("Feishu receive_id is required"));
        }
        let content = serde_json::to_string(card_json)?;
        let val = self
            .authed_request(
                cfg,
                reqwest::Method::POST,
                &format!("/open-apis/im/v1/messages?receive_id_type={id_type}"),
                Some(json!({
                    "receive_id": target_id,
                    "msg_type": "interactive",
                    "content": content,
                    "uuid": Uuid::new_v4().to_string(),
                })),
            )
            .await?;
        val.pointer("/data/message_id")
            .and_then(|v| v.as_str())
            .map(String::from)
            .ok_or_else(|| anyhow!("missing message_id in post_card response"))
    }

    pub async fn reply_card_in_thread(
        &self,
        cfg: &FeishuConfigDto,
        root_message_id: &str,
        card_json: &Value,
    ) -> Result<String> {
        self.reply_card(cfg, root_message_id, card_json, true).await
    }

    /// A card replying to `message_id`: inside its topic when `in_thread`, else quoting it in
    /// the chat.
    pub async fn reply_card(
        &self,
        cfg: &FeishuConfigDto,
        root_message_id: &str,
        card_json: &Value,
        in_thread: bool,
    ) -> Result<String> {
        let content = serde_json::to_string(card_json)?;
        let val = self
            .authed_request(
                cfg,
                reqwest::Method::POST,
                &format!("/open-apis/im/v1/messages/{root_message_id}/reply"),
                Some(json!({
                    "msg_type": "interactive",
                    "content": content,
                    "reply_in_thread": in_thread,
                    "uuid": Uuid::new_v4().to_string(),
                })),
            )
            .await?;
        val.pointer("/data/message_id")
            .and_then(|v| v.as_str())
            .map(String::from)
            .ok_or_else(|| anyhow!("missing message_id in reply_card response"))
    }

    pub async fn patch_card(
        &self,
        cfg: &FeishuConfigDto,
        message_id: &str,
        card_json: &Value,
    ) -> Result<()> {
        let content = serde_json::to_string(card_json)?;
        let _ = self
            .authed_request(
                cfg,
                reqwest::Method::PATCH,
                &format!("/open-apis/im/v1/messages/{message_id}"),
                Some(json!({ "content": content })),
            )
            .await?;
        Ok(())
    }

    /// Recalls a message the bot sent.
    pub async fn delete_message(&self, cfg: &FeishuConfigDto, message_id: &str) -> Result<()> {
        let _ = self
            .authed_request(
                cfg,
                reqwest::Method::DELETE,
                &format!("/open-apis/im/v1/messages/{message_id}"),
                None,
            )
            .await?;
        Ok(())
    }

    pub async fn reply_text(
        &self,
        cfg: &FeishuConfigDto,
        root_message_id: &str,
        text: &str,
        in_thread: bool,
    ) -> Result<String> {
        let content = serde_json::to_string(&json!({ "text": text }))?;
        let val = self
            .authed_request(
                cfg,
                reqwest::Method::POST,
                &format!("/open-apis/im/v1/messages/{root_message_id}/reply"),
                Some(json!({
                    "msg_type": "text",
                    "content": content,
                    "reply_in_thread": in_thread,
                    "uuid": Uuid::new_v4().to_string(),
                })),
            )
            .await?;
        val.pointer("/data/message_id")
            .and_then(|v| v.as_str())
            .map(String::from)
            .ok_or_else(|| anyhow!("missing message_id in reply_text response"))
    }

    pub async fn add_reaction(
        &self,
        cfg: &FeishuConfigDto,
        message_id: &str,
        emoji_type: &str,
    ) -> Result<String> {
        let val = self
            .authed_request(
                cfg,
                reqwest::Method::POST,
                &format!("/open-apis/im/v1/messages/{message_id}/reactions"),
                Some(json!({
                    "reaction_type": { "emoji_type": emoji_type }
                })),
            )
            .await?;
        val.pointer("/data/reaction_id")
            .and_then(|v| v.as_str())
            .map(String::from)
            .ok_or_else(|| anyhow!("missing reaction_id"))
    }

    /// A new message of `msg_type` (`text`, `image`, `file`, ...) with `content` (its JSON
    /// object) to `receive_id`; its id.
    pub async fn post_message(
        &self,
        cfg: &FeishuConfigDto,
        receive_id: &str,
        receive_id_type: &str,
        msg_type: &str,
        content: &Value,
    ) -> Result<String> {
        let (id, id_type) = (receive_id.trim(), receive_id_type.trim());
        if id.is_empty() || id_type.is_empty() {
            return Err(anyhow!("Feishu receive_id is required"));
        }
        let val = self
            .authed_request(
                cfg,
                reqwest::Method::POST,
                &format!("/open-apis/im/v1/messages?receive_id_type={id_type}"),
                Some(json!({
                    "receive_id": id,
                    "msg_type": msg_type,
                    "content": serde_json::to_string(content)?,
                    "uuid": Uuid::new_v4().to_string(),
                })),
            )
            .await?;
        val.pointer("/data/message_id")
            .and_then(|v| v.as_str())
            .map(String::from)
            .ok_or_else(|| anyhow!("missing message_id in send response"))
    }

    /// A message of `msg_type` replying to `message_id` (inside its topic when `in_thread`).
    pub async fn reply_message(
        &self,
        cfg: &FeishuConfigDto,
        message_id: &str,
        msg_type: &str,
        content: &Value,
        in_thread: bool,
    ) -> Result<String> {
        let val = self
            .authed_request(
                cfg,
                reqwest::Method::POST,
                &format!("/open-apis/im/v1/messages/{}/reply", media::encode_path_segment(message_id.trim())),
                Some(json!({
                    "msg_type": msg_type,
                    "content": serde_json::to_string(content)?,
                    "reply_in_thread": in_thread,
                    "uuid": Uuid::new_v4().to_string(),
                })),
            )
            .await?;
        val.pointer("/data/message_id")
            .and_then(|v| v.as_str())
            .map(String::from)
            .ok_or_else(|| anyhow!("missing message_id in reply response"))
    }

    /// Uploads a local image (`im/v1/images`, at most 10 MB): its `image_key`.
    pub async fn upload_image(&self, cfg: &FeishuConfigDto, path: &std::path::Path) -> Result<String> {
        let data = read_bounded_upload(path, MAX_UPLOAD_IMAGE_BYTES, "image")?;
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        self.upload_image_data(cfg, &name, data).await
    }

    /// Uploads an image already read, named `name`: its `image_key`.
    pub async fn upload_image_data(&self, cfg: &FeishuConfigDto, name: &str, data: Vec<u8>) -> Result<String> {
        let val = self
            .multipart_upload(cfg, "/open-apis/im/v1/images", vec![("image_type", "message".to_string())], "image", name, data)
            .await?;
        val.pointer("/data/image_key")
            .and_then(Value::as_str)
            .filter(|k| !k.is_empty())
            .map(String::from)
            .ok_or_else(|| anyhow!("Missing image_key in upload response"))
    }

    /// Uploads a local file (`im/v1/files`, at most 30 MB; `file_type` from the extension
    /// unless given): its `file_key`.
    pub async fn upload_file(&self, cfg: &FeishuConfigDto, path: &std::path::Path, file_type: Option<&str>) -> Result<String> {
        let data = read_bounded_upload(path, MAX_UPLOAD_FILE_BYTES, "file")?;
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let file_type = file_type.map(str::trim).filter(|t| !t.is_empty()).unwrap_or_else(|| media::upload_file_type(path));
        let val = self
            .multipart_upload(
                cfg,
                "/open-apis/im/v1/files",
                vec![("file_type", file_type.to_string()), ("file_name", name.clone())],
                "file",
                &name,
                data,
            )
            .await?;
        val.pointer("/data/file_key")
            .and_then(Value::as_str)
            .filter(|k| !k.is_empty())
            .map(String::from)
            .ok_or_else(|| anyhow!("Missing file_key in upload response"))
    }

    /// A multipart upload with the tenant token (refreshed and retried once on 401).
    async fn multipart_upload(
        &self,
        cfg: &FeishuConfigDto,
        path: &str,
        fields: Vec<(&'static str, String)>,
        file_field: &'static str,
        file_name: &str,
        data: Vec<u8>,
    ) -> Result<Value> {
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return Err(anyhow!("Feishu App ID and App Secret are required"));
        }
        let base = cfg.domain.api_base_url();
        let mime = upload_mime_type(file_name);
        let mut retried = false;
        loop {
            let token = self.auth.tenant_access_token(base, cfg.app_id.trim(), cfg.app_secret.trim()).await?;
            let mut form = reqwest::multipart::Form::new();
            for (k, v) in &fields {
                form = form.text(*k, v.clone());
            }
            let part = reqwest::multipart::Part::bytes(data.clone()).file_name(file_name.to_string()).mime_str(mime)?;
            form = form.part(file_field, part);
            let resp = self
                .http
                .post(format!("{base}{path}"))
                .bearer_auth(&token)
                .timeout(std::time::Duration::from_secs(120))
                .multipart(form)
                .send()
                .await?;
            let status = resp.status();
            if status.as_u16() == 401 && !retried {
                retried = true;
                self.auth.invalidate();
                continue;
            }
            let val: Value = resp.json().await.unwrap_or(Value::Null);
            let code = val.get("code").and_then(Value::as_i64).unwrap_or(-1);
            if code == 99991663 || code == 99991661 {
                self.auth.invalidate();
            }
            if !status.is_success() || code != 0 {
                let msg = val.get("msg").and_then(Value::as_str).unwrap_or("Feishu API error");
                return Err(anyhow!("Feishu API error (http={}, code={code}): {msg}", status.as_u16()));
            }
            return Ok(val);
        }
    }

    /// A message's resource (`resource_type` `image` or `file`), streamed with a cap of
    /// `max_bytes`; a 401 refreshes the tenant token and retries once (the app's
    /// `downloadMessageImage`/`downloadMessageFile`).
    pub async fn fetch_resource(
        &self,
        cfg: &FeishuConfigDto,
        message_id: &str,
        key: &str,
        resource_type: &str,
        max_bytes: usize,
    ) -> std::result::Result<ResourceBody, DownloadError> {
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return Err(DownloadError::NotConfigured);
        }
        let path = media::resource_path(message_id, key, resource_type).ok_or(DownloadError::InvalidReference)?;
        let base = cfg.domain.api_base_url();
        let url = format!("{base}{path}");
        let timeout = std::time::Duration::from_secs(if resource_type == "image" { 30 } else { 45 });
        let mut retried = false;
        loop {
            let token = self
                .auth
                .tenant_access_token(base, cfg.app_id.trim(), cfg.app_secret.trim())
                .await
                .map_err(|e| DownloadError::Storage(e.to_string()))?;
            let resp = self
                .http
                .get(&url)
                .bearer_auth(&token)
                .timeout(timeout)
                .send()
                .await
                .map_err(|_| DownloadError::HttpStatus(0))?;
            let status = resp.status().as_u16();
            if status == 401 && !retried {
                retried = true;
                self.auth.invalidate();
                continue;
            }
            return read_capped_resource(resp, resource_type == "image", max_bytes).await;
        }
    }

    /// Downloads a message resource (such as an inbound image attachment) as raw bytes.
    pub async fn download_message_resource(
        &self,
        cfg: &FeishuConfigDto,
        message_id: &str,
        file_key: &str,
        resource_type: &str,
    ) -> Result<Vec<u8>> {
        let base = cfg.domain.api_base_url();
        let token = self
            .auth
            .tenant_access_token(base, cfg.app_id.trim(), cfg.app_secret.trim())
            .await?;
        let url = format!(
            "{base}/open-apis/im/v1/messages/{message_id}/resources/{file_key}?type={resource_type}"
        );
        let resp = self.http.get(&url).bearer_auth(&token).send().await?;
        let status = resp.status();
        let bytes = resp.bytes().await?;
        if !status.is_success() {
            return Err(anyhow!(
                "Feishu resource download failed (http={}): {}",
                status.as_u16(),
                String::from_utf8_lossy(&bytes[..bytes.len().min(200)])
            ));
        }
        Ok(bytes.to_vec())
    }
}

/// A resource response read into memory, never past `max_bytes` (the app streamed it into its
/// file with the same checks: status, then an image's content type, then the length).
pub(crate) async fn read_capped_resource(
    mut resp: reqwest::Response,
    image: bool,
    max_bytes: usize,
) -> std::result::Result<ResourceBody, DownloadError> {
    let status = resp.status();
    if !status.is_success() {
        return Err(DownloadError::HttpStatus(status.as_u16()));
    }
    let content_type = resp
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string();
    if image && !media::normalized_content_type(&content_type).starts_with("image/") {
        return Err(DownloadError::UnexpectedContentType(content_type));
    }
    if resp.content_length().is_some_and(|len| len > max_bytes as u64) {
        return Err(DownloadError::TooLarge(max_bytes));
    }
    let mut bytes: Vec<u8> = Vec::new();
    loop {
        match resp.chunk().await {
            Ok(Some(chunk)) => {
                if bytes.len() + chunk.len() > max_bytes {
                    return Err(DownloadError::TooLarge(max_bytes));
                }
                bytes.extend_from_slice(&chunk);
            }
            Ok(None) => break,
            Err(err) => return Err(DownloadError::Storage(err.to_string())),
        }
    }
    if bytes.is_empty() {
        return Err(DownloadError::EmptyBody);
    }
    Ok(ResourceBody { content_type, bytes })
}

/// `FeishuIMClient.maxUploadImageBytes` / `maxUploadFileBytes`.
pub const MAX_UPLOAD_IMAGE_BYTES: usize = 10 * 1_048_576;
pub const MAX_UPLOAD_FILE_BYTES: usize = 30 * 1_048_576;

/// `readBoundedUploadData`: the file, refused when empty or above `max_bytes`.
pub fn read_bounded_upload(path: &std::path::Path, max_bytes: usize, kind: &str) -> Result<Vec<u8>> {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let size = std::fs::metadata(path)?.len() as usize;
    if size == 0 {
        return Err(anyhow!("Cannot upload an empty {kind}: {name}"));
    }
    if size > max_bytes {
        let mut label = kind.to_string();
        if let Some(first) = label.get_mut(0..1) {
            first.make_ascii_uppercase();
        }
        return Err(anyhow!("{label} exceeds the {} MB Feishu upload limit: {name}", (max_bytes / 1_048_576).max(1)));
    }
    Ok(std::fs::read(path)?)
}

/// `mimeType(for:)`.
pub fn upload_mime_type(file_name: &str) -> &'static str {
    let ext = file_name.rsplit_once('.').map(|(_, e)| e.to_lowercase()).unwrap_or_default();
    match ext.as_str() {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "pdf" => "application/pdf",
        "json" => "application/json",
        "txt" | "log" => "text/plain",
        "md" => "text/markdown",
        "csv" => "text/csv",
        "mp4" => "video/mp4",
        "opus" | "ogg" => "audio/ogg",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "zip" => "application/zip",
        _ => "application/octet-stream",
    }
}
