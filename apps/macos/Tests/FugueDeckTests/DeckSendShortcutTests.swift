import AppKit
import FugueServerSettingsKit
import FugueTestDefaults
import SwiftUI
import XCTest
@testable import FugueDeck

/// Send-message shortcut preference (`Enter` vs `Command+Enter`), composer and question-card
/// key handling, active CJK IME composition safety, tooltips, persistence, and Deck Settings.
@MainActor
final class DeckSendShortcutTests: XCTestCase {
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    // MARK: - Pure decision matrix

    func testComposerReturnActionInEnterMode() {
        let mode = DeckSendShortcut.enter
        // Main Return (36) and Keypad Enter (76, which carries `.numericPad` on macOS).
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [], hasMarkedText: false), .submit)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.capsLock], hasMarkedText: false), .submit)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 76, modifiers: [.numericPad], hasMarkedText: false), .submit)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.command], hasMarkedText: false), .submit)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 76, modifiers: [.command, .numericPad], hasMarkedText: false), .submit)

        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.shift], hasMarkedText: false), .insertNewline)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 76, modifiers: [.shift, .numericPad], hasMarkedText: false), .insertNewline)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.option], hasMarkedText: false), .insertNewline)

        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.control], hasMarkedText: false), .passThrough)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 0, modifiers: [], hasMarkedText: false), .passThrough)
    }

    func testComposerReturnActionInCommandEnterMode() {
        let mode = DeckSendShortcut.commandEnter
        // Plain Return / Keypad Enter / Shift+Return / Option+Return all insert newlines.
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [], hasMarkedText: false), .insertNewline)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.capsLock], hasMarkedText: false), .insertNewline)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 76, modifiers: [.numericPad], hasMarkedText: false), .insertNewline)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.shift], hasMarkedText: false), .insertNewline)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 76, modifiers: [.shift, .numericPad], hasMarkedText: false), .insertNewline)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.option], hasMarkedText: false), .insertNewline)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.command, .shift], hasMarkedText: false), .insertNewline)

        // Command+Return / Command+Keypad Enter sends.
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.command], hasMarkedText: false), .submit)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.command, .capsLock], hasMarkedText: false), .submit)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 76, modifiers: [.command, .numericPad], hasMarkedText: false), .submit)

        XCTAssertEqual(mode.composerReturnAction(keyCode: 36, modifiers: [.control], hasMarkedText: false), .passThrough)
        XCTAssertEqual(mode.composerReturnAction(keyCode: 0, modifiers: [.command], hasMarkedText: false), .passThrough)
    }

    func testIMECompositionAlwaysPassesThroughInBothModes() {
        let modifierSets: [NSEvent.ModifierFlags] = [[], [.shift], [.option], [.command], [.command, .numericPad]]
        for mode in DeckSendShortcut.allCases {
            for keyCode: UInt16 in [36, 76] {
                for mods in modifierSets {
                    XCTAssertEqual(
                        mode.composerReturnAction(keyCode: keyCode, modifiers: mods, hasMarkedText: true),
                        .passThrough,
                        "IME composition must never submit or intercept Return (\(mode), keyCode=\(keyCode), mods=\(mods.rawValue))"
                    )
                    XCTAssertEqual(
                        mode.singleLineReplyReturnAction(keyCode: keyCode, modifiers: mods, hasMarkedText: true),
                        .passThrough,
                        "IME composition must never submit in reply field (\(mode), keyCode=\(keyCode), mods=\(mods.rawValue))"
                    )
                }
            }
        }
    }

    func testSingleLineReplyReturnAction() {
        XCTAssertEqual(DeckSendShortcut.enter.singleLineReplyReturnAction(keyCode: 36, modifiers: [], hasMarkedText: false), .submit)
        XCTAssertEqual(DeckSendShortcut.enter.singleLineReplyReturnAction(keyCode: 36, modifiers: [.command], hasMarkedText: false), .submit)
        XCTAssertEqual(DeckSendShortcut.enter.singleLineReplyReturnAction(keyCode: 36, modifiers: [.shift], hasMarkedText: false), .ignore)

        XCTAssertEqual(DeckSendShortcut.commandEnter.singleLineReplyReturnAction(keyCode: 36, modifiers: [], hasMarkedText: false), .ignore)
        XCTAssertEqual(DeckSendShortcut.commandEnter.singleLineReplyReturnAction(keyCode: 76, modifiers: [.numericPad], hasMarkedText: false), .ignore)
        XCTAssertEqual(DeckSendShortcut.commandEnter.singleLineReplyReturnAction(keyCode: 36, modifiers: [.shift], hasMarkedText: false), .ignore)
        XCTAssertEqual(DeckSendShortcut.commandEnter.singleLineReplyReturnAction(keyCode: 36, modifiers: [.command], hasMarkedText: false), .submit)
        XCTAssertEqual(DeckSendShortcut.commandEnter.singleLineReplyReturnAction(keyCode: 76, modifiers: [.command, .numericPad], hasMarkedText: false), .submit)
    }

    // MARK: - Persistence

    func testSendShortcutPersistenceAndDefaultValue() throws {
        let suite = TestDefaults.name("fugue-deck-send-shortcut-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(DeckSendShortcut.load(from: defaults), .enter, "default is Enter")

        defaults.set("unknown_value", forKey: DeckSendShortcut.defaultsKey)
        XCTAssertEqual(DeckSendShortcut.load(from: defaults), .enter, "invalid value falls back to Enter")

        let none = NSTemporaryDirectory() + "deck-none-\(UUID().uuidString)"
        let first = DeckStore(autoStart: false, localControlDirectory: none)
        defer { first.shutdownAllTransports() }
        first.adoptPreferences(defaults)
        XCTAssertEqual(first.sendShortcut, .enter)

        first.setSendShortcut(.commandEnter)
        XCTAssertEqual(first.sendShortcut, .commandEnter)
        XCTAssertEqual(defaults.string(forKey: DeckSendShortcut.defaultsKey), "command_enter")

        // Next launch reads the saved value.
        let second = DeckStore(autoStart: false, localControlDirectory: none)
        defer { second.shutdownAllTransports() }
        second.adoptPreferences(defaults)
        XCTAssertEqual(second.sendShortcut, .commandEnter)

        second.setSendShortcut(.enter)
        let third = DeckStore(autoStart: false, localControlDirectory: none)
        defer { third.shutdownAllTransports() }
        third.adoptPreferences(defaults)
        XCTAssertEqual(third.sendShortcut, .enter)

        // A store without adopted defaults (unit tests) keeps nothing in UserDefaults.
        let isolated = DeckStore(autoStart: false, localControlDirectory: none)
        defer { isolated.shutdownAllTransports() }
        XCTAssertNil(isolated.preferenceDefaults)
        isolated.setSendShortcut(.commandEnter)
        XCTAssertEqual(isolated.sendShortcut, .commandEnter)
        XCTAssertEqual(DeckSendShortcut.load(from: defaults), .enter)
    }

    // MARK: - Tooltips and Settings UI / Search

    func testTooltipsAndSettingsSearchFollowSendShortcut() throws {
        XCTAssertEqual(DeckSendShortcut.enter.sendButtonHelp, "发送 (Enter) · 换行 (Shift+Enter)")
        XCTAssertEqual(DeckSendShortcut.commandEnter.sendButtonHelp, "发送 (⌘Enter) · 换行 (Enter)")
        XCTAssertEqual(DeckSendShortcut.enter.steerHelp, "Steer：向当前执行中的轮次追加引导 (Enter)")
        XCTAssertEqual(DeckSendShortcut.commandEnter.steerHelp, "Steer：向当前执行中的轮次追加引导 (⌘Enter)")
        XCTAssertEqual(DeckSendShortcut.commandEnter.handoffSendHelp(agentName: "Codex"),
                       "在当前 Tab 切换至 Codex 并发送消息 (⌘Enter)")
        XCTAssertEqual(DeckTip(parsing: DeckSendShortcut.commandEnter.steerHelp),
                       DeckTip("Steer：向当前执行中的轮次追加引导", shortcut: "⌘Enter"))
        XCTAssertEqual(DeckTip(parsing: DeckSendShortcut.commandEnter.questionSubmitHelp(title: "提交回答")),
                       DeckTip("提交回答", shortcut: "⌘Enter"))

        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(DeckSettingsPage.sidebarGroups.first, [.general])
        XCTAssertEqual(DeckSettingsPage.sidebarGroups.dropFirst().flatMap { $0 },
                       ServerSettingsPage.sidebarGroups.flatMap { $0 }.map(DeckSettingsPage.server))

        let nav = DeckSettingsNavigation()
        XCTAssertEqual(nav.page, .general)

        for query in ["发送", "回车", "Command", "Enter", "快捷键"] {
            let matches = DeckSettingsSearchEntry.matches(query)
            let hit = try XCTUnwrap(matches.first { $0.id == "deck-send-shortcut" }, "query '\(query)' should match send shortcut")
            XCTAssertEqual(hit.page, .general)
            XCTAssertEqual(hit.target, DeckGeneralSettingsPage.sendShortcutSectionID)
        }
        // Server settings remain searchable in the same window.
        XCTAssertTrue(DeckSettingsSearchEntry.matches("Relay").contains { $0.page == .server(.remoteHosts) })

        // Render DeckGeneralSettingsPage and verify the picker control is present.
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        let host = NSHostingView(rootView: DeckGeneralSettingsPage(store: store).frame(width: 520, height: 320))
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 320)
        let window = KeyWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 520, height: 320),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        pump(host)
        XCTAssertFalse(findAll(NSPopUpButton.self, in: host).isEmpty, "General settings page exposes the send-shortcut Picker")
    }

    // MARK: - Live DeckPromptEditor AppKit behavior

    @Observable
    final class EditorHarnessModel {
        var text = ""
        var height: CGFloat = 54
        var sendShortcut: DeckSendShortcut = .enter
        var acceptCompletion = false
        var acceptedCompletions = 0
        var submits = 0
    }

    struct EditorHarnessView: View {
        @Bindable var model: EditorHarnessModel
        var body: some View {
            DeckPromptEditor(
                text: $model.text,
                measuredHeight: $model.height,
                placeholder: "输入消息",
                palette: .light,
                sendShortcut: model.sendShortcut,
                onAcceptCompletion: {
                    guard model.acceptCompletion else { return false }
                    model.acceptedCompletions += 1
                    return true
                },
                onSubmit: {
                    model.submits += 1
                }
            )
            .frame(width: 480, height: 120)
        }
    }

    private func makeEditorHarness(shortcut: DeckSendShortcut) throws -> (EditorHarnessModel, KeyWindow, DeckSubmitNSTextView, NSHostingView<EditorHarnessView>) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let model = EditorHarnessModel()
        model.sendShortcut = shortcut
        let host = NSHostingView(rootView: EditorHarnessView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 480, height: 120)
        let window = KeyWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 480, height: 120),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        pump(host)
        let editor = try XCTUnwrap(findAll(DeckSubmitNSTextView.self, in: host).first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        return (model, window, editor, host)
    }

    func testPromptEditorEnterModeSendsOnEnterAndInsertsNewlineOnShiftEnter() throws {
        let (model, window, editor, host) = try makeEditorHarness(shortcut: .enter)
        defer { window.orderOut(nil) }

        editor.insertText("hello", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(host, seconds: 0.1)

        editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [.shift], characters: "\r"))
        XCTAssertEqual(model.submits, 0, "Shift+Enter inserts a newline instead of sending")
        XCTAssertEqual(editor.string, "hello\n")

        editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [.option], characters: "\r"))
        XCTAssertEqual(model.submits, 0, "Option+Enter inserts a newline instead of sending")
        XCTAssertEqual(editor.string, "hello\n\n")

        editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [], characters: "\r"))
        XCTAssertEqual(model.submits, 1, "Plain Enter sends in Enter mode")

        let cmdReturn = keyEvent(window: window, keyCode: 36, modifiers: [.command], characters: "\r")
        XCTAssertTrue(window.performKeyEquivalent(with: cmdReturn), "⌘+Return is handled by performKeyEquivalent")
        XCTAssertEqual(model.submits, 2, "⌘+Return also sends in Enter mode")
    }

    func testPromptEditorCommandEnterModeInsertsNewlineOnEnterAndSendsOnCommandEnter() throws {
        let (model, window, editor, host) = try makeEditorHarness(shortcut: .commandEnter)
        defer { window.orderOut(nil) }

        editor.insertText("line1", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(host, seconds: 0.1)

        // Plain Enter inserts a newline.
        editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [], characters: "\r"))
        XCTAssertEqual(model.submits, 0, "Plain Enter must not send in Command+Enter mode")
        XCTAssertEqual(editor.string, "line1\n")

        // Keypad Enter inserts a newline.
        editor.keyDown(with: keyEvent(window: window, keyCode: 76, modifiers: [.numericPad], characters: "\u{03}"))
        XCTAssertEqual(model.submits, 0, "Plain Keypad Enter must not send in Command+Enter mode")
        XCTAssertEqual(editor.string, "line1\n\n")

        // Shift+Enter also inserts a newline.
        editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [.shift], characters: "\r"))
        XCTAssertEqual(model.submits, 0, "Shift+Enter must not send in Command+Enter mode")
        XCTAssertEqual(editor.string, "line1\n\n\n")

        // Command+Enter via AppKit's performKeyEquivalent sends once.
        let cmdReturn = keyEvent(window: window, keyCode: 36, modifiers: [.command], characters: "\r")
        XCTAssertTrue(window.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(model.submits, 1)

        // Command+Keypad Enter via performKeyEquivalent sends once.
        let cmdKeypadEnter = keyEvent(window: window, keyCode: 76, modifiers: [.command, .numericPad], characters: "\u{03}")
        XCTAssertTrue(window.performKeyEquivalent(with: cmdKeypadEnter))
        XCTAssertEqual(model.submits, 2)

        // Switching back to Enter takes effect immediately on the live editor.
        model.sendShortcut = .enter
        pump(host, seconds: 0.15)
        editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [], characters: "\r"))
        XCTAssertEqual(model.submits, 3)

        // When editor is not first responder, performKeyEquivalent does not fire its submit.
        window.makeFirstResponder(nil)
        XCTAssertFalse(window.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(model.submits, 3)
    }

    func testPromptEditorPlainEnterAcceptsAutocompleteInCommandEnterMode() throws {
        let (model, window, editor, host) = try makeEditorHarness(shortcut: .commandEnter)
        defer { window.orderOut(nil) }

        editor.insertText("/mo", replacementRange: NSRange(location: NSNotFound, length: 0))
        model.acceptCompletion = true
        pump(host, seconds: 0.1)

        editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [], characters: "\r"))
        XCTAssertEqual(model.acceptedCompletions, 1, "Plain Enter accepts open autocomplete in Command+Enter mode")
        XCTAssertEqual(model.submits, 0)
        XCTAssertEqual(editor.string, "/mo", "Accepting completion does not insert a newline")

        // Once the popover closes, plain Enter inserts a newline.
        model.acceptCompletion = false
        pump(host, seconds: 0.1)
        editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [], characters: "\r"))
        XCTAssertEqual(editor.string, "/mo\n")
        XCTAssertEqual(model.submits, 0)
    }

    func testPromptEditorNeverSubmitsDuringIMECompositionInBothModes() throws {
        for mode in DeckSendShortcut.allCases {
            let (model, window, editor, host) = try makeEditorHarness(shortcut: mode)
            defer { window.orderOut(nil) }

            editor.insertText("我想", replacementRange: NSRange(location: NSNotFound, length: 0))
            editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(editor.hasMarkedText())

            // Plain Return during composition must not submit.
            editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [], characters: "\r"))
            XCTAssertEqual(model.submits, 0, "Plain Return during IME composition must not submit in \(mode)")

            // Re-establish marked text if super.keyDown changed it, then verify ⌘+Return is also blocked.
            if !editor.hasMarkedText() {
                editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            XCTAssertTrue(editor.hasMarkedText())

            let cmdReturn = keyEvent(window: window, keyCode: 36, modifiers: [.command], characters: "\r")
            XCTAssertFalse(window.performKeyEquivalent(with: cmdReturn), "⌘+Return performKeyEquivalent must not fire during IME composition in \(mode)")
            editor.keyDown(with: cmdReturn)
            XCTAssertEqual(model.submits, 0, "⌘+Return during IME composition must not submit in \(mode)")

            // After committing composition, the configured shortcut submits normally.
            editor.insertText("你好", replacementRange: editor.markedRange())
            pump(host, seconds: 0.1)
            XCTAssertFalse(editor.hasMarkedText())
            if mode == .enter {
                editor.keyDown(with: keyEvent(window: window, keyCode: 36, modifiers: [], characters: "\r"))
            } else {
                XCTAssertTrue(window.performKeyEquivalent(with: cmdReturn))
            }
            XCTAssertEqual(model.submits, 1, "After IME commits, \(mode) sends normally")
        }
    }

    // MARK: - Question cards follow Command+Enter and respect IME

    func testClaudeQuestionCardFollowsCommandEnterAndRespectsIME() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var submitted: [DeckClaudeQuestionAnswer] = []
        let asked = DeckClaudePendingQuestion(
            tool_use_id: "toolu_cmd_enter_1",
            questions: [DeckQuestionCardReturnTests.question("Which database?")]
        )
        let card = DeckClaudeQuestionCard(question: asked, palette: .light, sendShortcut: .commandEnter) {
            submitted.append($0)
        }
        let window = OffscreenClicker(card.frame(width: 700).padding(20), size: NSSize(width: 740, height: 420))
        defer { window.close() }

        XCTAssertTrue(window.type("DuckDB", inField: DeckQuestionCardReturnTests.ownAnswer))
        XCTAssertTrue(window.pressReturn(inField: DeckQuestionCardReturnTests.ownAnswer))
        XCTAssertTrue(submitted.isEmpty, "Plain Return must not submit in Command+Enter mode")

        // Active IME marked text blocks ⌘+Return too.
        let field = try XCTUnwrap(findAll(NSTextField.self, in: window.hosting).first { $0.placeholderString == DeckQuestionCardReturnTests.ownAnswer })
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setMarkedText("ceshi", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let cmdReturn = keyEvent(window: window.window, keyCode: 36, modifiers: [.command], characters: "\r")
        XCTAssertFalse(window.window.performKeyEquivalent(with: cmdReturn), "IME composition blocks ⌘+Return in question card")
        XCTAssertTrue(submitted.isEmpty)

        editor.insertText("测试", replacementRange: editor.markedRange())
        window.settle(0.1)
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertTrue(window.window.performKeyEquivalent(with: cmdReturn), "⌘+Return submits after IME commits")
        XCTAssertEqual(submitted, [DeckClaudeQuestionAnswer(selected: [[]], custom: ["DuckDB测试"])])
    }

    func testUserInputCardFollowsCommandEnter() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var submitted: [[String: [String]]] = []
        let request = DeckAppServerUserInputRequest(
            rawRequestID: .int(9), provider: .codex, threadID: "t", turnID: "u", itemID: "i",
            questions: [.init(id: "db", header: "", question: "Which database?", options: [.init(label: "Postgres")], isOther: true)]
        )
        let card = DeckUserInputCard(request: request, palette: .light, sendShortcut: .commandEnter) {
            submitted.append($0)
        }
        let window = OffscreenClicker(card.frame(width: 700).padding(20), size: NSSize(width: 740, height: 420))
        defer { window.close() }

        XCTAssertTrue(window.type("DuckDB", inField: DeckQuestionCardReturnTests.customReply))
        XCTAssertTrue(window.pressReturn(inField: DeckQuestionCardReturnTests.customReply))
        XCTAssertTrue(submitted.isEmpty, "Plain Return must not submit in Command+Enter mode")

        let cmdReturn = keyEvent(window: window.window, keyCode: 36, modifiers: [.command], characters: "\r")
        XCTAssertTrue(window.window.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(submitted, [["db": ["DuckDB"]]])
    }

    // MARK: - Helpers

    private func keyEvent(window: NSWindow, keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    private func pump(_ view: NSView, seconds: TimeInterval = 0.4) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            view.layoutSubtreeIfNeeded()
        }
    }

    private func findAll<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { findAll(type, in: $0) }
    }
}
