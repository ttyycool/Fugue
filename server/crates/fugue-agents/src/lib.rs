//! Agent activity, computed once in fugue-server for every terminal (server-state design).
//!
//! Pure logic, no tokio: [`detect`] says which agent a terminal runs, [`records`] folds its OSC
//! 7501 status records and classifies background work, [`machine`] resolves one
//! [`fugue_protocol::BlockActivity`] per block from every signal, and [`rollup`] gives a window's.
//! [`facts`] holds the types of the screen, Cursor, Claude log and app-server signals, [`screen`]
//! reads a block's screen (Claude dialogs, interstitials, approvals, Cursor's probe, …) into screen
//! facts, [`cursor`] turns Cursor's probe readings into turns, [`input`] tells what bytes typed
//! into a terminal mean (Ctrl+C, a key, or only a terminal's reply), and [`logs`] reads Claude
//! Code's log into log facts; [`todos`] folds agents' to-do lists from their logs (Claude Code,
//! Codex/TRAE rollouts, Cursor's `store.db`, Antigravity's transcripts) and tracks their progress; [`titles`] resolves the
//! title of the conversation an agent runs (`agent_title`), and [`detect::canonical_agent`] its
//! canonical id (`agent`, contract C1).

pub mod app_server;
pub mod codex_ask;
pub mod cursor;
pub mod detect;
pub mod facts;
pub mod input;
pub mod logs;
pub mod machine;
pub mod records;
pub mod rollup;
pub mod screen;
pub mod titles;
pub mod todos;

pub use detect::{detect_agent, ProcessFacts};
pub use machine::{
    ActivityCarry, ActivityMachine, Signal, Transition, PROMPT_HOLD_MS, RESTORED_DONE_MIN_WORKING_MS,
};
pub use rollup::rollup;
