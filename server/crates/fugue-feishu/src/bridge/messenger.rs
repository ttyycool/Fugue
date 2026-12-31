//! How the bridge talks to Feishu: the bot's IM client in the server, a recording fake in tests
//! (also used by fugue-server's integration tests, so it is public).

use anyhow::Result;
use fugue_protocol::FeishuConfigDto;
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::Value;
use std::sync::Arc;

use super::card_images::send_with_sendable_images;
use super::card_tables::send_with_table_limit;
use super::group_mentions::FeishuChatBot;
use super::media::{DownloadError, ResourceBody};
use crate::im::{FeishuChatInfo, FeishuDiscoveredChat, FeishuIMClient};
use std::collections::HashMap;

pub trait FeishuMessenger: Send + Sync + 'static {
    /// A new card message to `receive_id` (`receive_id_type`: `open_id`, `chat_id`); its id.
    fn post_card<'a>(&'a self, cfg: &'a FeishuConfigDto, receive_id: &'a str, receive_id_type: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>>;
    /// A card replying to `message_id`: inside its topic when `in_thread`, else quoting it in
    /// the chat; its id.
    fn reply_card<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, card: &'a Value, in_thread: bool)
        -> BoxFuture<'a, Result<String>>;
    /// A card replied inside the topic of `root_message_id`; its id.
    fn reply_card_in_thread<'a>(&'a self, cfg: &'a FeishuConfigDto, root_message_id: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        self.reply_card(cfg, root_message_id, card, true)
    }
    /// Replaces the card of `message_id`.
    fn patch_card<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<()>>;
    /// A text reply to `message_id` (inside its topic when `in_thread`); its id.
    fn reply_text<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, text: &'a str, in_thread: bool)
        -> BoxFuture<'a, Result<String>>;
    /// An emoji reaction (`Typing`, ...) on `message_id`.
    fn add_reaction<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, emoji: &'a str)
        -> BoxFuture<'a, Result<()>>;
    /// Recalls the bot's message `message_id` (a finished turn's card sent again).
    fn delete_message<'a>(&'a self, _cfg: &'a FeishuConfigDto, _message_id: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(anyhow::anyhow!("recalling messages is not supported")) })
    }

    // Chats and messages (groups, topic sharing, quoted messages; `crate::im_groups`).

    /// This bot's name and open id (`GET /bot/v3/info`).
    fn fetch_bot_identity<'a>(&'a self, _cfg: &'a FeishuConfigDto) -> BoxFuture<'a, Result<crate::im::FeishuBotIdentity>> {
        Box::pin(async { Err(anyhow::anyhow!("fetching bot identity is not supported")) })
    }
    /// The group chats the bot is in (`listChats`).
    fn list_chats<'a>(&'a self, _cfg: &'a FeishuConfigDto, _limit: usize) -> BoxFuture<'a, Result<Vec<FeishuDiscoveredChat>>> {
        Box::pin(async { Err(anyhow::anyhow!("listing chats is not supported")) })
    }
    /// A new private group named `name` with the owner in it (`createGroupChat`).
    fn create_group_chat<'a>(&'a self, _cfg: &'a FeishuConfigDto, _name: &'a str, _owner_open_id: &'a str)
        -> BoxFuture<'a, Result<FeishuDiscoveredChat>> {
        Box::pin(async { Err(anyhow::anyhow!("creating groups is not supported")) })
    }
    /// The group's bots (`listChatBots`).
    fn list_chat_bots<'a>(&'a self, _cfg: &'a FeishuConfigDto, _chat_id: &'a str) -> BoxFuture<'a, Result<Vec<FeishuChatBot>>> {
        Box::pin(async { Err(anyhow::anyhow!("listing a group's bots is not supported")) })
    }
    /// The group's name as Feishu has it now (`fetchChatName`).
    fn fetch_chat_name<'a>(&'a self, _cfg: &'a FeishuConfigDto, _chat_id: &'a str) -> BoxFuture<'a, Result<String>> {
        Box::pin(async { Err(anyhow::anyhow!("reading a group is not supported")) })
    }
    /// The chat's name and mode (`fetchChatInfo`); fails when the chat does not exist or the bot
    /// is not in it. A messenger that only knows names reports no mode.
    fn fetch_chat_info<'a>(&'a self, cfg: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Result<FeishuChatInfo>> {
        Box::pin(async move {
            let name = self.fetch_chat_name(cfg, chat_id).await?;
            Ok(FeishuChatInfo { chat_id: chat_id.to_string(), name, chat_mode: None, external: None, user_count: None })
        })
    }
    /// Renames the group (`updateChatName`).
    fn update_chat_name<'a>(&'a self, _cfg: &'a FeishuConfigDto, _chat_id: &'a str, _name: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(anyhow::anyhow!("renaming a group is not supported")) })
    }
    /// The items of a message (a forward's children follow it); `raw_card_content` asks for
    /// cards with their full elements.
    fn fetch_message_items<'a>(&'a self, _cfg: &'a FeishuConfigDto, _message_id: &'a str, _raw_card_content: bool)
        -> BoxFuture<'a, Result<Vec<Value>>> {
        Box::pin(async { Err(anyhow::anyhow!("reading messages is not supported")) })
    }
    /// Whether the app may read every group message; `None` when the probe says nothing.
    fn probe_group_all_message_scope<'a>(&'a self, _cfg: &'a FeishuConfigDto, _chat_id: &'a str) -> BoxFuture<'a, Option<bool>> {
        Box::pin(async { None })
    }

    // Media (`bridge::media`).

    /// A message's resource (`resource_type` `image` or `file`), at most `max_bytes`; an image
    /// that is not `image/*` is refused.
    fn fetch_resource<'a>(
        &'a self,
        _cfg: &'a FeishuConfigDto,
        _message_id: &'a str,
        _key: &'a str,
        _resource_type: &'a str,
        _max_bytes: usize,
    ) -> BoxFuture<'a, std::result::Result<ResourceBody, DownloadError>> {
        Box::pin(async { Err(DownloadError::Unsupported) })
    }

    fn contact_name<'a>(&'a self, _cfg: &'a FeishuConfigDto, _id: &'a str) -> BoxFuture<'a, Option<String>> {
        Box::pin(async { None })
    }

    /// Personal delivery only. Never fall back to the bot or record the bearer credential.
    fn post_as_user<'a>(&'a self, _cfg: &'a FeishuConfigDto, _token: &'a str, _path: &'a str, _body: Value)
        -> BoxFuture<'a, Result<(u16, Value)>> {
        Box::pin(async { Err(anyhow::anyhow!("Personal delivery unavailable")) })
    }

    // Proactive send (`bridge::proactive`, `fugue feishu send`).

    /// A message of `msg_type` (`text`, `image`, `file`) with `content` to `receive_id`, or
    /// replying to `reply_to` (inside its topic when `in_thread`); its id.
    fn send_message<'a>(
        &'a self,
        _cfg: &'a FeishuConfigDto,
        _target: &'a MessageTarget,
        _msg_type: &'a str,
        _content: &'a Value,
    ) -> BoxFuture<'a, Result<String>> {
        Box::pin(async { Err(anyhow::anyhow!("sending messages is not supported")) })
    }
    /// Uploads a local image (`image`) or file (`file`): its key.
    fn upload<'a>(&'a self, _cfg: &'a FeishuConfigDto, _kind: &'a str, _path: &'a std::path::Path) -> BoxFuture<'a, Result<String>> {
        Box::pin(async { Err(anyhow::anyhow!("uploads are not supported")) })
    }
    /// Uploads an image already read, named `name`: its key.
    fn upload_image<'a>(&'a self, _cfg: &'a FeishuConfigDto, _name: &'a str, _data: Vec<u8>) -> BoxFuture<'a, Result<String>> {
        Box::pin(async { Err(anyhow::anyhow!("uploads are not supported")) })
    }
}

