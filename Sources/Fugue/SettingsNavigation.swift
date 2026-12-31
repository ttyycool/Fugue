import Combine
import Foundation

enum SettingsPage: String, CaseIterable, Identifiable {
    case interface, themes, terminal, shortcuts, integrations, schedules, remoteHosts, notifications, developer
    var id: String { rawValue }
    var title: String {
        switch self {
        case .schedules: return "Scheduled Tasks"
        case .remoteHosts: return "Remote Hosts"
        default: return rawValue.capitalized
        }
    }
    var symbol: String {
        switch self {
        case .interface: return "macwindow"
        case .themes: return "paintpalette.fill"
        case .terminal: return "terminal.fill"
        case .shortcuts: return "keyboard"
        case .integrations: return "puzzlepiece.extension.fill"
        case .schedules: return "calendar.badge.clock"
        case .remoteHosts: return "globe"
        case .notifications: return "bell.badge"
        case .developer: return "hammer.fill"
        }
    }
    var asset: String { self == .remoteHosts ? "SettingsIconRemote" : "SettingsIcon" + rawValue.capitalized }
}

/// One Settings search result per setting, as Build 1853's index: a breadcrumb
/// ("Terminal › Typography"), the setting's title and a one-line description (taken
/// from the strings; remote, server, update and font-weight entries are left out).
struct SettingsSearchEntry: Identifiable {
    let id: String, target: String, title: String, page: SettingsPage, section: String?, detail: String,
        keywords: String
    var paneBehavior: Bool = false
    var advancedFont: Bool = false
    var agentCommands: Bool = false
    var breadcrumb: String { page.title + (section.map { " › " + $0 } ?? "") }
    static let all: [Self] = [
        .init(
            id: "color-scheme", target: "appearance", title: "Color scheme", page: .interface, section: "Appearance",
            detail: "Select a live Auto, Light, or Dark material preview. Auto follows the system appearance.",
            keywords: "auto light dark appearance"),
        .init(
            id: "interface-style", target: "appearance", title: "Interface style", page: .interface,
            section: "Appearance",
            detail: "Preview Glass or Classic materials with the current theme tint and select a surface style.",
            keywords: "classic glass material surface"),
        .init(
            id: "tint-with-theme", target: "appearance", title: "Tint with theme", page: .interface,
            section: "Appearance", detail: "Apply the selected theme's colors to interface surfaces.",
            keywords: "tint colors"),
        .init(
            id: "tabs", target: "tabs", title: "Tab style", page: .interface, section: "Tabs",
            detail: "Place tabs Above, on the Left Side, or on the Right Side of the window.",
            keywords: "above left right sidebar position fill available space"),
        .init(
            id: "fill-tab-space", target: "tabs", title: "Fill available space", page: .interface, section: "Tabs",
            detail:
                "Available with horizontal tabs: expand tabs equally to fill the bar, showing backgrounds only for two or more tabs.",
            keywords: ""),
        .init(
            id: "tab-icons", target: "tabs", title: "Show tab icons", page: .interface, section: "Tabs",
            detail: "Show zero to three pane icons in vertical tabs, or up to five in horizontal tabs.",
            keywords: "icon count slider"),
        .init(
            id: "tab-icon-colors", target: "tabs", title: "Use color for tab icons", page: .interface, section: "Tabs",
            detail: "Show colored icons Always, For active panes, For active tabs, or Never.", keywords: ""),
        .init(
            id: "shell-icon-theme", target: "tabs", title: "Shell icon theme", page: .interface, section: "Tabs",
            detail:
                "Choose Default artwork, Use theme for background and foreground colors, or Use theme accent for accents.",
            keywords: "use theme accent logos"),
        .init(
            id: "sidebar-text-size", target: "window", title: "Sidebar text size", page: .interface, section: "Window",
            detail:
                "Available with vertical tabs: set the size of session and tab titles in the sidebar, or follow the Sidebar icon size in System Settings.",
            keywords: "session title size sidebar icon size sidebar row size follow system size"),
        .init(
            id: "window", target: "window", title: "Preserve width when resizing sidebar", page: .interface,
            section: "Window",
            detail:
                "Available with vertical tabs: resize panes when showing or hiding the sidebar, keeping the window width unchanged.",
            keywords:
                "keep window width preserve window width fixed window width resizing sidebar keep window size collapse sidebar"
        ),
        .init(
            id: "sidebar-gesture", target: "window", title: "Use a gesture to toggle the sidebar", page: .interface,
            section: "Window",
            detail:
                "Available with vertical tabs: choose whether a swipe or an Option-swipe shows or hides the sidebar, or turn the gesture off. Hold the ⌥ key to scroll content sideways instead.",
            keywords: "show or hide sidebar two finger swipe trackpad gesture horizontal scroll option"),
        .init(
            id: "panes", target: "panes", title: "Pane style", page: .interface, section: "Panes",
            detail: "Choose Comfortable or Compact pane surfaces and spacing.", keywords: "comfortable compact split"),
        .init(
            id: "pane-headers", target: "panes", title: "Show pane headers", page: .interface, section: "Panes",
            detail: "Show the title and controls above each pane.", keywords: ""),
        .init(
            id: "match-backgrounds", target: "panes", title: "Match program backgrounds", page: .interface,
            section: "Panes", detail: "Color a pane and its header with the background a full-screen program paints.",
            keywords: "terminal background program background"),
        .init(
            id: "pane-behavior", target: "pane-behavior", title: "Pane Behavior", page: .interface, section: nil,
            detail:
                "Set the space between a pane's edges and its terminal text, and the color drawn there. Opens from Customize pane behavior under Panes.",
            keywords: "customize pane behavior terminal padding spacing around text", paneBehavior: true),
        .init(
            id: "padding-horizontal", target: "padding", title: "Horizontal padding", page: .interface,
            section: "Pane Behavior", detail: "Set the space to the left and right of the terminal text.",
            keywords: "padding x horizontal inset horizontal margin", paneBehavior: true),
        .init(
            id: "padding-vertical", target: "padding", title: "Vertical padding", page: .interface,
            section: "Pane Behavior",
            detail: "Set the space below the terminal text, and above it when pane headers are hidden.",
            keywords: "padding y vertical", paneBehavior: true),
        .init(
            id: "padding-color", target: "padding", title: "Padding color", page: .interface, section: "Pane Behavior",
            detail: "Use the pane background or extend edge-cell backgrounds into the padding.",
            keywords: "extend always background", paneBehavior: true),
        .init(
            id: "highlight-active-pane", target: "active-pane", title: "Highlight active pane edges", page: .interface,
            section: "Pane Behavior", detail: "Highlight the edges of the focused pane, following focus.",
            keywords: "highlight active pane show border on active pane focus ring color opacity animation",
            paneBehavior: true),
        .init(
            id: "fade-inactive-panes", target: "active-pane", title: "Fade inactive panes", page: .interface,
            section: "Pane Behavior", detail: "Fade unfocused pane surfaces, content, both, or neither.",
            keywords: "surface & content surface and content fade inactive pane content", paneBehavior: true),
        .init(
            id: "fade-inactive-windows", target: "active-pane", title: "Fade panes for inactive windows",
            page: .interface, section: "Pane Behavior",
            detail:
                "Fade inactive windows while respecting the pane fade choice. Glass content fades equally in every pane.",
            keywords: "background window window deactivation use pane fade choice", paneBehavior: true),
        .init(
            id: "autobalance", target: "splits-focus", title: "Autobalance splits", page: .interface,
            section: "Pane Behavior",
            detail: "Evenly resize a tab's panes when one opens or closes, keeping dividers you drag.",
            keywords: "manual split size balance", paneBehavior: true),
        .init(
            id: "focus-follows-mouse", target: "splits-focus", title: "Focus follows mouse", page: .interface,
            section: "Pane Behavior", detail: "Focus a pane by moving the pointer over it, without clicking.",
            keywords: "without clicking hover", paneBehavior: true),
        .init(
            id: "gestures", target: "gestures", title: "Use trackpad gestures", page: .interface, section: "Gestures",
            detail:
                "Spread two fingers over a pane to zoom it and pinch them to restore it, and swipe to show or hide the sidebar.",
            keywords: "two finger pinch disable gestures turn off gestures trackpad gestures zoom"),
        .init(
            id: "animation", target: "animation", title: "Animation style", page: .interface, section: "Animation",
            detail:
                "Choose Snappy, Natural, or Off for pane motion, the active border, and showing or hiding the sidebar. Off while Reduce Motion is on.",
            keywords: "disable animations turn off animations sidebar animation motion"),
        .init(
            id: "app-icon", target: "app-icon", title: "App icon", page: .interface, section: "App Icon",
            detail: "Choose Default — Dynamic, Bright, or Twilight artwork for the app icon.",
            keywords: "application icon dock"),
        .init(
            id: "app-icon-visibility", target: "app-icon", title: "Show app icon", page: .interface,
            section: "App Icon",
            detail:
                "Show Fugue's icon in the Dock and menu bar, the Dock only, or the menu bar only while no window is open.",
            keywords: "dock and menu bar application switcher hide menu bar icon show menu bar icon"),
        .init(
            id: "language", target: "language", title: "Language", page: .interface, section: nil,
            detail: "Choose System, English, or 简体中文 for menus, Settings, the command palette, and search.",
            keywords:
                "interface language display language localization locale translation chinese simplified chinese english 中文 简体中文 英文 语言 界面语言"
        ),
        .init(
            id: "startup", target: "startup", title: "Show window on launch", page: .interface, section: nil,
            detail: "Automatically open workspace windows when Fugue launches.",
            keywords: "show window on launch open window on startup launch in background hide window on launch"),
        .init(
            id: "keep-running-after-last-window-closed", target: "startup",
            title: "Keep running after the last window closes", page: .interface, section: nil,
            detail: "Keep Fugue running in the background after closing the last window so scheduled tasks continue to run.",
            keywords: "keep running background close last window quit dock scheduled tasks 后台 运行 关闭 最后一个窗口 定时任务"),
        .init(
            id: "automatic-updates", target: "updates", title: "Automatic updates", page: .interface,
            section: "Updates",
            detail: "Choose whether Fugue only offers updates, downloads them, or installs them when idle.",
            keywords: "update automatic automation download install notify sparkle upgrade check for updates"),
        .init(
            id: "check-for-updates", target: "updates", title: "Check for Updates", page: .interface,
            section: "Updates",
            detail: "Check whether a newer version of Fugue is available to download and install.",
            keywords: "check for updates software update sparkle version upgrade download restart"),
        .init(
            id: "light-themes", target: "light-themes", title: "Light theme", page: .themes, section: "Light Mode",
            detail: "Choose a custom, default, or built-in palette used in light mode.",
            keywords:
                "edit light theme customize light theme duplicate light theme delete light theme theme customizer palette"
        ),
        .init(
            id: "light-extended", target: "light-themes", title: "Use extended theme palette", page: .themes,
            section: "Light Mode",
            detail: "Use the theme's colors 16–255 in light mode, or xterm's standard palette when off.",
            keywords: "extended palette extended colours standard palette generated palette"),
        .init(
            id: "dark-themes", target: "dark-themes", title: "Dark theme", page: .themes, section: "Dark Mode",
            detail: "Choose a custom, default, or built-in palette used in dark mode.",
            keywords: "customize dark theme duplicate dark theme delete dark theme palette"),
        .init(
            id: "dark-extended", target: "dark-themes", title: "Use extended theme palette", page: .themes,
            section: "Dark Mode",
            detail: "Use the theme's colors 16–255 in dark mode, or xterm's standard palette when off.",
            keywords: "extended palette extended colours standard palette"),
        .init(
            id: "import-theme", target: "import-theme", title: "Import Theme", page: .themes, section: nil,
            detail: "Add a Ghostty or iTerm palette to your custom themes.",
            keywords: "ghostty iterm custom remove file"),
        .init(
            id: "typography", target: "typography", title: "Typography", page: .terminal, section: nil,
            detail: "Preview and choose the terminal font, size, and style.",
            keywords:
                "typography preview font size style character spacing line height ligatures smoothing fallback advanced"
        ),
        .init(
            id: "terminal-font", target: "typography", title: "Terminal font", page: .terminal, section: "Typography",
            detail: "Browse monospaced or all installed fonts to choose the terminal typeface.",
            keywords: "monospaced fonts family"),
        .init(
            id: "font-size", target: "typography", title: "Font size", page: .terminal, section: "Typography",
            detail: "Adjust terminal text size in points.", keywords: "points pt"),
        .init(
            id: "font-style", target: "typography", title: "Font style", page: .terminal, section: "Typography",
            detail: "Choose an installed face of the terminal font, such as Light or Book.", keywords: "face weight"),
        .init(
            id: "advanced-font", target: "advanced-font", title: "Advanced Font Settings", page: .terminal,
            section: nil,
            detail:
                "Adjust character spacing, line height, ligatures, smoothing, and fallback fonts. Opens from Advanced under Typography.",
            keywords: "advanced font settings advanced typography advanced font options", advancedFont: true),
        .init(
            id: "character-spacing", target: "advanced-font", title: "Character spacing", page: .terminal,
            section: "Advanced Font Settings",
            detail: "Tighten or widen terminal character spacing in pixels or percent.",
            keywords: "adjust-cell-width letter spacing", advancedFont: true),
        .init(
            id: "line-height", target: "advanced-font", title: "Line height", page: .terminal,
            section: "Advanced Font Settings", detail: "Add or remove space between terminal lines.",
            keywords: "adjust-cell-height leading", advancedFont: true),
        .init(
            id: "ligatures", target: "advanced-font", title: "Ligatures", page: .terminal,
            section: "Advanced Font Settings", detail: "Join characters like -> and != into single symbols.",
            keywords: "calt liga font features", advancedFont: true),
        .init(
            id: "bold-italic", target: "advanced-font", title: "Bold and italic", page: .terminal,
            section: "Advanced Font Settings",
            detail: "Draw bold and italic always, only when the font has them, or turn either off.",
            keywords: "font-synthetic-style font-style-italic if the font has them synthetic", advancedFont: true),
        .init(
            id: "font-smoothing", target: "advanced-font", title: "Font smoothing", page: .terminal,
            section: "Advanced Font Settings", detail: "Smooth the edges of terminal text.", keywords: "thicken",
            advancedFont: true),
        .init(
            id: "fallback-fonts", target: "advanced-font", title: "Fallback fonts", page: .terminal,
            section: "Advanced Font Settings",
            detail: "Choose fonts, in order, for characters the terminal font doesn't have.",
            keywords: "missing characters", advancedFont: true),
        .init(
            id: "colors", target: "colors", title: "Improve text contrast", page: .terminal, section: "Colors",
            detail: "Adjust low-contrast text against its background; included when using the theme palette.",
            keywords: "minimum contrast unreadable text"),
        .init(
            id: "force-palette", target: "colors", title: "Force theme palette for text", page: .terminal,
            section: "Colors",
            detail: "Map RGB and extended text colors to the nearest theme color, then correct contrast.",
            keywords: "force theme colors force theme colours"),
        .init(
            id: "display-p3", target: "colors", title: "Use Display P3 color space", page: .terminal, section: "Colors",
            detail: "Read theme and program colors as Display P3, like Ghostty's window-colorspace.",
            keywords: "window-colorspace wide gamut"),
        .init(
            id: "cursor", target: "cursor", title: "Cursor style", page: .terminal, section: "Cursor",
            detail: "Choose a block, bar, or underline cursor.", keywords: "block bar underline shape"),
        .init(
            id: "blink-speed", target: "cursor", title: "Blink speed", page: .terminal, section: "Cursor",
            detail: "Choose Off, Slow, Normal, Fast, or Custom to edit the blink interval.", keywords: "blink"),
        .init(
            id: "blink-interval", target: "cursor", title: "Blink interval", page: .terminal, section: "Cursor",
            detail: "Set the time between cursor blinks in milliseconds when Blink speed is Custom.",
            keywords: "milliseconds custom"),
        .init(
            id: "force-cursor", target: "cursor", title: "Force style", page: .terminal, section: "Cursor",
            detail: "Ignore application requests to change cursor shape.", keywords: ""),
        .init(
            id: "cursor-shaders", target: "cursor", title: "Cursor shaders", page: .terminal, section: "Cursor",
            detail: "Draw a trail shader, such as Warp, Comet, or Blaze, behind terminal cursors.",
            keywords:
                "cursor trail effect animation smear glow ghostty shader custom-shader shadertoy warp sweep comet blaze rainbow gradient frozen gpu metal"
        ),
        .init(
            id: "cursor-shader", target: "cursor", title: "Cursor shader", page: .terminal, section: "Cursor",
            detail: "With Cursor shaders on, choose the effect they draw, such as Warp, Comet, or Blaze.",
            keywords:
                "cursor shader trail style effect warp sweep comet blaze tapered rainbow gradient frozen"
        ),
        .init(
            id: "keyboard", target: "keyboard", title: "Show key sequence hints", page: .terminal, section: "Keyboard",
            detail: "Show the keys that can come next after the first key of a sequence, such as a tmux-style prefix.",
            keywords: "prefix tmux"),
        .init(
            id: "option-key", target: "keyboard", title: "Option key", page: .terminal, section: "Keyboard",
            detail: "Choose whether the Option key sends Alt or types special characters.",
            keywords: "special characters alt meta composes layout"),
        .init(
            id: "scrolling", target: "scrolling", title: "Smooth scrolling", page: .terminal, section: "Scrolling",
            detail: "Move through terminal history by pixels instead of whole lines.",
            keywords: "trackpad magic mouse history"),
        .init(
            id: "resizing", target: "resizing", title: "Smooth terminal resizing", page: .terminal, section: "Resizing",
            detail: "Reflow terminal text on the frame a pane changes size.", keywords: "reflow resize"),
        .init(
            id: "selection", target: "selection", title: "Copy on selection", page: .terminal, section: "Selection",
            detail: "Automatically copy selected terminal text to the clipboard.",
            keywords: "selection preview clipboard"),
        .init(
            id: "copy-animation", target: "selection", title: "Play animation on copy", page: .terminal,
            section: "Selection", detail: "Shine across the selection to confirm each copy.", keywords: "shine"),
        .init(
            id: "selection-foreground", target: "selection", title: "Selection foreground", page: .terminal,
            section: "Selection", detail: "Choose the text color inside a selection.", keywords: "theme cell colors"),
        .init(
            id: "selection-background", target: "selection", title: "Selection background", page: .terminal,
            section: "Selection", detail: "Choose the fill color behind selected text.", keywords: "theme cell colors"),
        .init(
            id: "rounded-selection", target: "selection", title: "Rounded corners", page: .terminal,
            section: "Selection", detail: "Round the corners of terminal text selections.", keywords: ""),
        .init(
            id: "links", target: "links", title: "Links that open apps", page: .terminal, section: "Links",
            detail: "Ask before, always, or never open links such as ssh:// that launch another app.",
            keywords: "ask before opening ask first always never ssh apps"),
        .init(
            id: "path-browser", target: "path-browser", title: "Show recently used paths", page: .terminal,
            section: "Integrated Path Browser",
            detail: "List the paths you chose most recently first, shared by every window on this Mac.",
            keywords: "insert path file folder recent"),
        .init(
            id: "titles", target: "titles", title: "Prefer generated titles", page: .terminal, section: "Titles",
            detail: "Show the running program and its directory instead of titles that shells set.",
            keywords: "working directory ignore shell titles always use generated titles tab names"),
        .init(
            id: "shell", target: "shell", title: "Startup command", page: .terminal, section: "Shell",
            detail: "Set the executable and arguments, or leave empty for the default login shell.",
            keywords: "shell executable arguments login new tabs splits"),
        .init(
            id: "restore", target: "restore", title: "Restore sessions on launch", page: .terminal,
            section: "Restore on Launch",
            detail:
                "Reopen windows, tabs and splits in their folders and resume coding agent conversations after Fugue restarts.",
            keywords:
                "restore reopen relaunch restart quit sessions tabs splits resume conversation claude codex traex agy antigravity cursor 恢复 重启 会话 对话"
        ),
        .init(
            id: "toggle-visibility", target: "shortcuts", title: "Toggle Visibility", page: .shortcuts,
            section: "Global Shortcuts",
            detail: "Record keys that show Fugue from any app, or hide it when it's in front.",
            keywords: "toggle-visibility toggle visibility global hotkey"),
        .init(
            id: "shortcuts", target: "shortcuts", title: "Shortcuts", page: .shortcuts, section: nil,
            detail: "Search every action and the keys bound to it, and record, remove, or reset shortcuts.",
            keywords:
                "keyboard shortcuts default shortcuts search shortcuts filter shortcuts bindings record customize key sequence reset"
        ),
        .init(
            id: "coding-agents", target: "coding-agents", title: "Integrate with available agents", page: .integrations,
            section: "Coding Agents", detail: "Installs a Fugue skill and session hooks for supported agents, and connects to their status line to read usage limits",
            keywords: "claude code codex traex trae antigravity agy cursor skill hooks integrate available agents"),
        .init(
            id: "agent-commands", target: "agent-commands", title: "Agent Commands", page: .integrations, section: "Coding Agents",
            detail:
                "Register your own alias or script for a coding agent, to choose it for new sessions and reopen its sessions with it.",
            keywords: "agent command alias script wrapper function register account config folder claude codex traex agy cursor 命令 别名 脚本 登记 账号 配置目录",
            agentCommands: true),
        .init(
            id: "session-naming", target: "session-naming", title: "Let agents name tabs", page: .integrations,
            section: "Coding Agents", detail: "Agents label the tab after the task they're working on",
            keywords: "coding agents tab naming session naming label task name tabs name sessions"),
        .init(
            id: "session-clear-tab-naming", target: "session-clear-tab-naming", title: "Reset tab name on new session", page: .integrations,
            section: "Coding Agents",
            detail: "Renames the tab using the template below on /clear or /new",
            keywords: "clear new reset tab label session coding agent feishu group template format 换新会话 新会话 清空 重置 标签页 名称 改名 模板 格式 变量 飞书 群聊 群名"),
        .init(
            id: "web-shell-permanent", target: "web-shell", title: "Permanent Web Shell URL", page: .integrations,
            section: "Web Shell",
            detail: "Open your Fugue workspace from any browser or phone with a persistent link and QR code.",
            keywords: "web shell permanent url link qr code browser phone pwa 网页终端 永久链接 二维码 浏览器"
        ),
        .init(
            id: "feishu-bridge", target: "feishu-bridge", title: "Feishu", page: .integrations, section: "Feishu",
            detail:
                "Connect a Feishu or Lark bot in one scan to stream agent terminal output in thread segments and reply with prompts",
            keywords:
                "feishu lark bot bridge topic thread card streaming sync qr web terminal xterm permission collaborator grant share group chat id dm 飞书 机器人 扫码 网页终端 实时操作 权限 协作者 分享群 私聊"
        ),
        .init(
            id: "feishu-target-chat-id", target: "feishu-target-chat-id", title: "Target Chat ID",
            page: .integrations, section: "Feishu",
            detail: "Defaults to Direct Message. Override with a group Chat ID (oc_…) or Open ID (ou_…).",
            keywords: "feishu lark chat id open id dm direct message group target advanced 飞书 群聊 私聊 目标会话 高级"
        ),
        .init(
            id: "feishu-dual-track", target: "feishu-bridge", title: "Auto-sync desktop agent sessions",
            page: .integrations, section: "Feishu",
            detail: "Publish each agent window to Feishu and stream its terminal output in segments",
            keywords: "feishu lark sync auto claude codex traex trae 飞书 自动同步"),
        .init(
            id: "feishu-group-flat-chat", target: "feishu-bridge", title: "Flat chat in groups",
            page: .integrations, section: "Feishu",
            detail: "Bind each group to one terminal tab: messages to the bot go to that tab and its output posts as ordinary messages. Use /bind and /unbind in the group, or the tab's menu. Direct messages keep topics.",
            keywords: "feishu lark flat chat group bind unbind terminal tab topic thread 飞书 平铺 群聊 绑定 解绑 终端 话题"),
        .init(
            id: "feishu-repost-finished-replies", target: "feishu-bridge", title: "Repost finished replies",
            page: .integrations, section: "Feishu",
            detail: "When a turn ends, its final card is sent again as a new message and the card that showed the turn's progress is recalled. Feishu shows no unread badge or @mention alert for a card that is only updated; the chat shows that the bot recalled a message.",
            keywords: "feishu lark unread notification notify mention alert repost resend recall final reply card turn 飞书 未读 提醒 通知 重发 撤回 回复 卡片 回合 完成"),
        .init(
            id: "feishu-personal-trigger", target: "feishu-bridge", title: "Personal slash trigger (/fugue, /ai)",
            page: .integrations, section: "Feishu",
            detail: "Listen for your own /fugue or /ai messages in Feishu and reply directly to the original message with your fixed AI suffix.",
            keywords: "feishu lark personal trigger prefix agent model effort slash /fugue /ai 飞书 个人 斜杠 触发 前缀"),
        .init(
            id: "feishu-group-mention-free", target: "feishu-bridge", title: "Mention-free group messages",
            page: .integrations, section: "Feishu",
            detail: "Replies inside a session's topic and messages in a bound flat group reach the agent without @mentioning the bot. Only you and granted collaborators count; starting a session still needs an @mention.",
            keywords: "feishu lark mention at free group topic thread 飞书 免 @ 艾特 群聊 话题"),
        .init(
            id: "feishu-show-tool-calls", target: "feishu-bridge", title: "Include tool calls",
            page: .integrations, section: "Feishu",
            detail: "Show collapsible tool call panels (shell commands, file reads, and edits) in Feishu cards",
            keywords: "feishu lark tool calls bash read edit panel output 飞书 工具调用 折叠面板 输出"),
        .init(
            id: "feishu-show-thinking", target: "feishu-bridge", title: "Include thinking process",
            page: .integrations, section: "Feishu",
            detail: "Show agent reasoning and thinking summaries in Feishu cards",
            keywords: "feishu lark thinking reasoning thought chain cot output 飞书 思考过程 推理 思考摘要 输出"),
        .init(
            id: "feishu-card-footer-extension", target: "feishu-card-footer-extension",
            title: "Custom card footer script", page: .integrations, section: "Feishu",
            detail: "Run a local shell script periodically in the background and append its output segments to Feishu card footers",
            keywords: "feishu lark footer script extension custom command quota botmux refresh interval advanced 飞书 卡片底部 自定义脚本 扩展 配额 刷新 高级"),
        .init(
            id: "feishu-user-oauth", target: "feishu-bridge", title: "User OAuth for Agents",
            page: .integrations, section: "Feishu",
            detail: "Host your Feishu user token in Fugue so agents create docs and call user-scoped APIs as you, with automatic keepalive refresh.",
            keywords: "feishu lark oauth user token auth login scope keepalive refresh agent docx 飞书 用户授权 托管 保活 令牌 文档权限"),
        .init(
            id: "feishu-topic-routing", target: "feishu-topic-routing",
            title: "Topic Routing", page: .integrations, section: "Feishu",
            detail:
                "Set default Feishu groups for new tabs per session, or route open tabs to Feishu topic groups.",
            keywords: "feishu lark topic routing route group default tab session no-feishu-route 飞书 话题去向 路由 默认群 会话 标签页 群聊"),
        .init(
            id: "feishu-scheduled-tasks", target: "feishu-scheduled-tasks", title: "Scheduled Tasks",
            page: .schedules, section: nil,
            detail: "Run recurring cron, interval, or one-shot Feishu agent tasks with optional China statutory workday calendar filtering",
            keywords: "feishu lark schedule scheduled tasks cron timer recurring interval workday holiday calendar china cn 飞书 定时任务 计划任务 定时 任务 调度 日历 法定 工作日 节假日"),
        .init(
            id: "feishu-schedule-defaults", target: "feishu-schedule-defaults", title: "Schedule Defaults",
            page: .schedules, section: nil,
            detail: "Configure default target, title template, time zone, idle tab close, max run timeout, failure alert threshold, dedicated workspace, and China work calendar auto-updates",
            keywords: "feishu lark schedule scheduled tasks cron defaults target title template timezone time zone idle close max run timeout failure alert dedicated workspace calendar 飞书 定时任务 计划任务 全局默认 默认目标 标题模板 时区 空闲关闭 超时 失败告警 独立工作区 工作日历"),
        .init(
            id: "remote-hosts", target: "remote-hosts", title: "Remote Hosts", page: .remoteHosts, section: "Remote Hosts",
            detail: "Add a Fugue HTTP, HTTPS, or SSH address to use its sessions in every window.",
            keywords: "remote host server ssh http https websocket tunnel connect devbox linux windows 远程 主机 服务器 连接"),
        .init(
            id: "remote-hosts-relay", target: "remote-hosts-relay", title: "Relay Server", page: .remoteHosts,
            section: "Relay Server",
            detail: "Register this Mac's Fugue Server with one relay: address, access token and the name other machines see. Feishu web terminal links use it too.",
            keywords: "relay forward proxy tunnel token address node name feishu lark web terminal 转发 中转 隧道 令牌 地址 节点 名称 飞书 网页终端"),
        .init(
            id: "remote-hosts-discovery", target: "remote-hosts-discovery", title: "Machines on the Relay",
            page: .remoteHosts, section: "Machines on the Relay",
            detail: "See the other Fugue Servers on your relay and connect to one with its token.",
            keywords: "relay discover discovery nodes machines online list 转发 发现 在线 机器 节点 列表"),
        .init(
            id: "remote-hosts-this-mac", target: "remote-hosts-this-mac", title: "Connect to This Mac",
            page: .remoteHosts, section: "Connect to This Mac",
            detail: "Show this Mac's pairing link and QR code, and copy its token, so another machine can connect.",
            keywords: "pair pairing qr code link token share this mac 配对 二维码 链接 令牌 本机"),
        .init(
            id: "notification-position", target: "notification-position", title: "Notification position",
            page: .notifications, section: "In-App Notifications", detail: "Choose where in-app notifications appear.",
            keywords: "in app top bottom left center right"),
        .init(
            id: "program-activity", target: "program-activity", title: "Program activity", page: .notifications,
            section: "Program Activity",
            detail:
                "Choose how status from processes and agents shows in tabs, notifications, the Dock badge and sounds.",
            keywords: "working blocked error done tabs system notifications dock badge sound idle processes"),
        .init(
            id: "terminal-notifications", target: "terminal-notifications", title: "Terminal notifications",
            page: .notifications, section: "System Notifications",
            detail: "Programs can send notifications with OSC 9 or OSC 777",
            keywords: "osc 9 777 permission macos alerts"),
        .init(
            id: "developer-mode", target: "developer-mode", title: "Developer Mode", page: .developer,
            section: "Developer", detail: "Reveal settings for development and debugging.",
            keywords: "debug development diagnostics"),
        .init(
            id: "developer-local-api", target: "developer-local-api", title: "Local API URL", page: .developer,
            section: "Local API", detail: "Inspect the local API endpoint when Developer Mode is enabled.",
            keywords: "unix endpoint socket copy developer"),
        .init(
            id: "developer-installation", target: "developer-installation", title: "Installation status",
            page: .developer, section: "Fugue Installation",
            detail: "Check whether the included Fugue tools are ready to run.",
            keywords: "version app cli launcher details developer"),
        .init(
            id: "developer-experimental", target: "developer-experimental", title: "Metal terminal renderer",
            page: .developer, section: "Experimental",
            detail: "Accelerate terminal grid and glyph rendering on GPU using a Metal glyph atlas.",
            keywords: "metal gpu terminal renderer glyph atlas experimental"
        )
    ]
}

