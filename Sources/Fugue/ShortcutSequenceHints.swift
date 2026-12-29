import AppKit
import SwiftUI

#if DEBUG
    /// Bounded response-only observations for the dedicated debug channel. Recording
    /// them does not publish changes or drive the UI it is observing.
    enum ShortcutHintPresentationObservation {
        private static var states: [UUID: [String: Any]] = [:]
        static func record(_ id: UUID, event: String, fields: [String: Any] = [:]) {
            var state = states[id] ?? [:]
            state[event] = ["uptime": ProcessInfo.processInfo.systemUptime, "fields": fields]
            states[id] = state
            if states.count > 32 {
                for key in Array(states.keys) where key != id {
                    states.removeValue(forKey: key)
                    if states.count <= 32 { break }
                }
            }
        }
        static func snapshot(_ id: UUID?) -> [String: Any] { id.flatMap { states[$0] } ?? [:] }
    }
#endif

struct ShortcutHintChoice: Identifiable, Equatable {
    let id: String
    let key: ShortcutStroke
    let title: String
    let category: String
    let continues: Bool
}
struct ShortcutPendingKeys: Identifiable, Equatable {
    let id: UUID
    let window: Int
    let prefix: [ShortcutStroke]
    let mode: String?
    let choices: [ShortcutHintChoice]
    var accessibilityLabel: String {
        if prefix.isEmpty { return "In \(mode ?? "") mode. Waiting for a key." }
        let names = prefix.map { stroke -> String in
            let modifiers = [(UInt8(2), "Control"), (4, "Option"), (8, "Shift"), (1, "Command")].compactMap {
                stroke.modifiers & $0.0 != 0 ? $0.1 : nil
            }
            let key = ShortcutStroke(key: stroke.key, code: stroke.code, modifiers: 0, unshifted: stroke.unshifted)
                .label
            return (modifiers + [key]).joined(separator: " ")
        }
        return "Waiting for the next key after " + names.joined(separator: ", ")
    }
}

/// The native reference has one bottom-centred button: a compact key capsule,
/// with an expandable preview when more than one continuation is available.
struct ShortcutSequenceHintView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var controller: ShortcutController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var hint: ShortcutPendingKeys? {
        let window = model.window
        let allowed =
            NSApp.isActive && !model.isClosed && model.windowActive && !model.settingsBlocksInput && !model.showPalette
            && !model.showActivity && model.error == nil && model.pathBrowser == nil && window?.isKeyWindow == true
            && window?.attachedSheet == nil && NSApp.modalWindow == nil && !(window?.firstResponder is NSTextView)
            && !(window?.firstResponder is NSTextField)
        let resolved =
            allowed
            ? window.flatMap {
                controller.pendingKeys(in: $0.windowNumber, showHints: model.terminalInput.showKeySequenceHints)
            } : nil
        #if DEBUG
            if let pending = controller.pendingSequence {
                ShortcutHintPresentationObservation.record(
                    pending.id, event: "eligibility",
                    fields: [
                        "allowed": allowed, "resolved": resolved?.id.uuidString ?? "nil", "active": NSApp.isActive,
                        "windowActive": model.windowActive, "key": window?.isKeyWindow ?? false,
                        "enabled": model.terminalInput.showKeySequenceHints,
                        "responder": window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
                        "settings": model.settingsBlocksInput, "palette": model.showPalette,
                        "activity": model.showActivity, "window": window?.windowNumber ?? 0, "error": model.error ?? "",
                        "pathBrowser": model.pathBrowser != nil, "sheet": window?.attachedSheet != nil,
                        "modal": NSApp.modalWindow != nil
                    ])
            }
        #endif
        return resolved
    }
    private var motion: Animation? {
        model.animationStyle.allowsMotion(reduceMotion: reduceMotion) ? .easeOut(duration: 0.15) : nil
    }
    var body: some View {
        ShortcutPendingKeysIndicator(hint: hint, dark: model.dark, motion: motion)
    }
}

