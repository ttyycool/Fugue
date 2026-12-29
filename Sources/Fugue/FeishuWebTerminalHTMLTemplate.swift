import Foundation

enum FeishuWebTerminalHTMLTemplate {
    private enum Placeholder: String, CaseIterable {
        case lang = "__LANG__"
        case title = "__TITLE__"
        case favicon = "__FAVICON__"
        case assetBase = "__ASSET_BASE__"
        case sriXtermCSS = "__SRI_XTERM_CSS__"
        case sriXtermJS = "__SRI_XTERM_JS__"
        case sriAddonFit = "__SRI_ADDON_FIT__"
        case sriAddonWebLinks = "__SRI_ADDON_WEB_LINKS__"
        case sriAddonUnicode11 = "__SRI_ADDON_UNICODE11__"
        case sriAddonWebGL = "__SRI_ADDON_WEBGL__"
        case sriAddonCanvas = "__SRI_ADDON_CANVAS__"
        case sriAddonSearch = "__SRI_ADDON_SEARCH__"
        case sriPalette = "__SRI_PALETTE__"
        case sriSounds = "__SRI_SOUNDS__"
        /// The page's preferences: fugue-server keeps them; this page has none (`null`).
        case prefsJSON = "__PREFS_JSON__"
        case mobileMode = "__MOBILE_MODE__"
        case i18nJSON = "__I18N_JSON__"
        case themesJSON = "__THEMES_JSON__"
        case desktopThemeID = "__DESKTOP_THEME_ID__"
        case hasToken = "__HAS_TOKEN__"
        case wsQuery = "__WS_QUERY__"
        case navToken = "__NAV_TOKEN__"
        /// The tree fugue-server starts its pages from; this page asks for its own (`null`).
        case treeJSON = "__TREE_JSON__"

        var staticSRIIntegrity: String? {
            let filename: String
            switch self {
            case .sriXtermCSS: filename = "xterm.min.css"
            case .sriXtermJS: filename = "xterm.min.js"
            case .sriAddonFit: filename = "addon-fit.min.js"
            case .sriAddonWebLinks: filename = "addon-web-links.min.js"
            case .sriAddonUnicode11: filename = "addon-unicode11.min.js"
            case .sriAddonWebGL: filename = "addon-webgl.min.js"
            case .sriAddonCanvas: filename = "addon-canvas.min.js"
            case .sriAddonSearch: filename = "addon-search.min.js"
            case .sriPalette: filename = FeishuWebTerminalAssets.paletteFilename
            case .sriSounds: filename = FeishuWebTerminalAssets.soundsFilename
            default: return nil
            }
            return FeishuWebTerminalAssets.descriptors[filename]?.integrity ?? ""
        }
    }

    private enum TemplateSegment {
        case literal(String)
        case placeholder(Placeholder)
    }

    private static let rawTemplate: String = {
        FeishuWebTerminalAssets.templateHTML() ?? fallbackUnavailableTemplate
    }()

    private static let fallbackUnavailableTemplate = """
    <!DOCTYPE html>
    <html lang="__LANG__">
    <head><meta charset="utf-8"><title>__TITLE__</title></head>
    <body><p>Web Terminal assets unavailable.</p></body>
    </html>
    """

    /// Pre-parsed single-pass template segments so substituted values (such as OSC-controlled
    /// terminal titles containing `__NAV_TOKEN__` or `__WS_QUERY__`) are never re-scanned.
    private static let compiledSegments: [TemplateSegment] = {
        var segments: [TemplateSegment] = []
        var cursor = rawTemplate.startIndex
        while cursor < rawTemplate.endIndex {
            var earliestRange: Range<String.Index>?
            var earliestPlaceholder: Placeholder?
            for placeholder in Placeholder.allCases {
                if let range = rawTemplate.range(of: placeholder.rawValue, range: cursor..<rawTemplate.endIndex) {
                    if earliestRange == nil || range.lowerBound < earliestRange!.lowerBound {
                        earliestRange = range
                        earliestPlaceholder = placeholder
                    }
                }
            }
            guard let matchRange = earliestRange, let placeholder = earliestPlaceholder else {
                segments.append(.literal(String(rawTemplate[cursor...])))
                break
            }
            if cursor < matchRange.lowerBound {
                segments.append(.literal(String(rawTemplate[cursor..<matchRange.lowerBound])))
            }
            if let sri = placeholder.staticSRIIntegrity {
                segments.append(.literal(sri))
            } else {
                segments.append(.placeholder(placeholder))
            }
            cursor = matchRange.upperBound
        }
        return segments
    }()

