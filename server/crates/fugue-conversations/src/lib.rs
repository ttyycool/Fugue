//! Coding agents' conversations in Fugue's terminals: what was said, read from each agent's own log
//! or its screen, and what is typed back. Shared by everything that shows a conversation: the
//! server's own requests, the Web Shell pages (`fugue-web`), the Feishu bot (`fugue-feishu`), the
//! schedules (`fugue-schedules`) and the Windows client. Nothing here knows a page, a card or a chat.
//!
//! - Reading: [`dual_track`] (the conversation of a terminal), [`deck_log`] (Fugue Agents' fuller
//!   view of it), [`deck_changes`] (that view sent by what changed), [`track_a`], [`codex_lookup`], [`turn_images`], [`named_images`], [`usage`],
//!   [`statusline`], [`agent_status`], [`codex_speed`], and [`agent_screen`] (the input box and the
//!   dialogs on the screen).
//! - Writing: [`agent_input`] (a prompt typed and submitted), [`agent_queue`], [`typed_queue`],
//!   [`interrupt`], [`queue_after_interrupt`], the side questions ([`side_question`],
//!   [`side_chats`], [`claude_side_chat`]), [`attachments`] (files given to an agent on this
//!   machine), and [`agent_relay`] (a handoff to another agent).
//! - What the crates above need too: [`ServerBridge`], the texts in the user's language ([`i18n`]),
//!   files only the user may read ([`private_file`]) and folders that may not answer
//!   ([`folder_wait`]).

pub mod agent_command;
pub mod agent_input;
pub mod agent_queue;
pub mod agent_relay;
pub mod agent_screen;
pub mod agent_status;
pub mod attachments;
pub mod claude_side_chat;
#[cfg(any(test, feature = "test-support"))]
pub mod claude_terminal_stand_in;
pub mod codex_lookup;
pub mod codex_speed;
pub mod deck_changes;
pub mod deck_log;
pub mod dual_track;
pub mod folder_wait;
pub mod i18n;
pub mod interrupt;
pub mod named_images;
pub mod own_command;
pub mod private_file;
pub mod queue_after_interrupt;
#[cfg(test)]
mod queue_terminal_stand_in;
mod server_bridge;
pub mod side_chats;
pub mod side_question;
pub mod statusline;
pub mod text;
pub mod track_a;
pub mod turn_images;
pub mod typed_queue;
pub mod usage;

pub use server_bridge::ServerBridge;
