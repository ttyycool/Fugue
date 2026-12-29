import Foundation

extension ServerSettingsStrings {
    /// Catching up after an update (a stale server, a replaced bundle) and the prompt that moves
    /// a copy opened from the disk image into Applications. None of these are in the Terminal's
    /// Settings.
    static let zhHansInstall: [String: String] = [
        "Update the Fugue Server?": "确定要更新 Fugue Server 吗？",
        "Update Server": "更新 Server",
        "Update Server…": "更新 Server…",
        "The server restarts to finish the update. Fugue reopens your terminal sessions afterwards.": "Server 需要重启才能完成更新。重启后 Fugue 会重新打开你的终端会话。",
        "The server restarts to finish the update. The terminal sessions hosted on it will be closed.": "Server 需要重启才能完成更新，托管在其上的终端会话将被关闭。",
        "Server update waiting: build %@ → %@": "Server 更新待生效：构建 %@ → %@",
        "Server update waiting: build %@": "Server 更新待生效：构建 %@",
        "A server update is waiting": "有 Server 更新待生效",
        "Server runs from another install: %@": "当前 Server 来自另一个安装：%@",
        "Fugue Server did not stop.": "Fugue Server 未能停止。",
        "Fugue Server did not start again.": "Fugue Server 未能重新启动。",
        "This install carries no Fugue Server.": "此安装中没有 Fugue Server。",
        "Fugue Server could not restart without closing its terminals.": "Fugue Server 无法在保留终端的情况下重启。",
        "Restarting the server instead keeps them running.": "改为重启 Server 则可让它们继续运行。",

        // Terminals whose PTY holder is outdated and cannot hand its program over.
        "Restart Outdated Terminals (%d)…": "重启过时的终端（%d 个）…",
        "Restart Outdated Terminals?": "确定要重启过时的终端吗？",
        "%d terminals run in an older terminal holder that cannot hand its program over to a new one.": "%d 个终端运行在较旧的终端守护进程中，无法把程序移交给新的守护进程。",
        "Restarting them ends the programs running in them. Agent conversations reopen in the same tabs, and the scrollback is lost.": "重启会结束这些终端中正在运行的程序。智能体对话会在原标签页中重新打开，滚动记录将丢失。",
        "Restart Terminals": "重启终端",

        // Moving a copy opened from the disk image to Applications.
        "%1$@ %2$@": "%1$@%2$@",
        "%@ was opened from where it was downloaded, and macOS runs it from a temporary read-only copy.": "%@ 是从下载位置直接打开的，macOS 正在一个临时的只读副本中运行它。",
        "%@ was opened from its disk image.": "%@ 是从磁盘映像中直接打开的。",
        "It has to be in an Applications folder to keep its terminals running and to update itself. %@ and Fugue Agents will be copied to %@ and opened from there.": "它需要放在“应用程序”文件夹中，才能让终端持续运行并自动更新。%@ 和 Fugue Agents 将被拷贝到 %@，并从那里打开。",
        "This replaces the %@ that is there now (build %@).": "这会替换那里现有的 %@（构建 %@）。",
        "This replaces the %@ that is there now.": "这会替换那里现有的 %@。",
        "Move %@ to Applications?": "要将 %@ 移到“应用程序”文件夹吗？",
        "Move to Applications and Open": "移到“应用程序”并打开",
        "%@ is already installed and running": "%@ 已安装并正在运行",
        "The %@ in %@ is running, so it was not replaced. To update it, use Check for Updates in %@.": "%2$@ 中的 %1$@ 正在运行，因此没有替换它。要更新它，请在 %3$@ 中使用“检查更新”。",
        "A newer %@ is already installed": "已安装更新版本的 %@",
        "The %@ in %@ is newer than this one and stays as it is.": "%2$@ 中的 %1$@ 比这一份更新，将保持不变。",
        "Open %@": "打开 %@",
        "%@ cannot be moved to Applications": "无法将 %@ 移到“应用程序”文件夹",
        "Another app is in the way at %@. Move it away, then open %@ again.": "%@ 处已有另一个应用。请将它移走，然后重新打开 %@。",
        "Neither Applications folder can be written. Drag %@ into Applications in Finder, then open it there.": "两个“应用程序”文件夹都无法写入。请在访达中将 %@ 拖入“应用程序”文件夹，然后从那里打开。",
        "%@ cannot run from here": "%@ 无法从这里运行",
        "Fugue Agents comes with Fugue. Drag Fugue into Applications in Finder, then open Fugue Agents there.": "Fugue Agents 随 Fugue 一起安装。请在访达中将 Fugue 拖入“应用程序”文件夹，然后从那里打开 Fugue Agents。",
        "%@ could not be moved to Applications": "未能将 %@ 移到“应用程序”文件夹",
    ]
}
