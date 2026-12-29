//! Terminal-backed tabs use the same non-interactive commands as
//! DeckComposerCommandCatalog. A transcript supplied by the server can
//! still belong to a live CLI. Its slash commands go to that CLI.
pub(crate) fn cli(program: &str) -> &str {
    match program {
        "trae" | "trae-cli" | "traecli" => "traex",
        "claude-code" => "claude",
        "antigravity" => "agy",
        "cursor-agent" | "grok build" => "cursor",
        id => id,
    }
}
pub(crate) struct BuiltIn {
    pub name: &'static str,
    pub description: [&'static str; 2],
    pub hint: Option<[&'static str; 2]>,
}
pub(crate) fn builtins(program: &str) -> &'static [BuiltIn] {
    match cli(program) {
    "claude"=> &[
BuiltIn{name:"compact",description:["Summarize this conversation to free up context", "压缩上下文：总结目前的对话，腾出上下文空间"],hint:Some(["<optional instructions>", "<可选：总结要求>"])},
BuiltIn{name:"clear",description:["Start fresh. Reopen earlier conversations with /resume", "清空上下文，开始新会话（旧会话可在 /resume 找回）"],hint:None},
BuiltIn{name:"init",description:["Analyze the repository and update CLAUDE.md", "分析代码库，生成或更新 CLAUDE.md"],hint:None},
BuiltIn{name:"add-dir",description:["Add another working directory to this session", "把另一个目录加入本次会话的工作目录"],hint:Some(["<path>", "<路径>"])},
BuiltIn{name:"btw",description:["Ask a quick question without interrupting the current task or adding to history", "顺便问一句：Claude 工作时也能马上回答，不打断它，也不进入对话记录"],hint:Some(["<question>", "<问题>"])},
],
    "codex"=> &[
BuiltIn{name:"compact",description:["Summarize this conversation to free up context", "压缩上下文：总结对话，避免撑满上下文"],hint:None},
BuiltIn{name:"review",description:["Review current changes for issues", "审查当前改动，找出问题"],hint:None},
BuiltIn{name:"init",description:["Create AGENTS.md with project instructions for Codex", "生成 AGENTS.md，写入给 Codex 的项目说明"],hint:None},
BuiltIn{name:"new",description:["Start a new conversation in this session", "在当前会话里开始新对话"],hint:None},
],
    "traex"=> &[
BuiltIn{name:"compact",description:["Summarize this conversation to free up context", "压缩上下文：总结对话，避免撑满上下文"],hint:None},
BuiltIn{name:"init",description:["Create AGENTS.md with project instructions", "生成 AGENTS.md，写入项目说明"],hint:None},
],
    "cursor"=> &[
BuiltIn{name:"summarize",description:["Summarize this conversation to free up context (like /compact)", "压缩上下文（同 /compact）：总结目前的对话，腾出上下文空间"],hint:None},
BuiltIn{name:"clear",description:["Start a new session", "开始新会话"],hint:None},
BuiltIn{name:"plan",description:["Plan the task before making changes", "用计划模式处理任务：先出方案，不直接改代码"],hint:Some(["<task>", "<任务>"])},
BuiltIn{name:"ask",description:["Switch to read-only Q&A without editing files or running commands", "切换问答模式：只读，不改文件也不运行命令"],hint:None},
BuiltIn{name:"debug",description:["Switch to debug mode or debug a specific task", "切换调试模式，或用调试模式处理一项任务"],hint:Some(["<optional task>", "<可选：任务>"])},
BuiltIn{name:"goal",description:["Set a goal to pursue until completion", "设定持续目标：空闲时也继续推进，直到完成"],hint:Some(["<goal>", "<目标>"])},
BuiltIn{name:"commit",description:["Stage and commit current changes without pushing", "让 agent 暂存并提交当前改动（不推送）"],hint:None},
BuiltIn{name:"add-dir",description:["Add another directory to this workspace", "把另一个目录加入本次会话的工作区"],hint:Some(["<path>", "<路径>"])},
],
    "agy"=> &[
BuiltIn{name:"compact",description:["Summarize this conversation to free up context", "压缩上下文：总结对话，腾出上下文空间"],hint:None},
BuiltIn{name:"clear",description:["Clear the conversation and start fresh", "清空对话，开始新会话"],hint:None},
],
    _=> &[],
    }
}

pub(crate) fn resume_goal(program: &str) -> &'static str {
    match cli(program) {
        "codex" | "traex" => "/goal resume",
        _ => "Continue working toward the goal",
    }
}
pub(super) fn terminal_command(program: &str, text: &str) -> bool {
    let Some(name) = text.trim().strip_prefix('/') else {
        return false;
    };
    (name == "goal resume" && resume_goal(program) == "/goal resume")
        || builtins(program).iter().any(|c| c.name == name)
}

// In Cursor and Antigravity a trailing space dismisses the terminal's
// own list before Enter.
pub(super) fn close_list(program: &str, text: &str) -> bool {
    let s = text.trim();
    matches!(cli(program), "cursor" | "agy")
        && s.starts_with('/')
        && s.len() > 1
        && !s.contains(char::is_whitespace)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn resume_uses_the_cli_only_for_codex_and_trae() {
        for name in ["trae-cli", "codex", "traex"] {
            assert!(terminal_command(name, resume_goal(name)));
            assert!(!terminal_command(name, "/goal resume later"));
        }
        for name in ["claude-code", "cursor-agent"] {
            assert!(!terminal_command(name, "/goal resume"));
            assert_eq!(resume_goal(name), "Continue working toward the goal");
        }
    }
    #[test]
    fn cli_catalog_and_hosted_terminal_delivery_are_provider_specific() {
        for (id, names) in [
            ("claude-code", "compact clear init add-dir btw"),
            ("codex", "compact review init new"),
            ("trae-cli", "compact init"),
            (
                "grok build",
                "summarize clear plan ask debug goal commit add-dir",
            ),
            ("antigravity", "compact clear"),
            ("gemini", ""),
        ] {
            assert_eq!(
                builtins(id)
                    .iter()
                    .map(|b| b.name)
                    .collect::<Vec<_>>()
                    .join(" "),
                names
            );
        }
        assert!(terminal_command("codex", "/compact"));
        assert!(terminal_command("traex", "/init"));
        for s in [
            "/",
            "/review later",
            "/new\nmore",
            "/model",
            "/path",
            "text /init",
        ] {
            assert!(!terminal_command("codex", s));
        }
        assert!(!terminal_command("traex", "/review"));
    }
    #[test]
    fn only_cursor_and_agy_dismiss_the_cli_completion_list() {
        assert!(close_list("cursor-agent", " /zen "));
        assert!(close_list("agy", "/clear"));
        assert!(!close_list("codex", "/new"));
        for s in ["/", "/ask more", "/goal\nnext", "echo /ask"] {
            assert!(!close_list("cursor", s));
        }
    }
}