/// Where a proactive message goes (`TargetResolution.DeliveryMode`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MessageTarget {
    TopLevel { receive_id: String, receive_id_type: String },
    Reply { message_id: String, in_thread: bool },
}

/// Sends `card` as Feishu takes it: its images that are not Feishu's own as text
/// (`card_images`), its tables within the limit (`card_tables`).
async fn send_card<T, F, Fut>(card: &Value, send: F) -> Result<T>
where
    F: Fn(Value) -> Fut,
    Fut: std::future::Future<Output = Result<T>>,
{
    let send = &send;
    send_with_sendable_images(card, |card| async move { send_with_table_limit(&card, send).await }).await
}

/// The bot's IM client. Cards go out as Feishu takes them (`send_card`).
pub struct ImMessenger(pub Arc<FeishuIMClient>);

impl FeishuMessenger for ImMessenger {
    fn contact_name<'a>(&'a self, cfg: &'a FeishuConfigDto, id: &'a str) -> BoxFuture<'a, Option<String>> {
        Box::pin(async move {
            let path = format!("/open-apis/contact/v3/users/{id}?user_id_type=open_id");
            let answer = self.0.authed_request(cfg, reqwest::Method::GET, &path, None).await.ok()?;
            answer.pointer("/data/user/name")?.as_str().map(str::trim).filter(|n| !n.is_empty()).map(String::from)
        })
    }
    fn post_as_user<'a>(&'a self, cfg: &'a FeishuConfigDto, token: &'a str, path: &'a str, body: Value)
        -> BoxFuture<'a, Result<(u16, Value)>> {
        Box::pin(self.0.post_as_user(cfg, token, path, body))
    }

    fn post_card<'a>(&'a self, cfg: &'a FeishuConfigDto, receive_id: &'a str, receive_id_type: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(send_card(card, move |card| async move {
            self.0.post_card(cfg, &card, Some(receive_id), Some(receive_id_type)).await
        }))
    }
    fn reply_card<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, card: &'a Value, in_thread: bool)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(send_card(card, move |card| async move { self.0.reply_card(cfg, message_id, &card, in_thread).await }))
    }
    fn patch_card<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<()>> {
        Box::pin(send_card(card, move |card| async move { self.0.patch_card(cfg, message_id, &card).await }))
    }
    fn reply_text<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, text: &'a str, in_thread: bool)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(self.0.reply_text(cfg, message_id, text, in_thread))
    }
    fn add_reaction<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, emoji: &'a str)
        -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { self.0.add_reaction(cfg, message_id, emoji).await.map(|_| ()) })
    }
    fn delete_message<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(self.0.delete_message(cfg, message_id))
    }
    fn fetch_bot_identity<'a>(&'a self, cfg: &'a FeishuConfigDto) -> BoxFuture<'a, Result<crate::im::FeishuBotIdentity>> {
        Box::pin(self.0.fetch_bot_identity(cfg))
    }
    fn list_chats<'a>(&'a self, cfg: &'a FeishuConfigDto, limit: usize) -> BoxFuture<'a, Result<Vec<FeishuDiscoveredChat>>> {
        Box::pin(self.0.list_chats(cfg, limit))
    }
    fn create_group_chat<'a>(&'a self, cfg: &'a FeishuConfigDto, name: &'a str, owner_open_id: &'a str)
        -> BoxFuture<'a, Result<FeishuDiscoveredChat>> {
        Box::pin(self.0.create_group_chat(cfg, name, owner_open_id))
    }
    fn list_chat_bots<'a>(&'a self, cfg: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Result<Vec<FeishuChatBot>>> {
        Box::pin(self.0.list_chat_bots(cfg, chat_id))
    }
    fn fetch_chat_name<'a>(&'a self, cfg: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Result<String>> {
        Box::pin(self.0.fetch_chat_name(cfg, chat_id))
    }
    fn fetch_chat_info<'a>(&'a self, cfg: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Result<FeishuChatInfo>> {
        Box::pin(self.0.fetch_chat_info(cfg, chat_id))
    }
    fn update_chat_name<'a>(&'a self, cfg: &'a FeishuConfigDto, chat_id: &'a str, name: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(self.0.update_chat_name(cfg, chat_id, name))
    }
    fn fetch_message_items<'a>(&'a self, cfg: &'a FeishuConfigDto, message_id: &'a str, raw_card_content: bool)
        -> BoxFuture<'a, Result<Vec<Value>>> {
        Box::pin(self.0.fetch_message_items(cfg, message_id, raw_card_content))
    }
    fn probe_group_all_message_scope<'a>(&'a self, cfg: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Option<bool>> {
        Box::pin(self.0.probe_group_all_message_scope(cfg, chat_id))
    }
    fn fetch_resource<'a>(
        &'a self,
        cfg: &'a FeishuConfigDto,
        message_id: &'a str,
        key: &'a str,
        resource_type: &'a str,
        max_bytes: usize,
    ) -> BoxFuture<'a, std::result::Result<ResourceBody, DownloadError>> {
        Box::pin(self.0.fetch_resource(cfg, message_id, key, resource_type, max_bytes))
    }
    fn send_message<'a>(
        &'a self,
        cfg: &'a FeishuConfigDto,
        target: &'a MessageTarget,
        msg_type: &'a str,
        content: &'a Value,
    ) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            match target {
                MessageTarget::TopLevel { receive_id, receive_id_type } => {
                    self.0.post_message(cfg, receive_id, receive_id_type, msg_type, content).await
                }
                MessageTarget::Reply { message_id, in_thread } => {
                    self.0.reply_message(cfg, message_id, msg_type, content, *in_thread).await
                }
            }
        })
    }
    fn upload<'a>(&'a self, cfg: &'a FeishuConfigDto, kind: &'a str, path: &'a std::path::Path) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            if kind == "image" {
                self.0.upload_image(cfg, path).await
            } else {
                self.0.upload_file(cfg, path, None).await
            }
        })
    }
    fn upload_image<'a>(&'a self, cfg: &'a FeishuConfigDto, name: &'a str, data: Vec<u8>) -> BoxFuture<'a, Result<String>> {
        Box::pin(self.0.upload_image_data(cfg, name, data))
    }
}

