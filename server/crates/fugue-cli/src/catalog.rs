//! The methods `fugue api list|describe` and `block types` show. The Mac app describes the same ones
//! (`LocalControlAPICatalog`).

use serde_json::{json, Value};

pub struct Method {
    pub name: &'static str,
    pub summary: &'static str,
    pub args: &'static [(&'static str, &'static str)],
}

pub const BLOCK_METHODS: &[Method] = &[
    Method { name: "format", summary: "Return the screen and scrollback as text.", args: &[("format", "text (vt and html are not available in Fugue)"), ("trim", "Remove trailing blank lines"), ("unwrap", "Accepted; Fugue's text is already unwrapped per row")] },
    Method { name: "process", summary: "Describe the terminal's child and foreground process.", args: &[] },
    Method { name: "pwd", summary: "Return the working directory the terminal last reported.", args: &[] },
    Method { name: "title", summary: "Return the terminal's title and label.", args: &[] },
    Method { name: "size", summary: "Return the terminal's size in cells and pixels.", args: &[] },
    Method { name: "write", summary: "Write bytes to the terminal as if they were typed.", args: &[("data", "Required. The text to write")] },
    Method { name: "reset", summary: "Reset the terminal.", args: &[] },
    Method { name: "resize", summary: "Not available: a Fugue pane's size follows its window.", args: &[("columns", ""), ("rows", "")] },
    Method { name: "program_status", summary: "Return the status records programs have reported.", args: &[] },
    Method { name: "transcript", summary: "Return the agent's conversation, read by the fugue-server that runs the terminal (a remote host's).", args: &[] },
    Method { name: "git_status", summary: "Return git status and diff of the terminal's directory, from the server that runs it.", args: &[] },
    Method { name: "list_files", summary: "List a folder of the terminal's directory, from the server that runs it.", args: &[("rel_path", "The folder, relative to the terminal's directory")] },
    Method { name: "read_file", summary: "Read a text file of the terminal's directory, from the server that runs it.", args: &[("rel_path", "Required. The file, relative to the terminal's directory")] },
    Method { name: "read_bytes", summary: "Read any file of the machine that runs the terminal, a piece at a time (base64, at most 512 KiB).", args: &[("path", "Required. The file: absolute, or relative to the terminal's directory"), ("offset", "Where the piece starts, in bytes"), ("length", "The piece's length in bytes")] },
    Method { name: "turn_image", summary: "Read an image a prompt in the terminal's transcript carried (base64), from the server that runs it.", args: &[("hash", "Required. The image's hash, as the transcript reports it")] },
    Method { name: "activity", summary: "Return the agent activity the server that runs the terminal resolves for it (activity.v1).", args: &[("debug", "Also return the inputs and the rule that decided")] },
    Method { name: "mark_seen", summary: "Mark the terminal's done, blocked or error report seen, for every client (the server that runs it keeps seen).", args: &[] },
    Method { name: "acknowledge", summary: "Tell the terminal's server the user acted on it: a done or error becomes idle.", args: &[] },
    Method { name: "prompt_sent", summary: "Tell the terminal's server a prompt was typed for the user, so it shows working until the agent takes it.", args: &[("prompt_id", "The prompt's id"), ("text_sha256", "The prompt text's SHA-256 (or text)"), ("client", "Who sent it")] },
    Method { name: "interrupted", summary: "Tell the terminal's server the user interrupted the agent.", args: &[] },
    Method { name: "report_activity", summary: "Report an app-server thread's activity for the tab it is linked to, with a lease.", args: &[("source", "app_server"), ("provider", "codex or traex"), ("thread_id", "Required"), ("phase", "Required. idle, working, blocked, done or error"), ("lease_ms", "How long the report holds")] },
    Method { name: "todos", summary: "Return the agent's to-do list and the history of its items' status changes this session, from the server that runs the terminal (activity.todos).", args: &[] },
];

