//! The Feishu bridge as the Mac app ran it, moved into fugue-server: authorization and
//! collaborators, slash commands, the session launcher, the topic store, groups and mentions,
//! topic sharing, and the streaming sync. Each module is a port of the app's Swift
//! (`Sources/Fugue/Feishu*.swift`) and keeps its JSON and texts.

pub mod app_server_reply;
pub mod ask;
pub mod auth;
pub mod card_footer;
pub mod card_images;
pub mod card_tables;
pub mod cards;
pub mod classifier;
pub mod config_patch;
pub mod exit_cache;
pub mod grant_commands;
pub mod grants;
pub mod group_mentions;
pub mod group_rename;
pub mod groups;
pub mod launcher;
pub mod launcher_card;
pub mod local_images;
pub mod media;
pub mod prewarm;
pub mod proactive;
pub mod registration;
pub mod user_oauth;
pub mod relay;
pub mod routing;
pub mod messenger;
pub mod pairing;
pub mod permissions;
pub mod quoted;
pub mod screen_chrome;
pub mod segment_card;
pub mod segmenter;
pub mod send_as_user;
pub(crate) mod personal_trigger;
pub mod settings;
pub mod settings_rpc;
pub mod share;
pub mod slash;
pub mod sync;
pub mod top_level;
pub mod topic_inbound;
pub mod topics;

#[cfg(test)]
mod groups_tests;

#[cfg(test)]
mod launcher_flow_tests;

#[cfg(test)]
mod topic_inbound_tests;