    static func render(
        title: String,
        hasToken: Bool,
        mobileInputMode: String = "buffer",
        wsQueryOverride: String? = nil,
        navToken: String? = nil,
        permanentWebShell: Bool = false,
        assetBase: String = "/_assets",
        usesChinese: Bool = Localization.shared.usesChinese,
        desktopThemeID: String? = nil,
        manifestURL: String? = nil
    ) -> String {
        let safeTitle = escapeHTML(title)
        let safeMode = (mobileInputMode == "live") ? "live" : "buffer"
        let safeAssetBase = escapeHTML(sanitizedAssetBase(assetBase))
        let wsQueryLiteral = jsStringLiteral(wsQueryOverride)
        let navLiteral = jsStringLiteral(navToken)
        let resolvedDesktopThemeID = (desktopThemeID.flatMap { WorkspaceThemes.theme($0)?.id }) ?? "merino-dark"
        let desktopThemeLiteral = jsStringLiteral(resolvedDesktopThemeID)
        let hasTokenLiteral = hasToken ? "true" : "false"
        let langLiteral = usesChinese ? "zh-CN" : "en"
        let i18nLiteral = i18nJSONLiteral(usesChinese: usesChinese, permanentWebShell: permanentWebShell)
        let themesLiteral = cachedThemesJSON
        let favicon = FeishuWebTerminalIcon.dataURI

        var rendered = String()
        rendered.reserveCapacity(rawTemplate.utf8.count + favicon.utf8.count + safeTitle.utf8.count + i18nLiteral.utf8.count + themesLiteral.utf8.count + 256)
        for segment in compiledSegments {
            switch segment {
            case .literal(let chunk):
                rendered.append(chunk)
            case .placeholder(let token):
                switch token {
                case .lang: rendered.append(langLiteral)
                case .title: rendered.append(safeTitle)
                case .favicon: rendered.append(favicon)
                case .assetBase: rendered.append(safeAssetBase)
                case .mobileMode: rendered.append(safeMode)
                case .i18nJSON: rendered.append(i18nLiteral)
                case .themesJSON: rendered.append(themesLiteral)
                case .desktopThemeID: rendered.append(desktopThemeLiteral)
                case .hasToken: rendered.append(hasTokenLiteral)
                case .wsQuery: rendered.append(wsQueryLiteral)
                case .navToken: rendered.append(navLiteral)
                case .prefsJSON, .treeJSON: rendered.append("null")
                case .sriXtermCSS, .sriXtermJS, .sriAddonFit, .sriAddonWebLinks,
                     .sriAddonUnicode11, .sriAddonWebGL, .sriAddonCanvas, .sriAddonSearch, .sriPalette, .sriSounds:
                    rendered.append(token.staticSRIIntegrity ?? "")
                }
            }
        }
        if let manifestURL, !manifestURL.isEmpty, let headEnd = rendered.range(of: "</head>") {
            let safeManifest = escapeHTML(manifestURL)
            let pwaTags = "<link rel=\"manifest\" href=\"\(safeManifest)\"><meta name=\"apple-mobile-web-app-capable\" content=\"yes\"><meta name=\"apple-mobile-web-app-title\" content=\"Fugue\">"
            rendered.replaceSubrange(headEnd.lowerBound..<headEnd.lowerBound, with: pwaTags)
        }
        return rendered
    }

    /// Pre-serialized compact catalog of all bundled desktop `WorkspaceThemes` so Web Terminal
    /// hydrates the exact selected theme synchronously on first paint with zero extra round-trips.
    private static let cachedThemesJSON: String = {
        guard let data = try? JSONSerialization.data(withJSONObject: themesPayload(), options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return escapeForInlineScript(json)
    }()

    /// The bundled desktop themes as the page's `__THEMES__` catalog: `{id, n, a, c, x, t}` per
    /// theme. fugue-server's Web Shell page gets the same catalog (`webshell.set_appearance`).
    static func themesPayload() -> [[String: Any]] {
        func hex(_ value: UInt32) -> String {
            String(format: "#%06x", value & 0xFFFFFF)
        }
        let darkOrdered = WorkspaceThemes.all.filter { $0.appearance == "dark" }.sorted { lhs, rhs in
            if lhs.id == "merino-dark" { return true }
            if rhs.id == "merino-dark" { return false }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let lightOrdered = WorkspaceThemes.all.filter { $0.appearance == "light" }.sorted { lhs, rhs in
            if lhs.id == "merino-light" { return true }
            if rhs.id == "merino-light" { return false }
            if lhs.id == "lavender-postcard" { return true }
            if rhs.id == "lavender-postcard" { return false }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let ordered = darkOrdered + lightOrdered
        let payload: [[String: Any]] = ordered.map { theme in
            let nc = theme.resolvedRoles
            return [
                "id": theme.id,
                "n": theme.name,
                "a": theme.appearance == "light" ? "l" : "d",
                "c": [
                    hex(nc.background),
                    hex(nc.foreground),
                    hex(nc.cursor),
                    hex(nc.selection),
                    hex(nc.selectionForeground),
                    hex(nc.windowSurface),
                    hex(nc.surface),
                    hex(nc.raisedSurface),
                    hex(nc.inactiveSurface),
                    hex(nc.selectedTabSurface),
                    hex(nc.border),
                    hex(nc.secondary),
                    hex(nc.tertiary),
                    hex(nc.accentSolid),
                    hex(nc.accentOnSolid),
                ],
                "x": theme.ansi.map(hex),
                // The desktop chrome's tab strip roles, for the page's tabs-above toolbar:
                // chrome, tab track, tab divider, tab stroke outer, tab stroke inner.
                "t": [
                    hex(nc.chrome),
                    hex(nc.horizontalTabTrack),
                    hex(nc.horizontalTabDivider),
                    hex(nc.horizontalTabStrokeOuter),
                    hex(nc.horizontalTabStrokeInner),
                ],
            ]
        }
        return payload
    }

    private static func sanitizedAssetBase(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/"), !trimmed.hasPrefix("//") else {
            return "/_assets"
        }
        let stripped = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        let allowed = stripped.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "/" || ch == "-" || ch == "_" || ch == ".")
        }
        return allowed && !stripped.isEmpty ? stripped : "/_assets"
    }