pub const METHODS: &[Method] = &[
    Method { name: "session.list", summary: "List the sessions (workspaces).", args: &[] },
    Method { name: "session.view", summary: "Return the session's windows, layouts, and blocks.", args: &[("session_id", "The session")] },
    Method { name: "session.list_blocks", summary: "List every block in the session.", args: &[("session_id", "The session")] },
    Method { name: "session.describe_block", summary: "Return a block's placement and the methods it offers.", args: &[("block_id", "Required. The block")] },
    Method { name: "session.create", summary: "Create a session and return it, without depending on the key window: on this Mac in the key, main or frontmost window (a new window when none has a session here), or on a saved remote host. Over the control socket a connected host's session is returned once made; otherwise the result is accepted with the host's state.", args: &[("label", "The session's label"), ("cwd", "Its directory (on the host for host_id)"), ("host_id", "Make it on this saved remote host (its id in this Mac's fugue-server's remote_hosts.list)"), ("select", "Show it in its window; defaults to true")] },
    Method { name: "session.new_window", summary: "Create a window (tab) from a layout.", args: &[("layout", "Required. A layout from fugue.layout"), ("window_label", "The window's label"), ("focus", "Make it active; defaults to true")] },
    Method { name: "session.new_split", summary: "Create blocks in a new split beside an existing block.", args: &[("anchor_id", "The block to split; defaults to the focused block"), ("window_id", "Split this window's focused block"), ("direction", "horizontal or vertical"), ("side", "before or after"), ("ratio", "The before part's share, 0..1"), ("layout", "Required. A layout from fugue.layout"), ("focus", "Focus the first new block; defaults to false")] },
    Method { name: "session.new_layer", summary: "Create blocks in a new floating pane.", args: &[("window_id", "The window; defaults to the active window"), ("layout", "Required. A layout from fugue.layout"), ("focus", "Focus the first new block; defaults to false")] },
    Method { name: "session.close_window", summary: "Close a window and every block in it.", args: &[("window_id", "The window; defaults to the active window")] },
    Method { name: "session.close_layer", summary: "Close a floating layer and every block in it.", args: &[("layer_id", "Required. A floating layer from session.view")] },
    Method { name: "session.move_block", summary: "Move a block into a new split beside another.", args: &[("block_id", "Required"), ("anchor_block_id", "Required"), ("direction", "horizontal or vertical"), ("side", "before or after"), ("ratio", "The before part's share, 0..1")] },
    Method { name: "session.swap_blocks", summary: "Exchange the positions of two blocks.", args: &[("block_id", "Required"), ("other_block_id", "Required")] },
    Method { name: "session.float_block", summary: "Move a tiled block into a new floating layer.", args: &[("block_id", "Required")] },
    Method { name: "session.zoom_block", summary: "Toggle or set whether a block fills its window.", args: &[("block_id", "The block"), ("window_id", "Zoom this window's focused block"), ("zoom", "true, false, or absent to toggle")] },
    Method { name: "session.resize_pane", summary: "Move the border between two blocks.", args: &[("direction", "horizontal or vertical (or left/right/up/down with block_id and amount)"), ("before_block_id", ""), ("after_block_id", ""), ("ratio", "The before part's share, 0..1"), ("block_id", ""), ("amount", "Percent, with a left/right/up/down direction")] },
    Method { name: "session.move_window", summary: "Move a window in the tab order, one place up or down, or to another session, a new session or a window of its own.", args: &[("window_id", "Required"), ("before_window_id", "Place it before this window; absent moves it last"), ("index", "One-based position"), ("step", "-1 or 1: one place earlier or later (moved is false at either end)"), ("to_session_id", "Move it to the end of this session"), ("to", "new_session or new_window"), ("select", "With to: new_session, false leaves the window showing its current session (default true)")] },
    Method { name: "session.web_shell_link", summary: "The Web Shell link that opens a block in a browser, as the tab menu's Copy Web Shell Link copies it. Fails while Web Shell is off.", args: &[("block_id", "The block"), ("window_id", "This window's focused block")] },
    Method { name: "session.set_window_muted", summary: "Mute or unmute a window's notifications, as the tab menu's Mute Tab does.", args: &[("window_id", "Required"), ("muted", "Required. true or false")] },
    Method { name: "session.focus_block", summary: "Focus a block and make its window active.", args: &[("block_id", "Required")] },
    Method { name: "session.focus_window", summary: "Make a window the active window.", args: &[("window_id", "Required")] },
    Method { name: "session.focus_direction", summary: "Focus the nearest block in a direction.", args: &[("direction", "left, right, up or down")] },
    Method { name: "session.focus_next_pane", summary: "Focus the next pane.", args: &[("wrap", "Continue from the first")] },
    Method { name: "session.focus_previous_pane", summary: "Focus the previous pane.", args: &[("wrap", "Continue from the last")] },
    Method { name: "session.focus_next_window", summary: "Make the next window active.", args: &[("wrap", "Continue from the first")] },
    Method { name: "session.focus_previous_window", summary: "Make the previous window active.", args: &[("wrap", "Continue from the last")] },
    Method { name: "session.set_label", summary: "Set the session's label.", args: &[("label", "Empty restores the default")] },
    Method { name: "session.set_window_label", summary: "Set a window's label.", args: &[("window_id", "Required"), ("label", "Empty restores the dynamic title")] },
    Method { name: "session.set_block_label", summary: "Set a block's label.", args: &[("block_id", "Required"), ("label", "Empty restores the title")] },
    Method { name: "session.move", summary: "Move a session in the session order.", args: &[("session_id", "The session"), ("before_session_id", "Place it before this one; absent moves it last"), ("index", "One-based position"), ("step", "-1 or 1: one place earlier or later (moved is false at either end)")] },
    Method { name: "session.destroy", summary: "Close a session and every block in it.", args: &[("session_id", "Required")] },
    Method { name: "session.help", summary: "Describe the methods available through the session.", args: &[] },
    Method { name: "block.method", summary: "Call a method on a block.", args: &[("block_id", "Required"), ("method", "Required. A block method"), ("args", "The method's arguments")] },
    Method { name: "block.close", summary: "Close a block.", args: &[("block_id", "Required")] },
    Method { name: "server.config_reload", summary: "Read init.lua again and report its diagnostics.", args: &[] },
    Method { name: "client.keymap", summary: "Show what each key does.", args: &[] },
    Method { name: "help.all", summary: "Describe every method.", args: &[] },
];

