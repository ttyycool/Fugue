// Simplified Chinese for "System Permissions" (`ServerPermissionsSection`), worded as the
// Terminal app's "Grant System Permissions" window words the same items. Looked up after
// `zhHans` and `zhHansParity`.
extension ServerSettingsStrings {
    static let zhHansPermissions: [String: String] = [
        "System Permissions": "系统权限",
        "Accessibility": "辅助功能",
        "Screen & System Audio Recording": "屏幕与系统音频录制",
        "Full Disk Access": "完全磁盘访问权限",
        "Automation": "自动化",
        "Lets programs in terminals control other apps, as desktop automation and computer-use agents do.": "允许终端中的程序操作其他 App，桌面自动化和 computer use 类智能体需要它。",
        "Lets programs in terminals capture the screen or the sound your Mac plays.": "允许终端中的程序捕捉屏幕或 Mac 播放的声音。",
        "Lets programs in terminals read protected folders such as Mail and Messages.": "允许终端中的程序读取“邮件”和“信息”等受保护的文件夹。",
        "Lets programs in terminals control other apps with AppleScript. macOS asks the first time a program tries.": "允许终端中的程序通过 AppleScript 控制其他 App。程序第一次尝试时 macOS 会询问。",
        "Granted": "已授权",
        "Not granted": "未授权",
        "Asked when needed": "用到时询问",
        "Not needed": "无需授权",
        "Request…": "请求授权…",
        "Open System Settings": "打开系统设置",
        "Not needed: a %@ server has no such permissions.": "无需授权：%@ 服务端没有这类权限。",
        "This server was started by an older version of %@, so its terminals still use %@'s permissions. Restart Fugue Server to give it its own.": "该服务端由旧版 %@ 启动，它的终端仍在使用 %@ 的权限。重启 Fugue Server 后改用它自己的权限。",
        "Programs in Fugue terminals get these permissions from Fugue Server, whichever app started it. Turn on “%@” in each list; macOS asks for it once.": "Fugue 终端中的程序从 Fugue Server 获得这些权限，无论由哪个 App 启动它。请在每个列表中打开“%@”，macOS 只需授权一次。",
        "Programs in Fugue terminals get these permissions from Fugue Server, whichever app started it. macOS lists them under different apps. Turn on %@.": "Fugue 终端中的程序从 Fugue Server 获得这些权限，无论由哪个 App 启动它。macOS 把它们记在不同的 App 名下，请打开%@。",
        "%@ Listed as “%@” in System Settings.": "%@在系统设置的列表中名为“%@”。",
        // An app and the lists it is in: “Fugue” under Screen Recording, Full Disk Access.
        "“%@” under %@": "%2$@里的“%1$@”",
        "Switched on but still not granted? The entry is from an earlier build of the app: remove it with “−”, then add the app again.": "开关已打开却仍显示未授权？说明这个条目是 App 旧版本留下的：用“−”移除后，重新添加该 App。",
        "These are the permissions on the server's own machine: its prompts and System Settings open there.": "这是服务端所在机器上的权限：授权提示和系统设置会在那台机器上打开。",
        "This server does not report its permissions yet: update and restart Fugue Server. Until then, add the app that started the server to each list.": "该服务端尚不能报告权限：请更新并重启 Fugue Server。在此之前，请把启动服务端的 App 添加到每个列表中。",
        "Show in Finder": "在访达中显示",
        "Granted, takes effect after restarting Fugue Server": "已授权，重启 Fugue Server 后生效",
        "Not in the list? Click “Show in Finder” and drag the app it shows into the list.": "列表里没有？点“在访达中显示”，把显示的 App 拖进列表。",
    ]
}