    private static let cachedChineseI18NJSON: String = encodeI18NDictionary(chineseStrings)
    private static let cachedEnglishI18NJSON: String = encodeI18NDictionary(englishStrings)
    private static let cachedChinesePermanentI18NJSON: String =
        encodeI18NDictionary(chineseStrings.merging(chinesePermanentWebShellStrings) { $1 })
    private static let cachedEnglishPermanentI18NJSON: String =
        encodeI18NDictionary(englishStrings.merging(englishPermanentWebShellStrings) { $1 })

    /// A page opened through the permanent Web Shell link points back at that link, not at Feishu,
    /// when its session is rejected (the link was reset or Web Shell was turned off).
    private static let chinesePermanentWebShellStrings: [String: String] = [
        "linkExpired": "Web Shell 链接已重置或已关闭，请重新打开最新的永久链接",
        "msgForbidden": "Web Shell 链接已重置或已关闭，请重新打开最新的永久链接",
    ]
    private static let englishPermanentWebShellStrings: [String: String] = [
        "linkExpired": "Web Shell link was reset or turned off — open the latest permanent link",
        "msgForbidden": "Web Shell link was reset or turned off. Open the latest permanent link.",
    ]

    private static func i18nJSONLiteral(usesChinese: Bool, permanentWebShell: Bool = false) -> String {
        switch (usesChinese, permanentWebShell) {
        case (true, false): return cachedChineseI18NJSON
        case (false, false): return cachedEnglishI18NJSON
        case (true, true): return cachedChinesePermanentI18NJSON
        case (false, true): return cachedEnglishPermanentI18NJSON
        }
    }

    private static func encodeI18NDictionary(_ dict: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return escapeForInlineScript(json)
    }

