import AppKit
import SwiftUI

/// Determinate circular progress ring matching the `NoticeProgressRing`.
struct NoticeProgressRing: View {
    let progress: Double?
    let tint: Color

    var body: some View {
        ZStack {
            if let progress, progress > 0 {
                Circle()
                    .stroke(Color.primary.opacity(0.14), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: CGFloat(min(1, max(0.04, progress))))
                    .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.12), value: progress)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
            }
        }
        .frame(width: 18, height: 18)
        .padding(.leading, 2)
    }
}

/// Unified workspace notice overlay (Build 2061 style): renders interactive application link
/// approvals with highest priority, falling back to non-modal app update notices, and then to
/// what the install waits for after an update (`InstallCatchUpNotice`): an app update that is
/// ready relaunches the app anyway, and the launch that follows catches the rest up. A tab on
/// screen whose agent did not start (`AgentCommandNoticeView`) comes before the updates.
struct WorkspaceNoticeHost: View {
    @ObservedObject var applicationLinks: ApplicationLinkController
    @ObservedObject var updater: FugueAppUpdater
    @ObservedObject var catchUp: InstallCatchUpController = .shared
    @ObservedObject var model: WorkspaceModel
    let dark: Bool
    var position = NotificationPosition.bottomRight
    let restoreFocus: () -> Void

    var body: some View {
        if applicationLinks.notice != nil {
            ApplicationLinkNoticeView(
                controller: applicationLinks,
                dark: dark,
                isTop: position.isTop,
                restoreFocus: restoreFocus
            )
        } else if let pane = model.currentTab.flatMap({ model.panes[$0.focused] }) {
            AgentCommandNoticeHost(pane: pane, model: model, dark: dark, isTop: position.isTop, restoreFocus: restoreFocus) { updates }
        } else {
            updates
        }
    }

    @ViewBuilder private var updates: some View {
        if updater.visibleNoticePhase == nil, !catchUp.visibleNotices.isEmpty {
            InstallCatchUpNoticeView(
                controller: catchUp,
                dark: dark,
                position: position,
                restoreFocus: restoreFocus
            )
        } else {
            AppUpdateNoticeView(
                updater: updater,
                dark: dark,
                isTop: position.isTop,
                restoreFocus: restoreFocus
            )
        }
    }
}

/// The capsules for what the install waits for after an update: the app's own relaunch and the
/// server's restart (`InstallCatchUpNotice` decides what they say and offer). The same capsule
/// as `AppUpdateNoticeView`, never a dialog. Two stand one above the other; once the one at the
/// window's edge is gone, the other takes its place. Fugue Agents shows its own in the same look
/// (`DeckUpdateBanners`): change the two together.
struct InstallCatchUpNoticeView: View {
    @ObservedObject var controller: InstallCatchUpController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    let dark: Bool
    var position = NotificationPosition.bottomRight
    let restoreFocus: () -> Void

    private var theme: TerminalTheme {
        TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance)
    }

    var body: some View {
        let notices = controller.visibleNotices
        let side = position.alignment.horizontal
        VStack(alignment: side, spacing: 8) {
            ForEach(position.isTop ? notices : notices.reversed(), id: \.subject) { notice in
                content(for: notice, nearestTheEdge: notice == notices.first)
                    // The controller takes one thing at a time.
                    .disabled(controller.work != nil)
                    .padding(12)
                    .foregroundStyle(theme.foreground)
                    .background(theme.raisedSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.border, lineWidth: 1))
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                    .frame(maxWidth: 640, alignment: Alignment(horizontal: side, vertical: .center))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("workspace-catch-up-notice")
                    .transition(.opacity.combined(with: .move(edge: position.isTop ? .top : .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.92), value: notices.map(\.kind))
    }

    private func content(for notice: InstallCatchUpNotice, nearestTheEdge: Bool) -> some View {
        HStack(spacing: 10) {
            if notice.kind == .working {
                NoticeProgressRing(progress: nil, tint: theme.accentSolid)
            } else {
                Image(systemName: notice.symbol)
                    .font(.system(size: 16))
                    .foregroundStyle(theme.accentSolid)
                    .padding(.leading, 3)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(L(notice.title))
                    .font(.system(size: 12, weight: .medium))
                if let detail = notice.detail {
                    Text(L(detail))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: 260, alignment: .leading)
            ForEach(notice.actions, id: \.self) { action in
                Button(L(action.title)) {
                    controller.run(action)
                    restoreFocus()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: action.isProminent ? .medium : .regular))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    (action.isProminent ? theme.accentSolid.opacity(0.18) : Color.primary.opacity(0.055)),
                    in: Capsule()
                )
                .fixedSize()
                .accessibilityIdentifier(action.isProminent ? "fugue-catch-up-primary" : "fugue-catch-up-secondary")
            }
            if notice.canBeDismissed {
                // ⇧⌘. closes the one nearest the edge.
                ChromeButton("xmark", nearestTheEdge ? "Dismiss notice (⇧⌘.)" : "Dismiss Notice", size: 11,
                             tip: ShortcutTip("Dismiss Notice", shortcut: nearestTheEdge ? "⇧⌘." : "")) {
                    controller.dismissNotice(notice.kind)
                    restoreFocus()
                }
            }
        }
    }
}

