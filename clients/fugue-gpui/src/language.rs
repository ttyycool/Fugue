//! Share the English source keys and Simplified Chinese catalog with AppKit.
use serde::{Deserialize, Serialize};
use std::{borrow::Cow, collections::HashMap, sync::LazyLock};

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Language {
    #[default]
    System,
    English,
    SimplifiedChinese,
}

// Quoted phrases in the shared .strings file contain escaped quotation marks.
// Look them up by the text presented to the user, retaining borrowed literals otherwise.
fn catalog_text(text: &'static str) -> Cow<'static, str> {
    if text.contains("\\\"") {
        Cow::Owned(text.replace("\\\"", "\""))
    } else {
        Cow::Borrowed(text)
    }
}

static CHINESE: LazyLock<HashMap<Cow<'static, str>, Cow<'static, str>>> = LazyLock::new(|| {
    // Each UI label in the shared catalog is a single quoted key/value pair.
    include_str!("../../../Sources/Fugue/Localization/zh-Hans.lproj/Localizable.strings")
        .lines()
        .filter_map(|line| {
            line.trim()
                .strip_prefix('"')?
                .strip_suffix("\";")?
                .split_once("\" = \"")
        })
        .chain(include_str!("../../../Sources/FugueServerSettingsKit/Localization/ServerSettingsStrings+AgentCommands.swift")
            .lines().filter_map(|line|line.trim().trim_end_matches(',').strip_prefix('"')?.strip_suffix('"')?.split_once("\": \"")))
        .chain(include_str!("../../../Sources/FugueServerSettingsKit/Localization/ServerSettingsStrings+Permissions.swift")
            .lines().filter_map(|line|line.trim().trim_end_matches(',').strip_prefix('"')?.strip_suffix('"')?.split_once("\": \"")))
        .chain([
            include_str!("../../../Sources/FugueServerSettingsKit/Localization/ServerSettingsStrings+Install.swift"),
            include_str!("../../../Sources/FugueServerSettingsKit/Localization/ServerSettingsStrings+Look.swift"),
            include_str!("../../../Sources/FugueServerSettingsKit/Localization/ServerSettingsStrings+Terminal.swift"),
            include_str!("../../../Sources/FugueServerSettingsKit/Localization/ServerSettingsStrings+Parity.swift"),
            include_str!("../../../Sources/FugueServerSettingsKit/Localization/ServerSettingsStrings.swift"),
        ].into_iter().flat_map(str::lines).filter_map(|line| {
            let pair = line.trim().trim_end_matches(',').strip_prefix('"')?.strip_suffix('"')?.split_once("\": \"")?;
            matches!(pair.0, "Update the Fugue Server?"
                | "The server restarts to finish the update. The terminal sessions hosted on it will be closed."
                | "Registration failed." | "Feishu request failed" | "Default agent" | "Allow control from Feishu" | "Owner" | "Not paired yet" | "Forget"
                | "The agent the launcher card picks first when you start a session from Feishu (/new)."
                | "Messages from you and granted collaborators start agents and type into terminals."
                | "Set when you first message the bot. Only the owner and granted collaborators can control agents from Feishu."
                | "Server" | "Network" | "Web port" | "Listening on" | "Access token"
                | "Fugue Server Settings" | "Allow LAN access" | "Status" | "Running"
                | "Terminals" | "Log" | "Settings file" | "Copy Token" | "Apply" | "Revert" | "Copied"
                | "How other machines and the relay list this server."
                | "Fugue Server listens on every network interface, so phones and other machines on this network can connect. Its token still guards it."
                | "The server's state, version, uptime, terminals, log and settings file."
                | "The port browsers, phones and other Fugue apps connect to."
                | "Let devices on this network reach the server."
                | "The name other machines see for this server."
                | "The token other machines need to control this server."
                | "Edit Scheduled Task" | "New Scheduled Task" | "Task & Execution"
                | "Task name" | "Delivery Mode" | "Launch Agent Session" | "Reminder Card Only"
                | "Schedule" | "Delivery Target & Title" | "Prompt or reminder message" | "Precondition"
                | "Enable precondition script" | "Runs only when script output is exactly 1; any other output skips silently."
                | "Runtime Options" | "Send a Feishu alert card when a recurring trigger misses its catch-up window."
                | "Silent execution" | "Do not post startup cards; only post when the agent calls fugue feishu send."
                | "Idle Tab Close (h)" | "Leave blank for default; 0 disables auto-close" | "Create Task"
                | "Optional" | "Prompt" | "Name" | "Model" | "Working Directory" | "Effort" | "Time Zone"
                | "Title Template" | "Trigger" | "Target" | "Inherit Default" | "Direct Message" | "Dedicated Group"
                | "One-shot" | "Interval" | "Work Calendar" | "No calendar" | "China" | "Workday" | "Rest day" | "Schedule Run History"
                | "Started" | "Completed" | "Run Failed" | "Timed Out" | "Interrupted" | "Skipped (Calendar)"
                | "Skipped (Overlap)" | "Skipped (Precondition)" | "Missed" | "Manual" | "Scheduled"
                | "Completed at %@" | "Calendar Expired" | "Silent" | "None" | "Never" | "Inherit Default (%@)"
                | "Consecutive failures: %d" | "Runs %d · Done %d · Skipped %d · Failed %d · Missed %d"
                | "China Statutory Work Calendar" | "%@: Workday (%@)" | "%@: Rest day (%@)"
                | "%@: Calendar error (%@)" | "%@: Manual run (calendar bypassed)" | "Untitled Task"
                | "No scheduled task runs recorded yet." | "Enabled" | "Paused" | "Every %d min"
                | "Next title preview: %@"
                | "Leave blank to use default (%@)"
                | "Default (%@h)"
                | "Schedule name cannot be empty."
                | "Schedule prompt cannot be empty."
                | "Interval must be a positive integer number of minutes."
                | "One-shot time must be a valid date and time (for example 2026-12-15 09:00 or ISO 8601)."
                | "Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore)."
                | "Group target chat ID must start with oc_: %@"
                | "Precondition script cannot be empty."
                | "Tab idle close hours must be a non-negative number (0 disables auto-close)."
                | "Schedule Defaults"
                | "Used by every task that does not set its own."
                | "Default Target"
                | "Default Title Template"
                | "Default Time Zone"
                | "Max Run (h)"
                | "Failure Alert"
                | "Dedicated Workspace"
                | "Workspace Name"
                | "Scheduled Tasks"
                | "Auto-update China Work Calendar"
                | "Check Now"
                | "Coverage through %@ · Last check: %@ (%@)"
                | "Reading Fugue Server's settings…" | "Cannot reach Fugue Server"
                | "Fugue Server closed the connection"
                | "Remove %@?"
                | "Saved; type to replace"
                | "This Fugue Server does not install agent integrations. Update it to manage them here."
                | "This Fugue Server does not run scheduled tasks. Update it to manage them here."
                | "This Fugue Server does not keep a remote host list. Update it to share hosts between Fugue and Fugue Agents."
                | "Fugue and Fugue Agents stop showing its sessions. The sessions keep running on that host."
                | "Up to date"
                | "Updated"
                | "Not published yet"
                | "Check failed"
                | "Validation failed"
                | "Disabled"
                | "Never checked"
                | "Refresh Groups"
                | "No available groups"
                | "Not found in discovered groups" | "Group: %@"
                | "Workspace name cannot contain control characters."
                | "Workspace name must be at most %d characters."
                | "System (%@)"
                | "Preview: %@"
                | "Morning Brief"
                | "Default IANA time zone for new cron tasks and interval/one-shot runtime (leave blank for system time zone)."
                | "Hours to keep a completed scheduler tab open while idle (0 disables auto-close)."
                | "Maximum runtime in hours before a scheduled run is marked timed out."
                | "Consecutive failures before sending an alert to the task's target chat (>= 1)."
                | "Run scheduled agent tabs inside a dedicated Fugue workspace session without stealing focus."
                | "Session name for the dedicated scheduler workspace (leave blank for default, up to 60 characters).").then_some(pair)
        }))
        .chain([
            ("General", "通用"),
            ("Composer", "输入框"),
            ("Send Message", "发送消息"),
            ("Enter", "回车 (Enter)"),
            ("Choose Enter or Ctrl+Enter to send a message. With Ctrl+Enter selected, Enter inserts a new line.", "选择发送消息的快捷键（回车或 Ctrl+Enter），选 Ctrl+Enter 时单按回车换行。"),
            ("System Permissions","系统权限"),
            ("LAN access is fixed by the server’s startup options. Connect to a relay above to reach this PC.","局域网访问由服务端启动参数指定。可通过上方的中继连接到本机。"),
            ("Enabling LAN access…","正在启用局域网访问…"),
            ("Could not save LAN access. Try again.","无法保存局域网访问设置，请重试。"),
            ("Fugue Server could not listen on the requested address. Check the web port in Server settings.","Fugue 服务器无法监听指定地址。请在“服务器”设置中检查网页端口。"),
            ("LAN access was saved, but the listener could not be confirmed. Check Server settings.","已保存局域网访问设置，但无法确认监听状态。请检查“服务器”设置。"),
            ("Server offline","服务端离线"),
            ("Session unavailable","会话不可用"),
            ("Restore Session","恢复会话"),
            ("Restoring session…","正在恢复会话…"),
            ("Could not restore session","无法恢复会话"),
            ("Open new shells in the original folders and layout.","按原目录和布局打开新的终端。"),
            ("Status unavailable","状态不可用"),
            ("The local Fugue Server is offline.","本机 Fugue 服务端已离线。"),
            ("Access to the local Fugue Server was denied.","本机 Fugue 服务端拒绝了访问。"),
            ("Fugue Server is busy. Try again in a moment.","Fugue 服务端正忙，请稍后重试。"),
            ("Fugue Server did not respond in time.","等待 Fugue 服务端响应超时。"),
            ("Could not read the local Fugue Server's status.","无法读取本机 Fugue 服务端的运行状态。"),
            ("This server does not report its permissions yet.","此服务端尚不支持报告权限状态。"),
            ("The permission request failed.","权限请求失败。"),
            ("Programs in Fugue terminals get these permissions from Fugue Server.","Fugue 终端中的程序从 Fugue Server 获得这些权限。"),
            ("Reaching the host over SSH…","正在通过 SSH 连接主机…"),
            ("Connecting to Fugue Server…","正在连接 Fugue Server…"),
            ("Connection lost", "连接已中断"),
            ("Access token missing or rejected (401).", "未提供访问令牌或令牌被拒绝（401）。"),
            ("Access denied by the server (403).", "服务器拒绝访问（403）。"),
            ("Server path not found (404). Check the address.", "找不到服务路径（404），请检查地址。"),
            ("Gateway cannot reach the server.", "网关无法连接到服务器。"),
            ("Connection refused. Check the port and LAN access.", "连接被拒绝，请检查端口和局域网访问设置。"),
            ("The server did not respond in time.", "服务器响应超时。"),
            ("The host name could not be resolved.", "无法解析主机名。"),
            ("The network or host is unreachable.", "无法访问网络或主机。"),
            ("Secure connection failed. Check HTTPS and the certificate.", "安全连接失败，请检查 HTTPS 和证书。"),
            ("WebSocket handshake failed. Check the server address.", "WebSocket 握手失败，请检查服务器地址。"),
            ("The server closed the connection.", "服务器已关闭连接。"),
            ("The server returned an incompatible session list.", "服务器返回的会话列表格式不兼容。"),
            ("SSH connection failed. Check the host and SSH settings.", "SSH 连接失败，请检查主机和 SSH 设置。"),
            ("Could not connect. Check the address and access token.", "连接失败，请检查地址和访问令牌。"),
            ("This host changed while you were editing it. Reopen the editor to try again.", "编辑期间主机信息已更新，请重新打开编辑器再试。"),
            ("Ready (this PC only)", "就绪（仅本机）"),
            ("No relay: the link works on this PC or its network only.", "未配置转发：此链接只能在本机或所在网络中打开。"),
            ("Insert Path types the path of a file or folder at the cursor. Recently used paths are shared by every window on this PC.", "插入路径会在光标处输入文件或文件夹的路径。这台电脑上的所有窗口共享最近使用的路径。"),
            ("List the paths you chose most recently first, shared by every window on this PC.", "优先列出最近选择的路径。这台电脑上的所有窗口共享这份列表。"),
            ("Loading paths…", "正在载入路径…"),
            ("Cannot read this folder on the remote host.", "无法读取远程主机上的此文件夹。"),
            ("Could not open the remote folder.", "无法打开远程文件夹。"),
            ("No matching paths", "没有匹配的路径"),
            ("Could not insert this path.", "无法插入此路径。"),
            ("↑↓ navigate · Tab complete · Enter insert · Ctrl+⌫ remove", "↑↓ 导航 · Tab 补全 · Enter 插入 · Ctrl+⌫ 移除"),
            ("Recently used path. Press Ctrl+Backspace to remove from recents.", "最近使用的路径。按 Ctrl+Backspace 从列表中移除。"),
            ("Executable and arguments. Use quotes to group arguments. Applies to new terminals on this PC. New tabs and splits use the source terminal's working directory when available. Otherwise, they use your home folder.", "输入可执行文件和参数。用引号将含空格的参数括起来。此设置适用于这台电脑上新开的终端。新标签页和分屏会沿用原终端的工作目录，无法获取时使用主文件夹。"),
            ("Could not start terminal.", "无法启动终端。"),
            ("Could not open a terminal in Fugue Server. Check the server in Diagnostics.", "无法在 Fugue Server 中打开终端。请在诊断中检查服务状态。"),
            ("Automatic sends Alt on U.S. layouts and types special keys elsewhere. Applies to all terminals on this PC.", "自动模式在美式键盘布局下发送 Alt，其他布局下输入特殊字符。适用于这台电脑上的所有终端。"),
            ("Web and mail links open directly. Other supported links launch their registered app. Any program in a terminal can print a link.", "网页和邮件链接可直接打开。其他受支持的链接会启动关联的应用。终端中的任何程序都可以输出链接。"),
            ("Could not create session.", "无法创建会话。"),
            ("Show in File Explorer", "在文件资源管理器中显示"),
            ("Could not paste into this terminal.", "无法粘贴到此终端。"),
            ("Binary", "可执行文件"),
            ("CLI Socket", "命令行管道"),
            ("Calculating…", "计算中…"),
            ("Endpoint", "端点"),
            ("Fugue Binary", "Fugue 程序"),
            ("Fugue Server", "Fugue 服务端"),
            ("GPU counters unavailable", "GPU 性能计数器不可用"),
            ("Included with Fugue for Windows", "随 Windows 版 Fugue 提供"),
            ("Installation", "安装信息"),
            ("Last 120 Seconds", "最近 120 秒"),
            ("Mobile Web", "移动网页版"),
            ("Other Processes", "其他进程"),
            ("Phone Pairing", "手机配对"),
            ("%d bound", "已绑定 %d 个"),
            ("Startup options limit Fugue Server to this PC. Set up a relay in Settings › Remote Hosts to pair a phone.", "启动参数将 Fugue Server 限制为仅本机访问。请在设置 › 远程主机中配置中继来配对手机。"),
            ("Process ID", "进程 ID"),
            ("Could not open Fugue Help.", "无法打开 Fugue 帮助。"),
            ("Checking active terminals…", "正在检查活跃终端…"),
            ("Sampling…", "正在采样…"),
            ("Server", "服务端"),
            ("Server Logs", "服务端日志"),
            ("Settings Folder", "设置文件夹"),
            ("State Directory", "状态目录"),
            ("Stopping Fugue Server…", "正在停止 Fugue 服务端…"),
            ("Total", "合计"),
            ("Uptime", "运行时间"),
            ("Windows reports the busiest GPU engine per process. Desktop Window Manager (DWM) composites all windows.", "Windows 按每个进程最繁忙的 GPU 引擎统计用量。桌面窗口管理器（DWM）负责合成所有窗口。"),
            ("Includes version, memory, tool readiness and recent log locations. Messages, credentials and user paths are omitted.", "包含版本、内存、工具可用性及近期日志的代码位置。已移除消息正文、凭据和用户路径。"),
            ("Cached terminal renderer", "缓存终端渲染器"),
            ("Reuse shaped glyphs when redrawing the terminal grid.", "重绘终端网格时复用已排版的字形。"),
            ("Fugue tools", "Fugue 工具"),
            ("Checks the CLI and server beside this installation.", "检查此安装目录中的命令行工具和服务器。"),
            ("Copy endpoint", "复制端点"),
            ("Taskbar and system tray", "任务栏和系统托盘"),
            ("Taskbar only", "仅任务栏"),
            ("System tray only", "仅系统托盘"),
            ("Show Fugue’s icon in the taskbar, system tray, or both when all windows are closed.", "所有窗口关闭时，在任务栏、系统托盘或两处显示 Fugue 图标。"),
            ("Set %@ to %@","将%@设为%@"),
            ("Open link in %@?","在 %@ 中打开链接？"),
            ("This PC","本机"),
            ("Filter Hosts","筛选主机"),
            ("Filter","筛选"),
            ("Clear filter","清除筛选"),
            ("All Hosts","所有主机"),
            ("Online Hosts","在线主机"),
            ("Offline","离线"),
            ("New Session on Host","在主机上新建会话"),
            ("Create a session on This PC","在本机上新建会话"),
            ("Type the address, ssh:// login, or socket path","输入地址、ssh:// 登录信息或套接字路径"),
            ("The tab could not be moved.","无法移动标签页。"),
            ("Could not create a remote session.","无法新建远程会话。"),
            ("Could not refresh sessions.","无法刷新会话。"),
            ("Use Ctrl, Alt or Win with a key.", "请同时按下 Ctrl、Alt 或 Win 键和其他键。"),
            ("You can record up to 16 shortcuts for one action.", "每个操作最多可录制 16 个快捷键。"),
            ("This shortcut is reserved by Windows.", "该快捷键由 Windows 保留。"),
            ("That shortcut is unavailable. Try another combination.", "该快捷键不可用，请尝试其他组合。"),
            ("Press shortcut…", "请按快捷键…"),
            ("Reset all shortcuts to their defaults?", "要将所有快捷键恢复为默认值吗？"),
            ("Animations", "动画"),
            ("Toggle Pane Headers", "切换窗格标题栏"),
            ("No Activity", "暂无活动"),
            ("Empty Pane", "空白窗格"),
            ("Computer name","计算机名称"),
            ("Can control this PC", "可控制这台电脑"),
            ("Allow this host to control this PC's terminals", "允许该主机控制这台电脑的终端"),
            ("On that machine, fugue --host can list, read and type into this PC's terminals through Fugue Agents.", "该主机上的 fugue --host 可通过 Fugue Agents 列出、读取这台电脑的终端并向其中输入内容。"),
            ("Changes are saved locally on this PC.","更改将保存在这台电脑上。"),
            ("Fugue connects to the address and saves it on this PC.","Fugue 将连接到此地址并将它保存在这台电脑上。"),
            ("Choose Image…","选取图片…"),
            ("Could not save the remote host.","无法保存远程主机。"),
            ("Could not load shared remote hosts.","无法加载共享远程主机。"),
            ("Could not sync remote hosts with Fugue Server.","无法与 Fugue 服务器同步远程主机。"),
            ("Enter a valid HTTP, HTTPS, or SSH host address.","请输入有效的 HTTP、HTTPS 或 SSH 主机地址。"),
            ("Enter host:port, an HTTP or HTTPS URL, or an ssh:// login.","请输入主机名和端口（host:port）、HTTP 或 HTTPS 网址，或 ssh:// 登录地址。"),
            ("Enter an HTTP, HTTPS, or SSH host address.","请输入 HTTP、HTTPS 或 SSH 主机地址。"),
            ("Host address cannot contain spaces.","主机地址不能包含空格。"),
            ("Enter a valid SSH address, such as ssh://user@host.","请输入有效的 SSH 地址，例如 ssh://user@host。"),
            ("Enter a valid HTTP or HTTPS address, such as http://10.0.0.5:17777.","请输入有效的 HTTP 或 HTTPS 地址，例如 http://10.0.0.5:17777。"),
            ("Invalid relay tunnel identifier.","转发服务器的隧道标识无效。"),
            ("Missing host name in URL.","网址中缺少主机名。"),
            ("No QR code found in that image.","这张图片中没有找到二维码。"),
            ("The QR code does not hold a Fugue address.","二维码没有包含有效的 Fugue 地址。"),
            ("Hide","隐藏"),
            ("Bearer token","访问令牌"),
            ("Import QR Code","导入二维码"),
            ("Name (Optional)","名称（可选）"),
            ("Display name in sidebar","侧边栏中显示的名称"),
            ("Optional Bearer token (auto-filled from ?token= URL)","可选的访问令牌（可从带 ?token= 的链接自动填入）"),
            ("No Fugue pairing code was found in this image.","未在图片中找到 Fugue 配对二维码。"),
            ("Paste Image","粘贴图片"),
            ("Route","连接方式"),
            ("Saving…","正在保存…"),
            ("That address is already in use.","此地址已被使用。"),
            ("the relay certificate could not be verified.","无法验证转发服务器的证书。"),
            ("the relay host name could not be resolved.","无法解析转发服务器的主机名。"),
            ("the relay did not respond in time.","转发服务器响应超时。"),
            ("the relay refused to register this machine.","转发服务器拒绝注册这台电脑。"),
            ("the relay closed the connection before registration finished.","注册完成前，转发服务器已关闭连接。"),
            ("Connect to This PC","连接到这台电脑"),
            ("Show this PC's pairing link and QR code, and copy its token, so another machine can connect.","显示这台电脑的配对链接和二维码，复制令牌供其他设备连接。"),
            ("Register this PC with a relay so other devices can connect. Feishu terminal links use the same relay.","将这台电脑注册到转发服务器，让其他设备可以连接。飞书终端链接也使用这台转发服务器。"),
            ("This PC's Fugue Server registers with one relay. Other machines on it can then find and reach this PC from anywhere, with its token.","这台电脑上的 Fugue 服务器会注册到一个转发服务器。同一转发服务器上的其他设备可以发现这台电脑，并使用它的令牌从任意位置连接。"),
            ("This PC’s name on the relay","此电脑在转发服务器上的名称"),
            ("No remote hosts added yet. Click \"Add Remote Host…\" to connect to a Linux, macOS, or Windows Fugue Server over SSH, Relay, or HTTP.","尚未添加远程主机。点击“添加远程主机…”即可通过 SSH、转发服务器或 HTTP 连接到 Linux、macOS 或 Windows 上的 Fugue Server。"),
            ("Could not load machines on the relay.","无法加载转发服务器上的设备。"),
            ("Connecting asks for the machine’s own token. It is never filled in from this list.","连接时需要输入目标设备自己的令牌，列表不会自动填入。"),
            ("Other Fugue Servers","其他 Fugue 服务器"),
            ("No other Fugue Server is on this relay yet.","此转发服务器上还没有其他 Fugue 服务器。"),
            ("Fields set at server startup are locked until the server restarts.","服务器启动时指定的字段已锁定，重启服务器后才能更改。"),
            ("On another machine, open Settings › Remote Hosts › Add Remote Host and import this QR code or paste the link. It contains this PC’s token. Share it only with machines you trust.","在另一台设备上打开“设置 › 远程主机 › 添加远程主机”，导入此二维码或粘贴链接。链接含有这台电脑的令牌，请仅与可信设备分享。"),
            ("LAN access is on, but this PC has no network address. Join a network or connect to a relay above.","已启用局域网访问，但这台电脑没有网络地址。请加入网络或连接上方的转发服务器。"),
            ("Other machines cannot reach this PC. Fugue Server listens on 127.0.0.1 only. Connect to a relay above, or allow LAN access.","其他设备无法访问这台电脑。Fugue 服务器仅监听 127.0.0.1。请连接上方的转发服务器，或允许局域网访问。"),
            ("Remove this host?","移除这台主机？"),
            ("Ports are 1 to 65535.","端口号范围为 1 到 65535。"),
            ("Use host:port or http(s)://host[:port].","请使用 host:port 或 http(s)://host[:port]。"),
            ("The relay refused the access token.","转发服务器拒绝了访问令牌。"),
            ("Cannot connect to the relay at this address and port.","无法连接到此地址和端口上的转发服务器。"),
            ("Remove", "移除"),
            ("Cursor Style", "光标样式"),
            (
                "Choose a preset or enter 0–2000 ms",
                "选取预设或输入 0–2000 毫秒",
            ),
            ("Navigate", "导航"),
            ("Could not connect the bot. Check App ID and App Secret.", "无法连接机器人，请检查 App ID 和 App Secret。"),
            ("Bot connected! Send a direct message to it in Feishu, then confirm the pairing request on this PC.", "机器人已连接！请在飞书私聊给它发一条消息，然后在这台电脑上确认配对请求。"),
            ("Back", "后退"),
            ("Forward", "前进"),
            ("Close Pane / Tab", "关闭窗格 / 标签页"),
            ("Copy / Paste", "拷贝 / 粘贴"),
            ("Settings / Diagnostics", "设置 / 诊断"),
            ("Hold the Alt key to scroll content sideways, such as long lines in a terminal.", "按住 Alt 键可横向滚动内容，例如终端中的长行。"),
            ("When Fugue quits, it saves your windows, sessions, tabs, splits and terminal folders. At the next launch, it reconnects to sessions still running on this PC.","退出时，Fugue 会保存窗口、会话、标签页、分屏和终端目录。下次启动时，它会重新连接这台电脑上仍在运行的会话。"),
            ("If a session has ended, each terminal starts a new shell. Commands, conversations and scrollback are not replayed. Fugue also saves the layout about once a minute so it can reopen it after a crash.","如果会话已结束，每个终端都会启动新的 Shell。命令、对话和回滚历史不会重放。Fugue 还会大约每分钟保存一次布局，以便在意外退出后恢复。"),
            ("Show Fugue","显示 Fugue"),
            ("Fugue Server running","Fugue Server 正在运行"),
            ("Local ConPTY mode","本地 ConPTY 模式"),
            ("Running in Background","正在后台运行"),
            ("Application Menu Bar", "应用菜单栏"),
            ("Fugue Server & Runtime", "Fugue 服务器与运行环境"),
            ("Fugue Diagnostics…", "Fugue 诊断…"),
            ("Apply Key Bindings","应用快捷键"),
            ("Checking…","正在检查…"),
            ("Installing…","正在安装…"),
            ("Runs fugue skill setup for every agent on this PC.","为这台电脑上的每个智能体运行 fugue skill setup。"),
            ("Connect to the local Fugue server to install the skill.","请连接本机 Fugue 服务端以安装技能。"),
            ("Could not install the Fugue skill.","无法安装 Fugue 技能。"),
            ("No valid draft yet","尚无有效的快捷键草稿"),
            ("Invalid keymap JSON","快捷键草稿的 JSON 格式无效"),
            ("No bindings to import","没有可导入的快捷键"),
            ("Unsupported action","不支持此操作"),
            ("Applied","已应用"),
            ("Windows Settings","Windows 设置"),
            ("Could not save theme changes. Check available disk space and file permissions, then try again.", "无法保存主题更改。请检查可用磁盘空间和文件权限，然后重试。"),
            ("Unable to save theme changes", "无法保存主题更改"),
            ("The selected agent can bring over key bindings from terminals like Windows Terminal, Ghostty and WezTerm. Themes, fonts and other settings aren't migrated. Apply the draft on the next page.","所选智能体可从 Windows 终端、Ghostty 和 WezTerm 等终端迁移快捷键。主题、字体和其他设置不会迁移。请在下一页应用草稿。"),
        ])
        .map(|(key, value)| (catalog_text(key), catalog_text(value)))
        .collect()
});

// Foundation treats canonically equivalent text as the same name. Keep
// the user's input intact for display, IME ranges and newly created sessions.
pub(crate) fn search_key(text: &str) -> String {
    icu_normalizer::ComposingNormalizer::new_nfc()
        .normalize(text)
        .to_lowercase()
}

impl Language {
    pub fn is_chinese(self) -> bool {
        match self {
            Self::System => system_chinese(),
            Self::English => false,
            Self::SimplifiedChinese => true,
        }
    }

    pub fn text(self, source: &str) -> &str {
        if self.is_chinese() {
            CHINESE.get(source).map(Cow::as_ref).unwrap_or(source)
        } else {
            source
        }
    }
}

#[cfg(windows)]
fn system_chinese() -> bool {
    // The low ten bits of LANGID are the primary language.
    unsafe { windows_sys::Win32::Globalization::GetUserDefaultUILanguage() & 0x03ff == 4 }
}

#[cfg(not(windows))]
fn system_chinese() -> bool {
    std::env::var("LANG").is_ok_and(|s| s.starts_with("zh"))
}

#[test]
fn server_upgrade_messages_follow_the_shared_catalog() {
    for (source, expected) in [
        ("This Fugue Server does not install agent integrations. Update it to manage them here.",
         "此 Fugue Server 不支持安装智能体集成，请更新后在此管理。"),
        ("This Fugue Server does not run scheduled tasks. Update it to manage them here.",
         "此 Fugue Server 不运行定时任务，请更新后在此管理。"),
    ] {
        assert_eq!(Language::SimplifiedChinese.text(source), expected);
        assert_eq!(Language::English.text(source), source);
    }
}

#[test]
fn mac_catalog_falls_back_to_source_for_unknown_keys() {
    for (option, label) in [("Snappy", "干脆"), ("Natural", "自然"), ("Off", "关闭")] {
        assert_eq!(Language::SimplifiedChinese.text(option), label);
    }
    assert_eq!(
        Language::SimplifiedChinese.text("Split Pane Right"),
        "向右拆分窗格"
    );
    assert_eq!(
        Language::English.text("Split Pane Right"),
        "Split Pane Right"
    );
    assert_eq!(Language::SimplifiedChinese.text("ConPTY"), "ConPTY");
    assert_eq!(
        Language::SimplifiedChinese.text("Reset \"%@\" to Direct Message."),
        "已将「%@」恢复为默认（私聊）。"
    );
}
