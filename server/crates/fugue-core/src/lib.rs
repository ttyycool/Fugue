//! Shared by the Rust server shipped with macOS and Windows, and by
//! native Rust frontends. No GUI, process management or transport runtime.
#![forbid(unsafe_code)]

pub mod address;
pub mod agents;
#[cfg(feature = "client")]
pub mod remote;