    private static let chineseStrings: [String: String] = [
        "changeSessionTooltip": "切换会话 (⌘K)",
        "showActivityTooltip": "显示活动 (⌘.)",
        "paletteTooltip": "命令面板 (⇧⌘P)",
        "newTabTooltip": "新建标签页 (⌘T)",
        "addRemoteHostTitle": "添加远程主机",
        "addRemoteHostInApp": "在 Fugue App 的设置 › 远程主机中添加远程主机",
        "thisMac": "此 Mac",
        "hostDisconnected": "未连接",
        "noActivity": "没有活动",
        "hostReconnectInApp": "在 Fugue App 中重新连接此主机",
        "floatPaneTitle": "浮动窗格",
        "paneExited": "Exited {0}",
        "closeOtherPanesConfirm": "关闭此标签页中的其他窗格？",
        "navOpenAria": "切换会话与标签页",
        "navSheetAria": "会话与标签页",
        "readonlyBanner": "只读模式 · 无写入权限",
        "loginBanner": "owner 登录后可操作",
        "toolbarAria": "终端快捷键",
        "toolbarTitle": "⌨快捷键",
        "collapseShortcuts": "收起快捷键",
        "expandShortcuts": "展开快捷键",
        "shortcutsTempCollapsed": "快捷键空间不足，收起键盘后自动展开",
        "mobileInputAria": "手机输入",
        "moveLeft": "左移",
        "moveRight": "右移",
        "moveUp": "上移",
        "moveDown": "下移",
        "backspaceChar": "删除终端字符",
        "switchInputMode": "切换输入模式",
        "modeBuffer": "整句",
        "modeLive": "逐键",
        "commandPlaceholder": "消息或命令…",
        "terminalInputAria": "终端输入",
        "liveHint": "逐键输入 · 点击显示键盘",
        "sendStage": "上屏",
        "sendRun": "发送",
        "sendStageAria": "把文本送上终端，随后按 Enter 执行",
        "sendRunAria": "发送并执行（整句模式下长按：只填入不执行）",
        "modeLiveAria": "逐键：每个按键直接发给程序。点击切换为整句",
        "modeBufferAria": "整句：在框里写好，回车发送并执行。点击切换为逐键",
        "moreKeys": "更多按键",
        "pasteKey": "粘贴",
        "copyKey": "复制",
        "hideKeyboard": "收起键盘",
        "otherTabs": "其他标签页",
        "closePaneShort": "关闭",
        "processExited": "进程已退出（{0}）",
        "confirmPasteLines": "粘贴 {0} 行？程序没有开启括号粘贴，每一行都会单独执行。",
        "newLines": "↓ {0} 行新输出",
        "jumpLatest": "↓ 回到最新",
        "textSheetTitle": "文本",
        "findPlaceholder": "查找",
        "copyAll": "复制全部",
        "copyScreen": "复制屏幕",
        "doneBtn": "完成",
        "findTab": "查找标签页",
        "tabWaiting": "等待中",
        "settingsTitle": "设置",
        "connLost": "连接中断 · 正在重连…",
        "connNotSent": "未连接 · 没有发送，文字留在输入框里",
        "launchTitle": "选择程序新建标签页…",
        "backBtn": "返回",
        "loading": "加载中…",
        "phMore": "更多",
        "phSearch": "搜索",
        "phClear": "清除",
        "phWorking": "工作中",
        "phWaiting": "等你回复",
        "phFailed": "失败",
        "loadFailed": "加载失败",
        "initializing": "初始化…",
        "componentLoadFailed": "终端组件加载失败：",
        "pageError": "终端页面错误：",
        "readonlyToast": "只读模式，无法输入",
        "gridModeOwner": "自适应",
        "gridModeFollow": "跟随桌面",
        "gridModeOwnerTitle": "当前由网页控制终端尺寸，点击切换为跟随桌面端",
        "gridModeFollowTitle": "当前跟随桌面端尺寸，点击接管以适配浏览器宽度",
        "toggleSidebarAria": "展开或收起侧边栏",
        "collapseSidebarTitle": "隐藏侧栏 (⌘/)",
        "expandSidebarTitle": "显示侧栏 (⌘/)",
        "collapseSessionAria": "折叠或展开会话",
        "splitRightTitle": "向右分屏 (⌘D)",
        "splitDownTitle": "向下分屏 (⌘⇧D)",
        "zoomPaneTitle": "放大窗格 (⌘⇧↩)",
        "restorePaneTitle": "还原窗格 (⌘⇧↩)",
        "closePaneTitle": "关闭窗格",
        "closePaneConfirm": "关闭窗格「{0}」？",
        "disconnectedReconnect": "连接已断开 · 点击重连",
        "linkExpired": "链接已失效，请从飞书重新打开",
        "terminalClosed": "终端窗口已关闭",
        "msgGone": "目标已关闭，列表已刷新",
        "msgCreate": "无法新建终端",
        "msgForbidden": "会话已结束（远程控制已关闭、话题已结束或链接过期），请从飞书重新打开网页终端",
        "msgBusy": "Fugue 正忙，请重试",
        "msgLaunch": "不支持的启动方式",
        "msgLast": "不能关闭最后一个标签页或会话",
        "stateWorking": "仍在工作",
        "stateBlocked": "在等你回复",
        "stateUnseen": "有还没看的回复",
        "stateRunning": "正在运行",
        "sessionEndedBar": "会话已结束 · 请从飞书重新打开",
        "actionFailedPrefix": "操作失败：",
        "unknownError": "未知错误",
        "closeTabsCount": "将关闭其中的 {0} 个标签页。",
        "programsStoppedHeader": "以下程序会被结束：",
        "programStateWrap": "（{0}）",
        "endsWebSessionWarn": "当前网页终端就是从这里打开的，关闭后网页会话结束，需要从飞书重新打开。",
        "currentClosedPickTab": "当前终端已关闭 · 选择其他标签页",
        "newTabInSession": "在「{0}」新建标签页",
        "closeSessionNamed": "关闭会话「{0}」",
        "closeSessionTitle": "关闭会话",
        "closeSessionConfirm": "关闭会话「{0}」？",
        "closeBtn": "关闭",
        "closeTabNamed": "关闭标签页「{0}」",
        "closeTabTitle": "关闭标签页",
        "closeTabConfirm": "关闭标签页「{0}」？",
        "panesCount": "{0} 个窗格",
        "newSessionBtn": "＋ 新建会话",
        "newSessionTitle": "新建会话",
        "newSessionTooltip": "新建会话 (⇧⌘N)",
        "newTabBtnTitle": "新建标签页",
        "filterTabsPlaceholder": "筛选",
        "filterTabsTitle": "筛选标签页",
        "clearFilterTitle": "清除筛选",
        "noMatchingTabs": "没有匹配的标签页",
        "themeBtnLabel": "主题",
        "themeBtnTitle": "切换主题",
        "themePickerTitle": "外观主题",
        "themeFollowDesktop": "跟随桌面",
        "themeFilterAll": "全部",
        "themeFilterDark": "深色",
        "themeFilterLight": "浅色",
        "launchSuffix": " · 启动",
        "skipConfirm": "跳过权限确认",
        "cancelBtn": "取消",
        "loadSessionsFailedPrefix": "无法读取会话列表：",
        "workingAria": "工作中",
        "tabActionsAria": "标签页操作",
        "splitPaneRight": "向右分屏",
        "splitPaneDown": "向下分屏",
        // The desktop layout (menus, switcher, find bar, hover card, Activity).
        "dkRenameTab": "重命名标签页…",
        "dkMuteTab": "静音标签页",
        "dkUnmuteTab": "取消静音标签页",
        "dkCopyLink": "复制 Web Shell 链接",
        "dkMoveTabUp": "上移标签页",
        "dkMoveTabDown": "下移标签页",
        "dkMoveTabLeft": "左移标签页",
        "dkMoveTabRight": "右移标签页",
        "dkMoveTabTo": "将标签页移到",
        "dkNewSession": "新建会话",
        "dkClosePane": "关闭窗格",
        "dkCloseTab": "关闭标签页",
        "dkNewTabInSession": "在会话中新建标签页",
        "dkRenameSession": "重命名会话…",
        "dkMoveSessionUp": "上移会话",
        "dkMoveSessionDown": "下移会话",
        "dkCloseSession": "关闭会话",
        "dkNewTab": "新建标签页",
        "dkNewSessionOnHost": "在指定主机新建会话",
        "dkThisMac": "此 Mac",
        "dkOffline": "(离线)",
        "dkAddRemoteHost": "添加远程主机…",
        "dkCustomizeView": "自定义视图",
        "dkChangeTheme": "更改主题…",
        "dkColorScheme": "配色方案",
        "dkAuto": "自动",
        "dkLight": "浅色",
        "dkDark": "深色",
        "dkTabStyle": "标签页样式",
        "dkAbove": "顶部",
        "dkLeftSide": "左侧",
        "dkRightSide": "右侧",
        "dkPaneStyle": "窗格样式",
        "dkComfortable": "宽松",
        "dkCompact": "紧凑",
        "dkInterfaceStyle": "界面样式",
        "dkClassic": "经典",
        "dkGlass": "玻璃",
        "dkTint": "跟随主题着色",
        "dkTabButtons": "标签页按钮",
        "dkActivity": "活动",
        "dkCommandPalette": "命令面板",
        "dkPaneButtons": "窗格按钮",
        "dkSplitRight": "向右拆分",
        "dkSplitDown": "向下拆分",
        "dkSplitLeft": "向左拆分",
        "dkSplitUp": "向上拆分",
        "dkFloatPane": "浮动窗格",
        "dkDockPane": "停靠窗格",
        "dkZoomPane": "放大窗格",
        "dkRestorePane": "还原窗格",
        "dkMinimizeFloating": "最小化浮动窗口",
        "dkChangeSession": "切换会话…",
        "dkRenamePane": "重命名窗格…",
        "dkRelay": "智能体接力…",
        "dkResetTerminal": "重置终端",
        "dkCopy": "拷贝",
        "dkCopyLinkTerm": "拷贝链接",
        "dkPaste": "粘贴",
        "dkFilterOrCreate": "筛选或创建...",
        "dkCreateNamed": "创建“{0}”",
        "dkNewSessionOnHostEllipsis": "在指定主机新建会话…",
        "dkFindPlaceholder": "在回滚记录中查找",
        "dkFindPrevious": "查找上一个",
        "dkFindNext": "查找下一个",
        "dkDone": "已完成",
        "dkNoMatches": "无匹配项",
        "dkMatchOf": "Match {0} of {1}",
        "dkMatches": "{0} matches",
        "dkUnavailable": "不可用",
        "dkBlocked": "等待中",
        "dkFailed": "出错",
        "dkWorking": "运行中",
        "dkDoneGroup": "已完成",
        "dkWaiting": "等待你操作",
        "dkRunning": "运行中",
        "dkNoActivity": "没有进程在报告活动",
        "dkNoMatching": "没有匹配的进程",
        "dkFilter": "筛选",
        "dkNow": "now",
        "dkToDos": "待办",
        "dkAllToDosDone": "全部完成",
        "dkNMore": "还有 {0} 项",
        "dkBrowserNotifications": "浏览器通知",
        "dkShowActivity": "显示活动",
        "dkHideActivity": "隐藏活动",
        "dkChangeSessionTip": "切换会话",
        "dkLinkCopied": "已复制 Web Shell 链接",
        "dkRenameTabTitle": "重命名标签页",
        "dkRenameSessionTitle": "重命名会话",
        "dkRenamePaneTitle": "重命名窗格",
        "dkNewSessionDrop": "新建会话",
        "dkCloseActivityPane": "关闭窗格",
    ]