struct SettingsDestination: SettingsRouteDestination {
    let page: SettingsPage
    var activity: ProgramActivityState? = nil
    var paneBehavior: Bool = false
    var advancedFont: Bool = false
    /// Integrations' Agent Commands.
    var agentCommands: Bool = false
    var search: Bool = false
    var isSearch: Bool { search }
    var searchDestination: SettingsDestination { SettingsDestination(page: page, search: true) }
    static var home: SettingsDestination { SettingsDestination(page: .interface) }
}

/// The Settings window's history (FugueSettingsUI's `SettingsHistory`, shared with the server
/// settings of Deck and the menu bar helper) with the Terminal's pages and subpages.
typealias SettingsRoute = SettingsHistory<SettingsDestination>

extension SettingsHistory where Destination == SettingsDestination {
    var history: [SettingsPage] { destinations.map(\.page) }
    var page: SettingsPage { current.page }
    var activity: ProgramActivityState? { current.activity }
    var paneBehavior: Bool { current.paneBehavior }
    var advancedFont: Bool { current.advancedFont }
    var agentCommands: Bool { current.agentCommands }
    var title: String {
        search
            ? "Search"
            : paneBehavior ? "Pane Behavior" : advancedFont ? "Advanced Font Settings"
            : agentCommands ? "Agent Commands" : (activity?.label ?? page.title)
    }
    var identity: String {
        search
            ? "search"
            : page.id + "/"
                + (paneBehavior ? "pane-behavior" : advancedFont ? "advanced-font"
                    : agentCommands ? "agent-commands" : (activity?.rawValue ?? "root"))
    }
}

