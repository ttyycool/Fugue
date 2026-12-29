//! Scheduled tasks (`/schedule`, Settings > Scheduled Tasks), run by fugue-server so they fire
//! with the Terminal app closed and on Linux and Windows servers. A port of the Mac app's
//! `FeishuSchedule*`, `FeishuCronSchedule`, `FeishuWorkCalendar*` and `ScheduleKeepAlive`.

pub mod types;
pub mod timezone;
pub mod cron;
pub mod agent_command;
pub mod calendar;
pub mod calendar_update;
pub mod title;
pub mod model;
pub mod routing;
pub mod tab_cleanup;
pub mod precondition;
pub mod store;
pub mod card_text;
pub mod host;
pub mod engine;
pub mod control;
#[cfg(test)]
mod engine_tests;
pub mod commands;
pub mod service;
#[cfg(test)]
mod service_tests;