/// Eligibility belongs to the workspace; drawing and delayed appearance share
/// this Interface between normal windows and background native regression views.
struct ShortcutPendingKeysIndicator: View {
    let hint: ShortcutPendingKeys?
    let dark: Bool
    let motion: Animation?
    @State private var visibleID: UUID?
    @State private var expanded = false
    private var shown: Bool { hint.map { visibleID == $0.id } ?? false }
    var body: some View {
        Button {
            withAnimation(motion) { expanded.toggle() }
        } label: {
            if let hint { content(hint) } else { Color.clear.frame(width: 0, height: 0) }
        }
        .buttonStyle(.plain).focusable(false)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: expanded ? 16 : 18))
        .overlay(
            RoundedRectangle(cornerRadius: expanded ? 16 : 18).strokeBorder(
                .white.opacity(dark ? 0.12 : 0.65), lineWidth: 1)
        )
        .shadow(color: .black.opacity(expanded ? 0.10 : 0.04), radius: expanded ? 16 : 8, y: 3)
        .opacity(shown ? 1 : 0).scaleEffect(shown ? 1 : 0.96, anchor: .bottom)
        .allowsHitTesting(shown)
        .accessibilityElement(children: .ignore).accessibilityLabel(hint?.accessibilityLabel ?? "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { withAnimation(motion) { expanded.toggle() } }
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("fugue-key-sequence-indicator")
        .accessibilityHidden(!shown)
        .animation(motion, value: shown)
        .task(id: hint?.id) {
            visibleID = nil
            expanded = false
            guard let id = hint?.id else { return }
            #if DEBUG
                ShortcutHintPresentationObservation.record(id, event: "delay-start")
            #endif
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, hint?.id == id else {
                #if DEBUG
                    ShortcutHintPresentationObservation.record(id, event: "delay-cancelled")
                #endif
                return
            }
            #if DEBUG
                ShortcutHintPresentationObservation.record(id, event: "visible")
            #endif
            withAnimation(motion) { visibleID = id }
        }
        .animation(motion, value: hint?.id)
    }
    private func capsule(_ title: String, mode: Bool = false) -> some View {
        Text(title).font(.system(size: 12, weight: mode ? .semibold : .medium))
            .foregroundStyle(mode ? Color.primary : Color.secondary)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(mode ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.065), in: Capsule())
    }
    private func prefix(_ hint: ShortcutPendingKeys) -> some View {
        HStack(spacing: 4) {
            if let mode = hint.mode { capsule(mode, mode: true) }
            ForEach(Array(hint.prefix.enumerated()), id: \.offset) { _, key in capsule(key.label) }
        }
    }
    private func compact(_ hint: ShortcutPendingKeys) -> some View {
        HStack(spacing: 8) {
            prefix(hint)
            if hint.choices.count == 1, let choice = hint.choices.first {
                capsule(choice.key.label)
                Text(choice.title + (choice.continues ? " ›" : "")).foregroundStyle(.secondary).lineLimit(1)
                capsule("esc")
                Text(L(hint.prefix.isEmpty ? "Exit" : "Cancel")).foregroundStyle(.tertiary)
            } else {
                Text("Show Keys").foregroundStyle(.secondary)
            }
        }.font(.system(size: 12)).padding(.horizontal, 10).frame(height: 31)
    }
    @ViewBuilder private func content(_ hint: ShortcutPendingKeys) -> some View {
        if expanded, hint.choices.count > 1 {
            VStack(spacing: 14) {
                HStack {
                    prefix(hint)
                    Spacer()
                    Text("esc").foregroundStyle(.secondary)
                    Text(L(hint.prefix.isEmpty ? "Exit" : "Cancel")).foregroundStyle(.tertiary)
                }.font(.system(size: 12))
                HStack(alignment: .top, spacing: 24) {
                    let middle = max(1, hint.choices.count / 2)
                    choiceColumn(Array(hint.choices.prefix(middle)))
                    Divider()
                    choiceColumn(Array(hint.choices.dropFirst(middle)))
                }.fixedSize(horizontal: false, vertical: true)
            }.padding(22).frame(width: 440)
        } else {
            compact(hint)
        }
    }
    private func choiceColumn(_ choices: [ShortcutHintChoice]) -> some View {
        VStack(spacing: 7) {
            ForEach(choices) { choice in
                HStack(spacing: 8) {
                    Text(choice.title + (choice.continues ? " ›" : "")).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(L(choice.key.label)).foregroundStyle(.secondary)
                }.font(.system(size: 12)).frame(maxWidth: .infinity)
            }
        }.frame(maxWidth: .infinity)
    }
}