/// Navigation is UI state only. Settings retain their existing model bindings
/// and persisted contracts; visiting/searching a page never changes a setting.
/// The history, the query and Back/Forward are FugueSettingsUI's `SettingsNavigator`.
final class SettingsNavigation: SettingsNavigator<SettingsDestination> {
    /// Recordable shortcut actions (id, title), listed after the settings
    /// ("Shortcuts › Shortcuts", "Record, remove, or reset the keys bound to …").
    var shortcutActions: [(id: String, title: String)] = []
    /// Pages the sidebar lists while searching: those with results, in sidebar order.
    var resultPages: Set<SettingsPage> { Set(results.map(\.page)) }
    var page: SettingsPage { route.page }
    var title: String { route.title }
    var results: [SettingsSearchEntry] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }
        // Matches the interface language and English alike (see `Localization.searchable`).
        let l10n = Localization.shared
        func text(_ entry: SettingsSearchEntry) -> String {
            [entry.title, entry.page.title, entry.section ?? "", entry.detail, entry.keywords].map {
                l10n.searchable($0)
            }.joined(separator: " ")
        }
        let matches = SettingsSearchEntry.all.filter { entry in
            let haystack = text(entry)
            return words.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }
        // Settings whose title holds every word come first, then the rest, each in catalog order.
        let titled = matches.filter { entry in
            let title = l10n.searchable(entry.title)
            return words.allSatisfy { title.localizedCaseInsensitiveContains($0) }
        }
        let shortcuts = shortcutActions.filter { action in
            let title = l10n.searchable(action.title)
            return words.allSatisfy { title.localizedCaseInsensitiveContains($0) }
        }.map { action in
            SettingsSearchEntry(
                id: "shortcut-" + action.id, target: "shortcuts", title: action.title, page: .shortcuts,
                section: "Shortcuts",
                detail: L(format: "Record, remove, or reset the keys bound to %@.", L(action.title)), keywords: "")
        }
        return titled + matches.filter { entry in !titled.contains { $0.id == entry.id } } + shortcuts
    }
    func select(_ page: SettingsPage, target: String? = nil) {
        select(SettingsDestination(page: page), target: target)
    }
    func selectPaneBehavior(target: String? = nil) {
        select(SettingsDestination(page: .interface, paneBehavior: true), target: target)
    }
    func selectAdvancedFont(target: String? = nil) {
        select(SettingsDestination(page: .terminal, advancedFont: true), target: target)
    }
    func selectAgentCommands(target: String? = nil) {
        select(SettingsDestination(page: .integrations, agentCommands: true), target: target)
    }
    func selectActivity(_ state: ProgramActivityState) {
        select(SettingsDestination(page: .notifications, activity: state), target: nil)
    }
    /// Opens a page from outside Settings (menus, the palette, URLs): ends any search first.
    func open(_ page: SettingsPage) {
        query = ""
        select(page)
    }
    /// The setting that stands for the Agent Commands page where one is asked for by page and
    /// setting (`pendingSettingsTarget`).
    static let agentCommandsTarget = "agent-commands"
    func openAgentCommands() {
        query = ""
        selectAgentCommands()
    }
    func openActivity(_ state: ProgramActivityState) {
        query = ""
        selectActivity(state)
    }
    private func select(_ destination: SettingsDestination, target: String?) {
        open(destination, target: target)
    }
}