/// One message the recording messenger was asked to send.
#[derive(Debug, Clone, PartialEq)]
pub enum Sent {
    Post { receive_id: String, receive_id_type: String, card: Value, id: String },
    Reply { root: String, card: Value, id: String, in_thread: bool },
    Patch { message_id: String, card: Value },
    Text { message_id: String, text: String, in_thread: bool },
    Reaction { message_id: String, emoji: String },
    Delete { message_id: String },
    /// A group created (`create_group_chat`), with the id it got.
    CreateChat { name: String, owner_open_id: String, chat_id: String },
    /// A group renamed (`update_chat_name`).
    RenameChat { chat_id: String, name: String },
    /// A message `fugue feishu send` sent (`text`, `image`, `file`, or `interactive` for a card
    /// it posted through `send_message`).
    Message { target: MessageTarget, msg_type: String, content: Value, id: String },
    /// A local file uploaded (`image` or `file`), answered with the key `<kind>_fake_<n>`.
    Upload { kind: String, path: String, key: String },
}

/// What the recording messenger answers for chat and message lookups (tests set it up).
#[derive(Default)]
pub struct RecordedChats {
    /// `fetch_bot_identity`; missing fails the lookup (e.g. simulating network outage at boot).
    pub bot_identity: Option<crate::im::FeishuBotIdentity>,
    /// Number of `fetch_bot_identity` calls made (for single-flight / backoff tests).
    pub bot_identity_calls: usize,
    /// Optional delay before `fetch_bot_identity` responds (for single-flight concurrency tests).
    pub bot_identity_delay: Option<std::time::Duration>,
    /// `list_chats`.
    pub chats: Vec<FeishuDiscoveredChat>,
    /// `list_chat_bots` by chat id; a chat missing here fails the lookup.
    pub bots: HashMap<String, Vec<FeishuChatBot>>,
    /// `fetch_chat_name` by chat id (a rename updates it); missing: the lookup fails.
    pub names: HashMap<String, String>,
    /// `chat_mode` by chat id for `fetch_chat_info`; a chat without one reports none.
    pub modes: HashMap<String, String>,
    pub external: HashMap<String, bool>,
    pub user_count: HashMap<String, u64>,
    /// `fetch_message_items` by message id; missing: the lookup fails.
    pub messages: HashMap<String, Vec<Value>>,
    /// `probe_group_all_message_scope`.
    pub group_scope: Option<bool>,
    /// When set, `update_chat_name` fails with this error text.
    pub rename_error: Option<String>,
    /// When set, `create_group_chat` fails with this error text.
    pub create_error: Option<String>,
    /// When set, `list_chats` fails with this error text.
    pub list_error: Option<String>,
}

