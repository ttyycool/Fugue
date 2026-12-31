//! Static discovery and supervised, versioned stdio extensions.
pub mod manifest;
mod process;
mod supervisor;
pub use supervisor::{ResidentState, ResidentSupervisor};
mod registry;

pub use manifest::{validate_plugin_id, PluginManifest};
pub use process::{RpcError, StdioJsonRpcHost};
pub use registry::PluginRegistry;

#[cfg(all(test, unix))]
mod tests;