/// Non-modal capsule notice for Sparkle auto-updates (Build 2061 interaction & copy).
struct AppUpdateNoticeView: View {
    @ObservedObject var updater: FugueAppUpdater
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    let dark: Bool
    var isTop = false
    let restoreFocus: () -> Void

    private var theme: TerminalTheme {
        TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance)
    }

    var body: some View {
        Group {
            if let phase = updater.visibleNoticePhase {
                content(for: phase)
                    .padding(12)
                    .foregroundStyle(theme.foreground)
                    .background(theme.raisedSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.border, lineWidth: 1))
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                    .frame(maxWidth: 560, alignment: .trailing)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("workspace-update-notice")
                    .transition(.opacity.combined(with: .move(edge: isTop ? .top : .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.92), value: updater.visibleNoticePhase?.statusKey)
    }

    @ViewBuilder
    private func content(for phase: AppUpdatePhase) -> some View {
        switch phase {
        case .checking:
            HStack(spacing: 10) {
                NoticeProgressRing(progress: nil, tint: theme.accentSolid)
                Text(L("Checking for updates"))
                    .font(.system(size: 12, weight: .medium))
                dismissButton
            }

        case .upToDate(let version, let build):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.accentSolid)
                    .padding(.leading, 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Fugue Is Up to Date"))
                        .font(.system(size: 12, weight: .medium))
                    Text(L(format: "Version %@ (%@)", version, build))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                }
                dismissButton
            }

        case .available(let version, let build, let summary):
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.accentSolid)
                    .padding(.leading, 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Fugue Update Available"))
                        .font(.system(size: 12, weight: .medium))
                    Text(summary ?? L(format: "Version %@ (%@)", version, build))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }.frame(maxWidth: 240, alignment: .leading)
                noticeButton(L("Download Update"), prominent: true) {
                    updater.downloadUpdate()
                    restoreFocus()
                }
                .accessibilityIdentifier("fugue-update-primary")
                dismissButton
            }

        case .pausedNetwork(let reason, let version, let build):
            HStack(spacing: 10) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)
                    .padding(.leading, 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L(reason.subtitle))
                        .font(.system(size: 12, weight: .medium))
                    Text(L(format: "Version %@ (%@)", version, build))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                }.frame(maxWidth: 230, alignment: .leading)
                noticeButton(L("Continue Download"), prominent: true) {
                    updater.continueDownload()
                    restoreFocus()
                }
                .accessibilityIdentifier("fugue-update-primary")
                dismissButton
            }

        case .downloading(_, _, let received, let expected):
            let fraction: Double? = expected > 0 ? Double(received) / Double(expected) : nil
            HStack(spacing: 10) {
                NoticeProgressRing(progress: fraction, tint: theme.accentSolid)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Downloading update"))
                        .font(.system(size: 12, weight: .medium))
                    Text(Self.byteProgressLabel(received: received, expected: expected))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                        .monospacedDigit()
                }
                dismissButton
            }

        case .preparing(_, _, let progress):
            HStack(spacing: 10) {
                NoticeProgressRing(progress: progress > 0 ? progress : nil, tint: theme.accentSolid)
                Text(L("Preparing update"))
                    .font(.system(size: 12, weight: .medium))
            }

        case .readyToInstall:
            HStack(spacing: 10) {
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.accentSolid)
                    .padding(.leading, 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Restart to Update Fugue"))
                        .font(.system(size: 12, weight: .medium))
                    Text(L("Your terminal tabs won't be lost"))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                }.frame(maxWidth: 210, alignment: .leading)
                noticeButton(L("Relaunch to Update"), prominent: true) {
                    _ = updater.installUpdateNow()
                }
                .help(L("Install Update") + " (⇧⌘U)")
                .accessibilityIdentifier("fugue-update-primary")
                dismissButton
            }

        case .installing:
            HStack(spacing: 10) {
                NoticeProgressRing(progress: nil, tint: theme.accentSolid)
                Text(L("Installing update"))
                    .font(.system(size: 12, weight: .medium))
            }

        case .error(let message, _):
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)
                    .padding(.leading, 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Fugue Update Failed"))
                        .font(.system(size: 12, weight: .medium))
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(message)
                }.frame(maxWidth: 240, alignment: .leading)
                noticeButton(L("Retry"), prominent: false) {
                    updater.retry()
                    restoreFocus()
                }
                .accessibilityIdentifier("fugue-update-primary")
                dismissButton
            }

        case .idle:
            EmptyView()
        }
    }

    private var dismissButton: some View {
        ChromeButton("xmark", "Dismiss notice (⇧⌘.)", size: 11, tip: ShortcutTip("Dismiss Notice", shortcut: "⇧⌘.")) {
            updater.dismissNotice()
            restoreFocus()
        }
    }

    private func noticeButton(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: prominent ? .medium : .regular))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                (prominent ? theme.accentSolid.opacity(0.18) : Color.primary.opacity(0.055)),
                in: Capsule()
            )
            .fixedSize()
    }

    private static func byteProgressLabel(received: UInt64, expected: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB]
        let rec = formatter.string(fromByteCount: Int64(received))
        if expected > 0 {
            let exp = formatter.string(fromByteCount: Int64(expected))
            return "\(rec) / \(exp)"
        }
        return rec
    }
}