/// Records what it is asked to send and answers with made-up message ids (`om_fake_<n>`).
#[derive(Default)]
pub struct RecordingMessenger {
    sent: Mutex<Vec<Sent>>,
    pub personal_posts: Mutex<Vec<(String, Value)>>,
    pub personal_reply: Mutex<Option<(u16, Value)>>,
    #[cfg(test)]
    pub personal_reply_gate: Mutex<Option<Arc<tokio::sync::Notify>>>,
    /// The chats, bots and messages the lookups answer with.
    pub chats: Mutex<RecordedChats>,
    /// Resources it serves (`message_id/key` -> body or failure) and the ones asked for.
    resources: Mutex<HashMap<String, std::result::Result<ResourceBody, DownloadError>>>,
    fetched_resources: Mutex<Vec<String>>,
    /// Sends fail from this many successful sends on (None: never).
    fail_sends_after: Mutex<Option<usize>>,
}

impl RecordingMessenger {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }
    pub fn sent(&self) -> Vec<Sent> {
        self.sent.lock().clone()
    }
    pub fn clear(&self) {
        self.sent.lock().clear();
    }
    /// Whether the next post, reply or message must fail (`fail_sends_after`).
    fn send_fails(&self) -> bool {
        let sent = self.sent.lock().iter().filter(|s| matches!(s, Sent::Message { .. } | Sent::Post { .. } | Sent::Reply { .. })).count();
        self.fail_sends_after.lock().is_some_and(|n| sent >= n)
    }
    fn record(&self, make: impl FnOnce(String) -> Sent) -> String {
        let mut sent = self.sent.lock();
        let id = format!("om_fake_{}", sent.len() + 1);
        sent.push(make(id.clone()));
        id
    }
    /// Serves `body` (or the failure) for the resource `key` of `message_id`.
    pub fn set_resource(&self, message_id: &str, key: &str, body: std::result::Result<ResourceBody, DownloadError>) {
        self.resources.lock().insert(format!("{message_id}/{key}"), body);
    }
    /// The resources asked for, as `message_id/key`.
    pub fn fetched_resources(&self) -> Vec<String> {
        self.fetched_resources.lock().clone()
    }
    /// Serves `items` for the message `message_id` (`RecordedChats::messages`).
    pub fn set_message_items(&self, message_id: &str, items: Vec<Value>) {
        self.chats.lock().messages.insert(message_id.to_string(), items);
    }
    /// What `list_chats` answers (`None`: it fails).
    pub fn set_chats(&self, chats: Option<Vec<FeishuDiscoveredChat>>) {
        let mut recorded = self.chats.lock();
        recorded.list_error = chats.is_none().then(|| "listing chats failed".to_string());
        recorded.chats = chats.unwrap_or_default();
    }
    /// Makes posts, card replies and `send_message` fail once `n` of them were sent.
    pub fn fail_sends_after(&self, n: Option<usize>) {
        *self.fail_sends_after.lock() = n;
    }
    /// The text replies, in order.
    pub fn texts(&self) -> Vec<String> {
        self.sent()
            .into_iter()
            .filter_map(|s| match s {
                Sent::Text { text, .. } => Some(text),
                _ => None,
            })
            .collect()
    }
}