    private static let englishStrings: [String: String] = [
        "changeSessionTooltip": "Change Session (⌘K)",
        "showActivityTooltip": "Show Activity (⌘.)",
        "paletteTooltip": "Command Palette (⇧⌘P)",
        "newTabTooltip": "New Tab (⌘T)",
        "addRemoteHostTitle": "Add Remote Host",
        "addRemoteHostInApp": "Add remote hosts in the Fugue app: Settings › Remote Hosts",
        "thisMac": "This Mac",
        "hostDisconnected": "Disconnected",
        "noActivity": "No Activity",
        "hostReconnectInApp": "Reconnect this host in the Fugue app",
        "floatPaneTitle": "Float Pane",
        "paneExited": "Exited {0}",
        "closeOtherPanesConfirm": "Close the other panes in this tab?",
        "navOpenAria": "Switch sessions and tabs",
        "navSheetAria": "Sessions & Tabs",
        "readonlyBanner": "Read-only mode · No write permission",
        "loginBanner": "Sign in as owner to interact",
        "toolbarAria": "Terminal shortcuts",
        "toolbarTitle": "⌨ Keys",
        "collapseShortcuts": "Collapse shortcuts",
        "expandShortcuts": "Expand shortcuts",
        "shortcutsTempCollapsed": "Shortcuts collapsed while keyboard is open",
        "mobileInputAria": "Mobile input",
        "moveLeft": "Move left",
        "moveRight": "Move right",
        "moveUp": "Move up",
        "moveDown": "Move down",
        "backspaceChar": "Delete character",
        "switchInputMode": "Switch input mode",
        "modeBuffer": "Compose",
        "modeLive": "Direct",
        "commandPlaceholder": "Message or command…",
        "terminalInputAria": "Terminal input",
        "liveHint": "Direct input · Tap to show keyboard",
        "sendStage": "Insert",
        "sendRun": "Send",
        "sendStageAria": "Insert text into terminal, then press Enter to run",
        "sendRunAria": "Send and run (in Compose, hold to insert without running)",
        "modeLiveAria": "Direct: every key goes straight to the program; tap for Compose",
        "modeBufferAria": "Compose: write in the box, Return sends and runs; tap for Direct",
        "moreKeys": "More keys",
        "pasteKey": "Paste",
        "copyKey": "Copy",
        "hideKeyboard": "Hide keyboard",
        "otherTabs": "Other tabs",
        "closePaneShort": "Close",
        "processExited": "Process exited ({0})",
        "confirmPasteLines": "Paste {0} lines? The program did not turn on bracketed paste, so each line runs on its own.",
        "newLines": "↓ {0} new lines",
        "jumpLatest": "↓ Latest",
        "textSheetTitle": "Text",
        "findPlaceholder": "Find",
        "copyAll": "Copy all",
        "copyScreen": "Copy screen",
        "doneBtn": "Done",
        "findTab": "Find a tab",
        "tabWaiting": "Waiting",
        "settingsTitle": "Settings",
        "connLost": "Connection lost · reconnecting…",
        "connNotSent": "Not connected · nothing sent, your text is kept",
        "launchTitle": "New Tab with…",
        "backBtn": "Back",
        "loading": "Loading…",
        "phMore": "More",
        "phSearch": "Search",
        "phClear": "Clear",
        "phWorking": "Working",
        "phWaiting": "Waiting for you",
        "phFailed": "Failed",
        "loadFailed": "Load failed",
        "initializing": "Initializing…",
        "componentLoadFailed": "Failed to load terminal asset: ",
        "pageError": "Terminal page error: ",
        "readonlyToast": "Read-only mode; input disabled",
        "gridModeOwner": "Auto-fit",
        "gridModeFollow": "Desktop",
        "gridModeOwnerTitle": "Web controls terminal size — click to follow desktop",
        "gridModeFollowTitle": "Following desktop size — click to fit browser width",
        "toggleSidebarAria": "Toggle sidebar",
        "collapseSidebarTitle": "Hide Sidebar (⌘/)",
        "expandSidebarTitle": "Show Sidebar (⌘/)",
        "collapseSessionAria": "Collapse or expand session",
        "splitRightTitle": "Split Right (⌘D)",
        "splitDownTitle": "Split Down (⌘⇧D)",
        "zoomPaneTitle": "Zoom Pane (⌘⇧↩)",
        "restorePaneTitle": "Restore Pane (⌘⇧↩)",
        "closePaneTitle": "Close Pane",
        "closePaneConfirm": "Close pane \"{0}\"?",
        "disconnectedReconnect": "Disconnected · Tap to reconnect",
        "linkExpired": "Link expired — reopen from Feishu",
        "terminalClosed": "Terminal window closed",
        "msgGone": "Target closed; list refreshed",
        "msgCreate": "Unable to create terminal",
        "msgForbidden": "Session ended (remote control disabled, topic closed, or link expired). Reopen Web Terminal from Feishu.",
        "msgBusy": "Fugue is busy, please try again",
        "msgLaunch": "Unsupported launch option",
        "msgLast": "Cannot close the last tab or session",
        "stateWorking": "working",
        "stateBlocked": "waiting for reply",
        "stateUnseen": "unread reply",
        "stateRunning": "running",
        "sessionEndedBar": "Session ended · Reopen from Feishu",
        "actionFailedPrefix": "Action failed: ",
        "unknownError": "Unknown error",
        "closeTabsCount": "This will close {0} tabs inside it.",
        "programsStoppedHeader": "The following programs will be stopped:",
        "programStateWrap": " ({0})",
        "endsWebSessionWarn": "This Web Terminal was opened from here; closing it ends the web session and requires reopening from Feishu.",
        "currentClosedPickTab": "Terminal closed · Pick another tab",
        "newTabInSession": "New tab in \"{0}\"",
        "closeSessionNamed": "Close session \"{0}\"",
        "closeSessionTitle": "Close session",
        "closeSessionConfirm": "Close session \"{0}\"?",
        "closeBtn": "Close",
        "closeTabNamed": "Close tab \"{0}\"",
        "closeTabTitle": "Close tab",
        "closeTabConfirm": "Close tab \"{0}\"?",
        "panesCount": "{0} panes",
        "newSessionBtn": "+ New Session",
        "newSessionTitle": "New Session",
        "newSessionTooltip": "New Session (⇧⌘N)",
        "newTabBtnTitle": "New Tab",
        "filterTabsPlaceholder": "Filter",
        "filterTabsTitle": "Filter tabs",
        "clearFilterTitle": "Clear filter",
        "noMatchingTabs": "No matching tabs",
        "themeBtnLabel": "Theme",
        "themeBtnTitle": "Switch Theme",
        "themePickerTitle": "Themes",
        "themeFollowDesktop": "Follow Desktop",
        "themeFilterAll": "All",
        "themeFilterDark": "Dark",
        "themeFilterLight": "Light",
        "launchSuffix": " · Launch",
        "skipConfirm": "Skip confirmations",
        "cancelBtn": "Cancel",
        "loadSessionsFailedPrefix": "Failed to load sessions: ",
        "workingAria": "Working",
        "tabActionsAria": "Tab actions",
        "splitPaneRight": "Split Right",
        "splitPaneDown": "Split Down",
        // The desktop layout (menus, switcher, find bar, hover card, Activity).
        "dkRenameTab": "Rename Tab…",
        "dkMuteTab": "Mute Tab",
        "dkUnmuteTab": "Unmute Tab",
        "dkCopyLink": "Copy Web Shell Link",
        "dkMoveTabUp": "Move Tab Up",
        "dkMoveTabDown": "Move Tab Down",
        "dkMoveTabLeft": "Move Tab Left",
        "dkMoveTabRight": "Move Tab Right",
        "dkMoveTabTo": "Move Tab to",
        "dkNewSession": "New Session",
        "dkClosePane": "Close Pane",
        "dkCloseTab": "Close Tab",
        "dkNewTabInSession": "New Tab in Session",
        "dkRenameSession": "Rename Session…",
        "dkMoveSessionUp": "Move Session Up",
        "dkMoveSessionDown": "Move Session Down",
        "dkCloseSession": "Close Session",
        "dkNewTab": "New Tab",
        "dkNewSessionOnHost": "New Session on Host",
        "dkThisMac": "This Mac",
        "dkOffline": "(Offline)",
        "dkAddRemoteHost": "Add Remote Host…",
        "dkCustomizeView": "Customize View",
        "dkChangeTheme": "Change Theme…",
        "dkColorScheme": "Color Scheme",
        "dkAuto": "Auto",
        "dkLight": "Light",
        "dkDark": "Dark",
        "dkTabStyle": "Tab Style",
        "dkAbove": "Above",
        "dkLeftSide": "Left Side",
        "dkRightSide": "Right Side",
        "dkPaneStyle": "Pane Style",
        "dkComfortable": "Comfortable",
        "dkCompact": "Compact",
        "dkInterfaceStyle": "Interface Style",
        "dkClassic": "Classic",
        "dkGlass": "Glass",
        "dkTint": "Tint with Theme",
        "dkTabButtons": "Tab Buttons",
        "dkActivity": "Activity",
        "dkCommandPalette": "Command Palette",
        "dkPaneButtons": "Pane Buttons",
        "dkSplitRight": "Split Right",
        "dkSplitDown": "Split Down",
        "dkSplitLeft": "Split Left",
        "dkSplitUp": "Split Up",
        "dkFloatPane": "Float Pane",
        "dkDockPane": "Dock Pane",
        "dkZoomPane": "Zoom Pane",
        "dkRestorePane": "Restore Pane",
        "dkMinimizeFloating": "Minimize Floating Window",
        "dkChangeSession": "Change Session…",
        "dkRenamePane": "Rename Pane…",
        "dkRelay": "Relay to Agent…",
        "dkResetTerminal": "Reset Terminal",
        "dkCopy": "Copy",
        "dkCopyLinkTerm": "Copy Link",
        "dkPaste": "Paste",
        "dkFilterOrCreate": "Filter or create...",
        "dkCreateNamed": "Create “{0}”",
        "dkNewSessionOnHostEllipsis": "New Session on Host…",
        "dkFindPlaceholder": "Find in Scrollback",
        "dkFindPrevious": "Find Previous",
        "dkFindNext": "Find Next",
        "dkDone": "Done",
        "dkNoMatches": "No matches",
        "dkMatchOf": "Match {0} of {1}",
        "dkMatches": "{0} matches",
        "dkUnavailable": "Unavailable",
        "dkBlocked": "Blocked",
        "dkFailed": "Failed",
        "dkWorking": "Working",
        "dkDoneGroup": "Done",
        "dkWaiting": "Waiting for you",
        "dkRunning": "Running",
        "dkNoActivity": "No processes are reporting activity",
        "dkNoMatching": "No matching processes",
        "dkFilter": "Filter",
        "dkNow": "now",
        "dkToDos": "To-dos",
        "dkAllToDosDone": "All to-dos done",
        "dkNMore": "{0} more",
        "dkBrowserNotifications": "Browser Notifications",
        "dkShowActivity": "Show Activity",
        "dkHideActivity": "Hide Activity",
        "dkChangeSessionTip": "Change Session",
        "dkLinkCopied": "Web Shell link copied",
        "dkRenameTabTitle": "Rename Tab",
        "dkRenameSessionTitle": "Rename Session",
        "dkRenamePaneTitle": "Rename Pane",
        "dkNewSessionDrop": "New Session",
        "dkCloseActivityPane": "Close Pane",
    ]

