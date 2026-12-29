import JavaScriptCore
import XCTest
@testable import Fugue

/// The Web Shell's command palette (clients/fugue-web/palette.js) against the app's own palette:
/// its ranking, highlights, keywords, titles, value pages and Chinese strings. The page's search
/// part touches no DOM, so it runs here in JavaScriptCore next to `PaletteSearch`.
final class WebPaletteParityTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// Commands only the web client has: no keywords or titles of the app's to compare.
    private static let webOnly: Set<String> = ["gridMode", "copyWebShellTabLink"]

    /// The app's root commands the Web Shell leaves out, and why: the one list of them.
    /// `testRootRowsAreTheAppsOrLeftOutWithAReason` fails for an app command that is neither on the
    /// web nor here, and for a command listed here that the web has after all.
    static let leftOut: [String: String] = [
        // Windows, Dock, launch and quit, updates, permissions, the Settings window.
        "newWindow": "Opens an app window; a page cannot open the app's windows.",
        "moveTabToWindow": "Tears a tab off into its own app window.",
        "closeWindow": "Closes the app window; the browser's own tab and window controls do this for a page.",
        "settings": "Opens the app's Settings window (left out by the goal).",
        "importThemeFile": "Opens the app's Settings to import a theme file into the Mac app's catalogue.",
        "migrateGhosttyTheme": "Imports this Mac's Ghostty theme into the Mac app's catalogue.",
        "checkForUpdates": "Updates the Mac app.",
        "updateServer": "Restarts this Mac's server for an update and reopens the Mac app's windows.",
        "relaunchUpdatedFugue": "Reopens the Mac app after its bundle was replaced.",
        "choice.updateAutomation": "How the Mac app updates itself.",
        "openOnboarding": "The Mac app's onboarding session.",
        "grantPermissions": "macOS privacy permissions.",
        "copyVersionInfo": "The Mac app's version and build.",
        "copyDebugInfo": "The Mac app's diagnostics.",
        "installAgents": "Installs Fugue's agent skills and hooks on the Mac.",
        "copyConfigurationPath": "The Mac app's configuration file.",
        "reloadConfiguration": "Rereads the Mac app's configuration file.",
        "choice.appIcon": "The Mac app's Dock icon.",
        "choice.appIconVisibility": "The Mac app's Dock and menu bar icon.",
        "toggleShowWindowOnLaunch": "How the Mac app starts.",
        "toggleKeepRunningAfterLastWindowClosed": "Whether the Mac app quits with its last window.",
        "toggleRestoreSessions": "What the Mac app reopens when it starts.",
        "toggleDockBadge": "The Dock icon's badge (a page counts in its browser tab title: the status pages' Count switch).",
        "togglePreserveWidth": "Resizes the app window as the sidebar shows; a page cannot resize the browser window.",
        "choice.sidebarSwipe": "A trackpad swipe: a browser gives a page wheel events and keeps horizontal swipes for Back and Forward.",
        "toggleTrackpadGestures": "Trackpad pinches and swipes, as above.",
        "choice.notificationPosition": "Where the app draws its banners; a page uses the browser's notifications.",
        // Drawing the app's own renderer does that xterm.js cannot.
        "choice.paddingColor": "Extend paints the padding in the edge cells' colours; xterm.js draws inside its grid only.",
        "toggleRoundedSelection": "xterm.js draws a selection as square cells.",
        "toggleFontSmoothing": "Thickened text is a macOS text-drawing option; a browser canvas has none.",
        "toggleDisplayP3": "A browser canvas and CSS take the theme's colours as sRGB.",
        "toggleCursorShaders": "The app's Metal cursor shaders; xterm.js has no shader stage.",
        "choice.cursorShader": "The app's Metal cursor shaders, as above.",
        "toggleForcePalette": "Mapping true colour to the theme's palette happens in the app's renderer; xterm.js draws 24-bit colour as sent.",
        "toggleLightExtended": "The theme catalogue the app gives the server has the 16 ANSI colours, no 256-colour palette.",
        "toggleDarkExtended": "As above.",
        "choice.fontStyle": "A font's faces come from the Mac's font catalogue; a browser lists no faces.",
        "toggleMatchBackgrounds": "Needs the program's OSC 11 background, which xterm.js keeps inside its renderer.",
        "choice.shellIconTheme": "Colours the shell tile the app's icon renderer draws; the page's icons are the server's images.",
        "toggleSmoothResizing": "The app reflows terminals during its window's resize animation; the page refits when its panes settle.",
        "toggleCopyAnimation": "The app's copy shine, drawn by its renderer; the page has no copy animation to turn off.",
        "choice.links": "Links to other apps (custom URL schemes) open through macOS; a page opens web links only.",
        "toggleRecentPaths": "Recent paths of Insert Path and the path browser, which the page does not have.",
        "toggleKeyHints": "The page has no key-sequence hints (audit item 19).",
        // Managing the Web Shell from inside it.
        "openWebShellSettings": "The app's Web Shell settings window with its QR code; the page has Copy Web Shell URL and Open Web Shell in Browser.",
        "rotateWebShellURL": "A new link ends every web session, the page asking for it included: the app's control only.",
        "toggleWebShell": "Turning the Web Shell off from a page would cut that page off: the app's control only.",
    ]

    /// The app's root commands as CommandPaletteView lists them: pin and titles (a toggle's two).
    static func appRootRows() throws -> [(pin: String, titles: Set<String>)] {
        let view = try String(contentsOf: root.appendingPathComponent("Sources/Fugue/CommandPaletteView.swift"), encoding: .utf8)
        guard let start = view.range(of: "let specs: [BuiltInSpec] = ["),
              let end = view.range(of: "].filter { spec in", range: start.upperBound..<view.endIndex) else {
            XCTFail("CommandPaletteView's root list moved")
            return []
        }
        func literals(_ text: Substring) -> [String] {
            let regex = try! NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
            let ns = String(text) as NSString
            return regex.matches(in: String(text), range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        }
        var rows: [(pin: String, titles: Set<String>)] = []
        for line in view[start.upperBound..<end.lowerBound].split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("BuiltInSpec("), let pinRange = text.range(of: "pinKey: \"") {
                let pin = text[pinRange.upperBound...].prefix { $0 != "\"" }
                // The title: the literal(s) between the symbol and the shortcut before `pinKey:`.
                let head = text[..<pinRange.lowerBound]
                var strings = literals(head[head.index(after: head.firstIndex(of: "(")!)...])
                if text.hasPrefix("BuiltInSpec(\"") { strings.removeFirst() }
                strings.removeLast()
                rows.append((String(pin), Set(strings)))
            } else if text.hasPrefix("choice(") {
                let strings = literals(Substring(text))
                rows.append(("choice." + strings[1], [strings[0]]))
            } else if text.hasPrefix("toggle(") {
                let strings = literals(Substring(text))
                rows.append((strings[2], [strings[0], strings[1]]))
            }
        }
        return rows
    }

    /// The remote host commands' own keywords in CommandPaletteView (searched with PaletteKeywords').
    private static let remoteHostSpecKeywords: [String: [String]] = [
        "newSessionOnHost": ["new", "session", "create", "add", "host", "remote", "server", "machine", "choose", "新建", "会话", "远程", "主机"],
        "addRemoteHost": ["host", "remote", "add", "server", "machine", "url", "http", "https", "ssh", "connect"],
        "editRemoteHost": ["edit", "rename", "host", "remote", "server", "machine", "label", "name", "编辑", "改名", "重命名", "远程主机"],
        "manageRemoteHosts": ["Remote Hosts", "SSH", "Settings"],
    ]

    private var context: JSContext!
    private var core: JSValue { context.objectForKeyedSubscript("FuguePaletteCore") }

    override func setUpWithError() throws {
        let source = try String(contentsOf: Self.root.appendingPathComponent("clients/fugue-web/palette.js"), encoding: .utf8)
        context = JSContext()
        var thrown: String?
        context.exceptionHandler = { _, value in thrown = value?.toString() }
        context.evaluateScript(source)
        XCTAssertNil(thrown, "palette.js threw: \(thrown ?? "")")
        XCTAssertFalse(core.isUndefined, "palette.js defines FuguePaletteCore")
    }

    private func appChinese() throws -> [String: String] {
        let url = Self.root.appendingPathComponent("Sources/Fugue/Localization/zh-Hans.lproj/Localizable.strings")
        return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
    }

    private struct Command { let pin: String; let title: String; let keywords: [String] }

    /// The web's root list (each toggle under both of its titles) with the keywords it searches.
    private func commands() -> [Command] {
        let rows = core.objectForKeyedSubscript("root").toArray() as? [[Any]] ?? []
        let keywordsFor = core.objectForKeyedSubscript("keywordsFor")!
        return rows.flatMap { row -> [Command] in
            let pin = row[0] as? String ?? ""
            let titles = (row[1] as? [String]) ?? [row[1] as? String ?? ""]
            let keywords = keywordsFor.call(withArguments: [pin]).toArray() as? [String] ?? []
            return titles.map { Command(pin: pin, title: $0, keywords: keywords) }
        }
    }

    func testKeywordsAreTheApps() {
        for command in commands() where !Self.webOnly.contains(command.pin) {
            var expected = PaletteKeywords.forPin(command.pin)
            if command.pin == "renameWorkspace" { expected = ["Rename Workspace"] + expected }
            if command.pin == "newLocalSession" { expected = ["new", "session", "local", "this mac", "本机", "本地"] + expected }
            if let spec = Self.remoteHostSpecKeywords[command.pin] { expected = spec + expected }
            // Relay to Agent's own keywords, as its BuiltInSpec lists them.
            if command.pin == "agentRelay" {
                expected = ["handoff", "relay", "t3code", "claude", "codex", "traex", "trae", "agy", "antigravity", "cursor", "agent", "fusion"] + expected
            }
            XCTAssertEqual(command.keywords, expected, command.pin)
        }
    }

    func testTitlesAreTheApps() throws {
        let view = try String(contentsOf: Self.root.appendingPathComponent("Sources/Fugue/CommandPaletteView.swift"), encoding: .utf8)
        for command in commands() where !Self.webOnly.contains(command.pin) {
            XCTAssertTrue(view.contains("\"\(command.title)\""), "\(command.pin): “\(command.title)” is not one of the app's palette titles")
        }
    }

    func testRootRowsAreTheAppsOrLeftOutWithAReason() throws {
        let app = try Self.appRootRows()
        XCTAssertGreaterThan(app.count, 140, "the parser finds the app's root list")
        let web = Dictionary(commands().map { ($0.pin, $0.title) }, uniquingKeysWith: { a, _ in a })
        var webTitles: [String: Set<String>] = [:]
        for command in commands() { webTitles[command.pin, default: []].insert(command.title) }
        for row in app {
            if let reason = Self.leftOut[row.pin] {
                XCTAssertNil(web[row.pin], "\(row.pin) is on the web, so it is not left out (“\(reason)”)")
            } else {
                XCTAssertNotNil(web[row.pin], "\(row.pin) (\(row.titles.sorted().joined(separator: " / "))): add it to the web palette, or to WebPaletteParityTests.leftOut with the reason")
                if web[row.pin] != nil { XCTAssertEqual(webTitles[row.pin], row.titles, row.pin) }
            }
        }
        let appPins = Set(app.map(\.pin))
        for pin in Self.leftOut.keys { XCTAssertTrue(appPins.contains(pin), "\(pin) is left out but the app has no such command") }
        for pin in web.keys where !appPins.contains(pin) { XCTAssertTrue(Self.webOnly.contains(pin), "\(pin) is on the web but not in the app") }
        // In the app's order.
        let order = app.map(\.pin).filter { web[$0] != nil && !Self.webOnly.contains($0) }
        let webOrder = (core.objectForKeyedSubscript("root").toArray() as? [[Any]] ?? []).compactMap { $0.first as? String }.filter { !Self.webOnly.contains($0) }
        XCTAssertEqual(webOrder, order)
    }

    /// The look rows' defaults are the app's: what `webShellLookPreferences` sends for a new Mac.
    func testLookDefaultsAreTheApps() {
        let js = core.objectForKeyedSubscript("lookDefaults").toDictionary() as? [String: Any] ?? [:]
        var app = FeishuBridgeCoordinator.webShellLookPreferences(
            interface: .standard, selection: .standard, typography: TerminalTypography(), cursor: .standard, input: .standard,
            paneBehavior: .standard, accentHex: PaneBehaviorPreferences.defaultCustomHex, autobalanceSplits: true, textContrast: true,
            tabIcons: .standard, sidebarTextPointSize: nil, inactivePaneFade: .surfaceAndContent, fadeInactiveWindows: true,
            hiddenTabButtons: [], hiddenPaneButtons: [])
        app["activeBorderHex"] = PaneBehaviorPreferences.defaultCustomHex
        XCTAssertEqual(NSDictionary(dictionary: js), NSDictionary(dictionary: app))
        // Every toggle and choice row names one of these keys.
        let toggles = core.objectForKeyedSubscript("lookToggles").toDictionary() as? [String: String] ?? [:]
        for (pin, key) in toggles { XCTAssertNotNil(js[key], pin) }
    }

    private static let queries = ["Change T", "Change", "change theme", "Status", "Tab", "tabs", "split pane", "Split", "new", "pane",
                                  "theme", "zt", "font", "cursor", "padding", "go", "rename", "close", "focus", "move", "scheme",
                                  "activity", "Show", "light", "dark", "spacing", "line", "blink", "sidebar", "full", "lang", "xyz"]

    private func jsRanked(_ items: [Command], titles: [String], keywords: [[String]], query: String) -> [String] {
        let fn = context.evaluateScript("""
        (function(titles, keywords, q) {
          var s = FuguePaletteCore.search, items = titles.map(function(t, i) { return {t: t, k: keywords[i]}; });
          items = items.filter(function(x) { return s.score(x.t, x.k, q) != null; });
          return s.ranked(items, function(x) { return x.t; }, function(x) { return x.k; }, q).map(function(x) { return x.t; });
        })
        """)!
        return fn.call(withArguments: [titles, keywords, query]).toArray() as? [String] ?? []
    }

    private func swiftRanked(titles: [String], keywords: [[String]], query: String) -> [String] {
        let items = Array(zip(titles, keywords)).filter { PaletteSearch.score(title: $0.0, keywords: $0.1, query: query) != nil }
        return PaletteSearch.ranked(items, title: { $0.0 }, keywords: { $0.1 }, query: query).map(\.0)
    }

    func testRankingIsPaletteSearchsInEnglish() {
        let items = commands()
        let titles = items.map(\.title), keywords = items.map(\.keywords)
        for query in Self.queries {
            XCTAssertEqual(jsRanked(items, titles: titles, keywords: keywords, query: query),
                           swiftRanked(titles: titles, keywords: keywords, query: query), "query “\(query)”")
        }
        // The worked example from the app's own captures.
        XCTAssertEqual(Array(jsRanked(items, titles: titles, keywords: keywords, query: "Change T").prefix(3)),
                       ["Change Theme", "Change Dark Theme", "Change Light Theme"])
    }

    /// In Chinese the app finds a command by its translated title, its keywords and their
    /// translation, and its English title (`PaletteSearch.localizedKeywords`).
    func testRankingIsPaletteSearchsInChinese() throws {
        let zh = try appChinese()
        core.setObject(true, forKeyedSubscript: "zh" as NSString)
        let localized = core.objectForKeyedSubscript("localizedKeywords")!
        let items = commands()
        let titles = items.map { zh[$0.title] ?? $0.title }
        let jsKeywords = items.map { localized.call(withArguments: [$0.title, $0.keywords]).toArray() as? [String] ?? [] }
        let swiftKeywords = items.map { $0.keywords + $0.keywords.map { zh[$0] ?? $0 } + [$0.title] }
        XCTAssertEqual(jsKeywords, swiftKeywords)
        for query in Self.queries + ["主题", "更改 主", "拆分", "窗格", "标签", "字号", "光标", "会话", "关闭", "深色", "配色"] {
            XCTAssertEqual(jsRanked(items, titles: titles, keywords: jsKeywords, query: query),
                           swiftRanked(titles: titles, keywords: swiftKeywords, query: query), "query “\(query)”")
        }
    }

    func testHighlightsArePaletteSearchs() {
        let fn = core.objectForKeyedSubscript("search").objectForKeyedSubscript("highlights")!
        let cases = [("Change Theme", "Change T"), ("Split Pane Left", "pane le"), ("Change Dark Theme", "theme dark"),
                     ("Show Activity in Tabs", "act tab"), ("Focus Pane Up", "up"), ("Go to Directory…", "dir go"), ("Close Tab", "lose")]
        for (title, query) in cases {
            let js = (fn.call(withArguments: [title, query]).toArray() as? [[Int]]) ?? []
            let swift = PaletteSearch.highlights(title: title, query: query).map {
                [title.utf16.distance(from: title.startIndex, to: $0.lowerBound), title.utf16.distance(from: title.startIndex, to: $0.upperBound)]
            }
            XCTAssertEqual(js, swift, "“\(title)” for “\(query)”")
        }
    }

    func testValuePagesArePaletteChoices() {
        let parse = core.objectForKeyedSubscript("parseValue")!, format = core.objectForKeyedSubscript("formatValue")!
        let texts = core.objectForKeyedSubscript("valueText")!
        let inputs = ["14", "14 pt", "7", "64", "65", "8.5", "2 px", "-5", "-6", "20", "25%", "-25%", "101%", "100", "300", "300 ms",
                      "2.5", "0", "48", "49", "abc", "", " 12 ", "1e2", "-", "250", "2000", "2001", "12px", "12 %"]
        for id in ["fontSize", "characterSpacing", "lineHeight", "horizontalPadding", "verticalPadding", "blinkInterval"] {
            let entry = PaletteChoice.ValueEntry(id)!
            let strings = texts.objectForKeyedSubscript(id).toArray() as? [String] ?? []
            XCTAssertEqual(strings, [entry.placeholder, entry.hint, entry.invalid], id)
            for input in inputs {
                let js = parse.call(withArguments: [id, input])!
                let swift = entry.parse(input)
                if let swift {
                    XCTAssertFalse(js.isNull, "\(id) “\(input)”: the app takes it")
                    XCTAssertEqual(format.call(withArguments: [js]).toString(), PaletteChoice.ValueEntry.format(swift), "\(id) “\(input)”")
                } else {
                    XCTAssertTrue(js.isNull, "\(id) “\(input)”: the app refuses it")
                }
            }
        }
    }

    func testChineseStringsAreTheApps() throws {
        let zh = try appChinese()
        let table = core.objectForKeyedSubscript("zhTable").toDictionary() as? [String: String] ?? [:]
        XCTAssertGreaterThan(table.count, 100)
        for (english, chinese) in table {
            XCTAssertEqual(chinese, zh[english], "“\(english)”: run python3 scripts/web-palette-strings.py")
        }
    }

    /// Every code a request can fail with (`NavOutcome::failure`, and what is passed to it) has words
    /// on the page, so no message shows the code itself ("失败: busy").
    func testEveryFailureHasWordsInBothLanguages() throws {
        let sources = Self.root.appendingPathComponent("server/crates/fugue-feishu/src")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("web_terminal") && !$0.lastPathComponent.hasSuffix("_tests.rs") }
        XCTAssertGreaterThan(files.count, 8)
        var codes: Set<String> = []
        let patterns = [#"NavOutcome::failure\(\s*"([a-z_]+)""#, #"=> \("([a-z_]+)", StatusCode"#, #"Err\("([a-z_]+)"\)"#, #"\bbad\("([a-z_]+)"\)"#,
                        #""error": "([a-z_]+)""#, #"PrefsRejected \{ error: "([a-z_]+)""#]
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for pattern in patterns {
                let regex = try NSRegularExpression(pattern: pattern)
                for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                    codes.insert(String(source[Range(match.range(at: 1), in: source)!]))
                }
            }
        }
        // From `more::refusal` and `queue_after_interrupt::send_now`.
        codes.formUnion(["unsupported", "launch", "offline", "timeout", "unsent"])
        XCTAssertTrue(codes.isSuperset(of: ["busy", "gone", "answered", "relay", "unreachable", "forbidden"]), "\(codes.sorted())")

        let index = try String(contentsOf: Self.root.appendingPathComponent("clients/fugue-web/index.html"), encoding: .utf8)
        let messages = try XCTUnwrap(index.split(separator: "\n").first { $0.hasPrefix("var MESSAGES={") })
        let palette = try String(contentsOf: Self.root.appendingPathComponent("clients/fugue-web/palette.js"), encoding: .utf8)
        let start = try XCTUnwrap(palette.range(of: "var HOST_SAID=[")), end = try XCTUnwrap(palette.range(of: "G._wbWhy=why;"))
        for chinese in [false, true] {
            let js = try XCTUnwrap(JSContext())
            var thrown: String?
            js.exceptionHandler = { _, value in thrown = value?.toString() }
            js.setObject(try appChinese(), forKeyedSubscript: "ZH" as NSString)
            js.evaluateScript("function _wbT(k,zh){return zh;}var G={},core={zh:\(chinese)};function T(s){return core.zh&&ZH[s]||s;}")
            js.evaluateScript(String(messages))
            js.evaluateScript("var P={messages:MESSAGES};" + palette[start.lowerBound..<end.upperBound])
            XCTAssertNil(thrown)
            func why(_ error: [String: String], _ own: [String: String]? = nil) -> String {
                js.objectForKeyedSubscript("why").call(withArguments: own.map { [error, $0] } ?? [error]).toString()
            }
            for code in codes where code != "confirm" {
                let words = why(["message": code])
                XCTAssertNotEqual(words, code, "no words for “\(code)”")
                XCTAssertFalse(words.isEmpty)
            }
            if chinese {
                XCTAssertEqual(why(["message": "busy"]), "Fugue 正忙，请重试")
                XCTAssertEqual(why(["message": "busy"], ["busy": "智能体正在工作"]), "智能体正在工作")
                XCTAssertEqual(why(["message": "unreachable", "key": "Connection refused"]), "连接被拒绝")
                XCTAssertEqual(why(["message": "launch", "key": "codex is not installed on that host"]), "那台主机上没有安装 codex")
                XCTAssertEqual(why(["message": "unsupported", "key": "The Fugue server on box is too old for zooming panes from the web. Update Fugue there."]),
                               "box 上的 Fugue Server 版本过旧，网页上不能这样操作。请在那台机器上更新 Fugue。")
                XCTAssertEqual(why(["message": "create", "detail": "Permission denied (os error 13)"]), "没有权限")
                XCTAssertEqual(why(["message": "app_server", "detail": "no such request"]), "智能体没有接受（no such request）")
                XCTAssertEqual(why(["message": "gone", "key": "block:12"]), "目标已关闭，列表已刷新")
                XCTAssertEqual(why(["message": "HTTP 500"]), "服务器返回了错误 500")
                XCTAssertEqual(why(["message": "Failed to fetch"]), "连不上服务器")
            } else {
                XCTAssertEqual(why(["message": "unreachable", "key": "Connection refused"]), "Connection refused")
                XCTAssertEqual(why(["message": "cwd"]), "The folder does not exist")
                XCTAssertEqual(why(["message": "invalid", "key": "cursorStyle"]), "The setting was not accepted")
            }
        }
    }
}
