import AppKit
import SwiftUI

struct ApplicationLinkRequest: Identifiable {
    let id = UUID()
    let paneID: UUID
    let target: TerminalLink
    let application: URL
    let validate: () -> Bool
    let open: () -> Void
    var title: String { "Open link in \(application.lastPathComponent)?" }
}

final class ApplicationLinkController: ObservableObject {
    static let approvalKey = "applicationLinkApprovals"
    @Published private(set) var notice: ApplicationLinkRequest?
    @Published private(set) var approvals: [String: String]
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        approvals = defaults.dictionary(forKey: Self.approvalKey) as? [String: String] ?? [:]
    }
    func request(_ request: ApplicationLinkRequest) {
        guard request.target.needsApplicationApproval, request.application.isFileURL,
              request.validate(), let scheme = request.target.url.scheme?.lowercased() else { return }
        // Other windows share preferences; do not use a stale per-window grant.
        approvals = defaults.dictionary(forKey: Self.approvalKey) as? [String: String] ?? [:]
        switch TerminalBehaviorPreferences.load(defaults).applicationLinks {
        case .neverOpen: notice = nil; return
        case .alwaysOpen: notice = nil; request.open(); return
        case .askFirst: break
        }
        if approvals[scheme] == request.application.standardizedFileURL.path {
            notice = nil
            request.open()
        } else { notice = request }
    }
    func open(requestID: UUID? = nil, always: Bool = false) {
        guard let request = notice, requestID == nil || request.id == requestID else { return }
        notice = nil
        guard TerminalBehaviorPreferences.load(defaults).applicationLinks != .neverOpen, request.validate() else { return }
        if always, let scheme = request.target.url.scheme?.lowercased() {
            var latest = defaults.dictionary(forKey: Self.approvalKey) as? [String: String] ?? [:]
            latest[scheme] = request.application.standardizedFileURL.path
            approvals = latest
            defaults.set(latest, forKey: Self.approvalKey)
        }
        request.open()
    }
    func dismiss() { notice = nil }
    func dismiss(requestID: UUID) { if notice?.id == requestID { dismiss() } }
    func dismiss(paneID: UUID) { if notice?.paneID == paneID { dismiss() } }
    func dismissInvalid() { if let notice, !notice.validate() { dismiss() } }
    func forgetApprovals() {
        defaults.removeObject(forKey: Self.approvalKey)
        approvals = [:]
    }
}

struct ApplicationLinkNoticeView: View {
    @ObservedObject var controller: ApplicationLinkController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let dark: Bool
    var isTop = false
    let restoreFocus: () -> Void
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    private var theme: TerminalTheme { TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance) }
    var body: some View {
        Group {
        if let request = controller.notice {
            HStack(spacing: 10) {
                Image(systemName: "link").font(.system(size: 16)).padding(.leading, 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L(request.title)).font(.system(size: 12, weight: .medium)).lineLimit(2)
                    Text(request.target.address).font(.system(size: 11)).foregroundStyle(theme.secondary)
                        .lineLimit(1).truncationMode(.middle).help(request.target.address)
                }.frame(maxWidth: 260, alignment: .leading)
                noticeButton("Always Open") { controller.open(requestID: request.id, always: true); restoreFocus() }
                noticeButton("Open") { controller.open(requestID: request.id); restoreFocus() }
                ChromeButton("xmark", "Dismiss notice (⇧⌘.)", size: 11, tip: ShortcutTip("Dismiss Notice", shortcut: "⇧⌘.")) {
                    controller.dismiss(requestID: request.id); restoreFocus()
                }
            }.padding(12)
                .foregroundStyle(theme.foreground)
                .background(theme.raisedSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(theme.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                .frame(maxWidth: 510, alignment: .trailing)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workspace-notice")
                .transition(.opacity.combined(with: .move(edge: isTop ? .top : .bottom)))
        }
        }.animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.92), value: controller.notice?.id)
    }
    private func noticeButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain).font(.system(size: 12))
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Color.primary.opacity(0.055), in: Capsule())
            .fixedSize()
    }
}
