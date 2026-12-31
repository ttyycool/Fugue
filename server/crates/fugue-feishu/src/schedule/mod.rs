//! Scheduled tasks in Feishu: the server's own host of the engine (`fugue-schedules`), which posts
//! the runs' topics and alerts, the `/schedule` command and its cards.

pub mod card_text;
pub mod commands;
pub mod service;
#[cfg(test)]
mod service_tests;
