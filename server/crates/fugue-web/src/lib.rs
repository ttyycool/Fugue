//! The Web Shell: the page of the terminals and coding agents that `fugue-server` serves to
//! browsers and phones ([`web_terminal`]), its settings ([`web_shell`]), and the tunnel to the relay
//! that publishes it outside the local network ([`relay_client`]).
//!
//! The page's Feishu items need the bot of `fugue-feishu`, which is above this crate: it hands
//! itself in as [`web_terminal::feishu::FeishuItems`].

pub mod relay_client;
pub mod web_shell;
pub mod web_terminal;
mod web_terminal_i18n;
