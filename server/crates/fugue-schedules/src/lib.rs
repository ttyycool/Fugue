//! Fugue's scheduled tasks, run by the server so they fire with the Terminal app closed and on
//! Linux and Windows servers. Ported from the Mac app's own scheduler, which is gone: the comments
//! here name the Swift types and tests (`FeishuScheduleEngine`, `FeishuScheduleLifecycleTests`, …)
//! as its git history has them.
//!
//! `engine` decides what is due and follows the runs; what it needs of the world (starting an
//! agent, looking at its terminal, sending an alert) is the trait `host::ScheduleHost`, which
//! `fugue-feishu` implements (`schedule::service`) with the `/schedule` command and its cards.
//! The Windows client's settings use `cron`, `calendar`, `title` and `types` as they are.

pub mod types;
pub mod timezone;
pub mod cron;
pub mod calendar;
pub mod calendar_update;
pub mod title;
pub mod model;
pub mod routing;
pub mod tab_cleanup;
pub mod precondition;
pub mod store;
pub mod host;
pub mod engine;
pub mod control;
#[cfg(test)]
mod engine_tests;
#[cfg(any(test, feature = "test-support"))]
pub mod fake_host;