impl FeishuMessenger for RecordingMessenger {
    fn upload_image<'a>(&'a self, _: &'a FeishuConfigDto, _: &'a str, data: Vec<u8>) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            anyhow::ensure!(data.starts_with(b"\x89PNG\r\n\x1a\n"), "expected PNG");
            Ok("img_sample".into())
        })
    }
    fn post_as_user<'a>(&'a self, _: &'a FeishuConfigDto, token: &'a str, path: &'a str, body: Value)
        -> BoxFuture<'a, Result<(u16, Value)>> {
        assert!(!token.is_empty());
        self.personal_posts.lock().push((path.into(), body));
        let reply = self.personal_reply.lock().clone().unwrap_or_else(||
            (200, serde_json::json!({"code":0,"data":{"message_id":"om_personal"}})));
        #[cfg(test)]
        let gate = self.personal_reply_gate.lock().take();
        Box::pin(async move {
            #[cfg(test)]
            if let Some(gate) = gate { gate.notified().await; }
            Ok(reply)
        })
    }

    fn post_card<'a>(&'a self, _: &'a FeishuConfigDto, receive_id: &'a str, receive_id_type: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        if self.send_fails() {
            return Box::pin(async { Err(anyhow::anyhow!("Feishu API error (http=400, code=230001): fake failure")) });
        }
        let id = self.record(|id| Sent::Post {
            receive_id: receive_id.into(),
            receive_id_type: receive_id_type.into(),
            card: card.clone(),
            id,
        });
        Box::pin(async move { Ok(id) })
    }
    fn reply_card<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, card: &'a Value, in_thread: bool)
        -> BoxFuture<'a, Result<String>> {
        if self.send_fails() {
            return Box::pin(async { Err(anyhow::anyhow!("Feishu API error (http=400, code=230001): fake failure")) });
        }
        let id = self.record(|id| Sent::Reply { root: message_id.into(), card: card.clone(), id, in_thread });
        Box::pin(async move { Ok(id) })
    }
    fn patch_card<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<()>> {
        self.record(|_| Sent::Patch { message_id: message_id.into(), card: card.clone() });
        Box::pin(async move { Ok(()) })
    }
    fn reply_text<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, text: &'a str, in_thread: bool)
        -> BoxFuture<'a, Result<String>> {
        let id = self.record(|_| Sent::Text { message_id: message_id.into(), text: text.into(), in_thread });
        Box::pin(async move { Ok(id) })
    }
    fn add_reaction<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, emoji: &'a str)
        -> BoxFuture<'a, Result<()>> {
        self.record(|_| Sent::Reaction { message_id: message_id.into(), emoji: emoji.into() });
        Box::pin(async move { Ok(()) })
    }
    fn delete_message<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str) -> BoxFuture<'a, Result<()>> {
        self.record(|_| Sent::Delete { message_id: message_id.into() });
        Box::pin(async move { Ok(()) })
    }
    fn list_chats<'a>(&'a self, _: &'a FeishuConfigDto, limit: usize) -> BoxFuture<'a, Result<Vec<FeishuDiscoveredChat>>> {
        let recorded = self.chats.lock();
        let result = match &recorded.list_error {
            Some(err) => Err(anyhow::anyhow!(err.clone())),
            None => Ok(recorded.chats.iter().take(limit).cloned().collect::<Vec<FeishuDiscoveredChat>>()),
        };
        Box::pin(async move { result })
    }
    fn create_group_chat<'a>(&'a self, _: &'a FeishuConfigDto, name: &'a str, owner_open_id: &'a str)
        -> BoxFuture<'a, Result<FeishuDiscoveredChat>> {
        let failure = self.chats.lock().create_error.clone();
        let result = match failure {
            Some(err) => Err(anyhow::anyhow!(err)),
            None => {
                let chat_id = format!("oc_fake_{}", self.sent.lock().len() + 1);
                self.record(|_| Sent::CreateChat { name: name.into(), owner_open_id: owner_open_id.into(), chat_id: chat_id.clone() });
                let chat = FeishuDiscoveredChat { chat_id: chat_id.clone(), name: name.into(), chat_mode: "group".into() };
                let mut chats = self.chats.lock();
                chats.chats.insert(0, chat.clone());
                chats.names.insert(chat_id, name.into());
                Ok(chat)
            }
        };
        Box::pin(async move { result })
    }
    fn list_chat_bots<'a>(&'a self, _: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Result<Vec<FeishuChatBot>>> {
        let bots = self.chats.lock().bots.get(chat_id).cloned();
        Box::pin(async move { bots.ok_or_else(|| anyhow::anyhow!("no bots recorded for the chat")) })
    }
    fn fetch_chat_name<'a>(&'a self, _: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Result<String>> {
        let name = self.chats.lock().names.get(chat_id).cloned();
        Box::pin(async move { name.ok_or_else(|| anyhow::anyhow!("no name recorded for the chat")) })
    }
    fn fetch_chat_info<'a>(&'a self, _: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Result<FeishuChatInfo>> {
        let recorded = self.chats.lock();
        let info = recorded.names.get(chat_id).map(|name| FeishuChatInfo {
            chat_id: chat_id.to_string(),
            name: name.clone(),
            chat_mode: recorded.modes.get(chat_id).cloned(),
            external: recorded.external.get(chat_id).copied(),
            user_count: recorded.user_count.get(chat_id).copied(),
        });
        Box::pin(async move { info.ok_or_else(|| anyhow::anyhow!("no name recorded for the chat")) })
    }
    fn update_chat_name<'a>(&'a self, _: &'a FeishuConfigDto, chat_id: &'a str, name: &'a str) -> BoxFuture<'a, Result<()>> {
        let failure = self.chats.lock().rename_error.clone();
        let result = match failure {
            Some(err) => Err(anyhow::anyhow!(err)),
            None => {
                self.record(|_| Sent::RenameChat { chat_id: chat_id.into(), name: name.into() });
                self.chats.lock().names.insert(chat_id.into(), name.into());
                Ok(())
            }
        };
        Box::pin(async move { result })
    }
    fn fetch_message_items<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, _raw_card_content: bool)
        -> BoxFuture<'a, Result<Vec<Value>>> {
        let items = self.chats.lock().messages.get(message_id).cloned();
        Box::pin(async move { items.ok_or_else(|| anyhow::anyhow!("no message recorded")) })
    }
    fn probe_group_all_message_scope<'a>(&'a self, _: &'a FeishuConfigDto, _chat_id: &'a str) -> BoxFuture<'a, Option<bool>> {
        let scope = self.chats.lock().group_scope;
        Box::pin(async move { scope })
    }
    fn fetch_bot_identity<'a>(&'a self, _: &'a FeishuConfigDto) -> BoxFuture<'a, Result<crate::im::FeishuBotIdentity>> {
        let (identity, delay) = {
            let mut chats = self.chats.lock();
            chats.bot_identity_calls += 1;
            (chats.bot_identity.clone(), chats.bot_identity_delay)
        };
        Box::pin(async move {
            if let Some(d) = delay {
                tokio::time::sleep(d).await;
            }
            identity.ok_or_else(|| anyhow::anyhow!("no bot identity recorded"))
        })
    }
    fn fetch_resource<'a>(
        &'a self,
        _: &'a FeishuConfigDto,
        message_id: &'a str,
        key: &'a str,
        resource_type: &'a str,
        max_bytes: usize,
    ) -> BoxFuture<'a, std::result::Result<ResourceBody, DownloadError>> {
        let id = format!("{message_id}/{key}");
        self.fetched_resources.lock().push(id.clone());
        let served = self.resources.lock().get(&id).cloned().unwrap_or(Err(DownloadError::HttpStatus(404)));
        let checked = served.and_then(|body| {
            if body.bytes.len() > max_bytes {
                return Err(DownloadError::TooLarge(max_bytes));
            }
            if resource_type == "image" && !super::media::normalized_content_type(&body.content_type).starts_with("image/") {
                return Err(DownloadError::UnexpectedContentType(body.content_type));
            }
            Ok(body)
        });
        Box::pin(async move { checked })
    }
    fn send_message<'a>(
        &'a self,
        _: &'a FeishuConfigDto,
        target: &'a MessageTarget,
        msg_type: &'a str,
        content: &'a Value,
    ) -> BoxFuture<'a, Result<String>> {
        if self.send_fails() {
            return Box::pin(async { Err(anyhow::anyhow!("Feishu API error (http=400, code=230001): fake failure")) });
        }
        let id = self.record(|id| Sent::Message { target: target.clone(), msg_type: msg_type.into(), content: content.clone(), id });
        Box::pin(async move { Ok(id) })
    }
    fn upload<'a>(&'a self, _: &'a FeishuConfigDto, kind: &'a str, path: &'a std::path::Path) -> BoxFuture<'a, Result<String>> {
        let mut key = String::new();
        self.record(|id| {
            key = format!("{kind}_fake_{}", id.trim_start_matches("om_fake_"));
            Sent::Upload { kind: kind.into(), path: path.to_string_lossy().into_owned(), key: key.clone() }
        });
        Box::pin(async move { Ok(key) })
    }
}