/// A method by name; a block method as `com.superlogical.terminal.NAME`, with `block_id` first.
pub fn method_named(name: &str) -> Option<(String, String, Vec<(String, String)>)> {
    if let Some(m) = METHODS.iter().find(|m| m.name == name) {
        return Some((m.name.into(), m.summary.into(), m.args.iter().map(|(a, b)| (a.to_string(), b.to_string())).collect()));
    }
    let prefix = format!("{}.", crate::request::TERMINAL_CREATOR);
    let short = name.strip_prefix(&prefix)?;
    let m = BLOCK_METHODS.iter().find(|m| m.name == short)?;
    let mut args = vec![("block_id".to_string(), "Required".to_string())];
    args.extend(m.args.iter().map(|(a, b)| (a.to_string(), b.to_string())));
    Some((name.to_string(), m.summary.into(), args))
}

pub fn describe(name: &str, summary: &str, args: &[(String, String)]) -> Value {
    json!({
        "name": name,
        "summary": summary,
        "args": args.iter().map(|(a, b)| json!({"name": a, "description": b})).collect::<Vec<_>>(),
    })
}

fn describe_static(m: &Method) -> Value {
    let args: Vec<(String, String)> = m.args.iter().map(|(a, b)| (a.to_string(), b.to_string())).collect();
    describe(m.name, m.summary, &args)
}

pub fn help() -> Value {
    json!({
        "methods": METHODS.iter().map(describe_static).collect::<Vec<_>>(),
        "block_types": [{
            "creator_name": crate::request::TERMINAL_CREATOR,
            "flavors": [crate::request::shell_flavor()],
            "methods": BLOCK_METHODS.iter().map(describe_static).collect::<Vec<_>>(),
        }],
    })
}
