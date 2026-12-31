use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FeishuDomain {
    Feishu,
    Lark,
}

impl Default for FeishuDomain {
    fn default() -> Self {
        Self::Feishu
    }
}

impl FeishuDomain {
    pub fn api_base_url(&self) -> &'static str {
        match self {
            Self::Feishu => "https://open.feishu.cn",
            Self::Lark => "https://open.larksuite.com",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeishuCollaboratorGrantDto {
    pub id: String,
    pub open_id: String,
    #[serde(default)]
    pub display_name: String,
    #[serde(default = "default_scope")]
    pub scope: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

fn default_scope() -> String {
    "all".to_string()
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeishuConfigDto {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub domain: FeishuDomain,
    #[serde(default)]
    pub app_id: String,
    #[serde(default)]
    pub app_secret: String,
    #[serde(default)]
    pub receive_id: String,
    #[serde(default = "default_receive_id_type")]
    pub receive_id_type: String,
    #[serde(default)]
    pub owner_open_id: String,
    #[serde(default = "default_true")]
    pub web_terminal_enabled: bool,
    #[serde(default)]
    pub web_terminal_port: u16,
    #[serde(default)]
    pub web_terminal_relay_enabled: bool,
    #[serde(default)]
    pub web_terminal_relay_host: String,
    #[serde(default = "default_relay_port")]
    pub web_terminal_relay_port: u16,
    #[serde(default = "default_true")]
    pub show_thinking: bool,
    #[serde(default = "default_true")]
    pub show_tools: bool,
    #[serde(default = "default_true")]
    pub notify_on_turn_complete: bool,
    #[serde(default)]
    pub collaborators: Vec<FeishuCollaboratorGrantDto>,
    /// The language the bridge writes its cards and messages in (`zh-Hans`, `en`), as the app's
    /// interface. Absent: unchanged (a new server starts in Chinese).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    /// The scheduler's settings (`fugue_feishu::schedule::types::ScheduleSettings`, the app's
    /// `schedule*` preferences). Absent in a `feishu.set_config` from an older app: the server
    /// keeps the ones it has.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schedule: Option<serde_json::Value>,
    /// The bridge preferences the server's bridge acts on (`fugue_feishu::bridge::settings::
    /// BridgeSettings`: launcher default agent, group layout, inbound control, ...). Absent in a
    /// `feishu.set_config` from an older app: the server keeps the ones it has.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bridge: Option<serde_json::Value>,
}

fn default_receive_id_type() -> String {
    "chat_id".to_string()
}

fn default_relay_port() -> u16 {
    8765
}

impl Default for FeishuConfigDto {
    fn default() -> Self {
        Self {
            enabled: false,
            domain: FeishuDomain::Feishu,
            app_id: String::new(),
            app_secret: String::new(),
            receive_id: String::new(),
            receive_id_type: default_receive_id_type(),
            owner_open_id: String::new(),
            web_terminal_enabled: true,
            web_terminal_port: 0,
            web_terminal_relay_enabled: false,
            web_terminal_relay_host: String::new(),
            web_terminal_relay_port: default_relay_port(),
            show_thinking: true,
            show_tools: true,
            notify_on_turn_complete: true,
            collaborators: Vec::new(),
            language: None,
            schedule: None,
            bridge: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeishuTopicBindingDto {
    pub binding_id: String,
    pub block_id: String,
    pub session_id: String,
    pub chat_id: String,
    pub root_message_id: String,
    pub card_message_id: Option<String>,
    pub title: String,
    pub active: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeishuStatusDto {
    pub enabled: bool,
    pub connection_state: String,
    pub bot_name: Option<String>,
    pub bot_open_id: Option<String>,
    pub web_terminal_url: Option<String>,
    pub relay_state: String,
    pub relay_tunnel_id: Option<String>,
    pub active_bindings: Vec<FeishuTopicBindingDto>,
    pub last_error: Option<String>,
    /// How many Feishu message ids the Mac app's topic routes cover (`feishu.set_topic_routes`).
    /// The app sends its routes again when this differs from what it sent (a restarted server).
    #[serde(default)]
    pub topic_route_count: usize,
    /// Whether a Mac app takes the inbound Feishu events (`feishu.subscribe_inbound`). Without
    /// one the server handles them itself, with the little it can do alone.
    #[serde(default)]
    pub app_inbound_connected: bool,
    /// Inbound events the app took, since the server started.
    #[serde(default)]
    pub inbound_forwarded: u64,
    /// Inbound events the server handled itself (no app, an app that did not answer, or the
    /// server's own topics and cards), since it started.
    #[serde(default)]
    pub inbound_server_handled: u64,
    /// Moves whenever the scheduled tasks or their runs change (`feishu_schedules.v1`): the app
    /// fetches `feishu.schedule.state` again.
    #[serde(default)]
    pub schedule_revision: u64,
    /// Terminals the server streams to Feishu itself (its own topics and the runs it scheduled,
    /// silent ones included): the app never opens a topic of its own for them.
    #[serde(default)]
    pub server_owned_blocks: Vec<String>,
    /// Bumped when the collaborator grants the server keeps change (`feishu_grants.v1`): the app
    /// reads them again. 0 from older servers.
    #[serde(default)]
    pub grants_revision: u64,
    /// The flat groups bound to one terminal each (`feishu_groups.v1`): the Terminal app's tab
    /// menu shows them. Empty from older servers.
    #[serde(default)]
    pub group_bindings: Vec<FeishuGroupBindingDto>,
    /// The owner and target as the server has them: it records the owner (and pairs an
    /// unpaired bot) itself, and the Terminal app adopts them when `pairing_revision` moves.
    /// Absent / 0 from older servers.
    #[serde(default)]
    pub owner_open_id: Option<String>,
    #[serde(default)]
    pub receive_id: Option<String>,
    #[serde(default)]
    pub receive_id_type: Option<String>,
    #[serde(default)]
    pub pairing_revision: u64,
    /// Moves when the hosted user OAuth tokens change (`feishu_oauth.v1`).
    #[serde(default)]
    pub user_oauth_revision: u64,
    #[serde(default)]
    pub personal_trigger_revision: u64,
}

/// A flat group bound to one terminal (`feishu.groups.*`, `feishu.status`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeishuGroupBindingDto {
    pub chat_id: String,
    #[serde(default)]
    pub chat_name: String,
    pub block_id: String,
    /// Unix timestamp (ms) when this binding was created. Optional for compatibility with older servers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bound_at_ms: Option<i64>,
}

/// One terminal the Mac app streams into a Feishu topic: every message id of that topic (its
/// root, its cards) that a reply may point at. Replies in the topic are typed into `block_id`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeishuTopicRouteDto {
    pub block_id: String,
    #[serde(default)]
    pub message_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeishuWebTerminalLinkDto {
    pub url: String,
    pub block_id: String,
    pub writable: bool,
    pub expires_at_unix: i64,
}