    /// Escapes HTML-sensitive characters and JS line separators so embedded literals/JSON
    /// can never break out of an inline `<script>` block.
    private static func escapeForInlineScript(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func jsStringLiteral(_ value: String?) -> String {
        guard let value, !value.isEmpty,
              let encoded = try? JSONSerialization.data(withJSONObject: [value]),
              let arrayString = String(data: encoded, encoding: .utf8),
              arrayString.count >= 4 else {
            return "\"\""
        }
        return escapeForInlineScript(String(arrayString.dropFirst().dropLast()))
    }

    static func renderErrorPage(
        status: Int,
        title: String,
        detail: String,
        usesChinese: Bool = Localization.shared.usesChinese
    ) -> String {
        let safeTitle = escapeHTML(title)
        let safeDetail = escapeHTML(detail)
        let lang = usesChinese ? "zh-CN" : "en"
        return """
        <!doctype html>
        <html lang="\(lang)">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(safeTitle)</title>
        <link rel="icon" type="image/svg+xml" href="\(FeishuWebTerminalIcon.dataURI)">
        <style>
        html,body{height:100%;margin:0;background:#1a1b26;color:#c0caf5;font:14px/1.6 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
        body{display:grid;place-items:center;padding:24px;box-sizing:border-box}
        .card{max-width:420px;padding:20px 22px;border-radius:12px;background:#24283b;border:1px solid rgba(247,118,142,0.35);text-align:center}
        h1{margin:0 0 8px;font-size:16px;color:#f7768e}
        p{margin:0;color:#a9b1d6;font-size:13px}
        .code{display:inline-block;margin-bottom:8px;padding:2px 8px;border-radius:4px;background:rgba(247,118,142,0.14);color:#f7768e;font:12px monospace}
        </style>
        </head>
        <body>
        <div class="card">
          <div class="code">HTTP \(status)</div>
          <h1>\(safeTitle)</h1>
          <p>\(safeDetail)</p>
        </div>
        </body>
        </html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
