import SwiftUI

/// What Deck says after an update of the install (`DeckInstallWatch`), in the Terminal's update
/// capsule (`InstallCatchUpNoticeView` in apps/macos/Sources/Terminal/WorkspaceNoticeView.swift): the same
/// layout, sizes, wording and order. Change the two together.
enum DeckUpdateNotice: Equatable {
    /// Deck's own bundle was replaced; this Deck still runs the old build. Reopening ends nothing
    /// (the terminals live in the server).
    case appReplaced
    /// This Mac's server is behind the install.
    case serverUpdate(DeckInstallWatch.ServerUpdate.Restart)
    /// The server is being restarted; no buttons.
    case restartingServer

    /// The notices to show, the one nearest the window's edge first: Deck's own, then the
    /// server's, as in the Terminal. Empty when nothing waits or the user closed them.
    @MainActor
    static func visible(_ watch: DeckInstallWatch) -> [DeckUpdateNotice] {
        var notices: [DeckUpdateNotice] = []
        if watch.showsAppBanner { notices.append(.appReplaced) }
        if watch.restartingServer {
            notices.append(.restartingServer)
        } else if let update = watch.serverUpdate {
            notices.append(.serverUpdate(update.restart))
        }
        return notices
    }

    /// What a notice is about. The server's stays the same capsule while its restart runs.
    enum Subject { case app, server }
    var subject: Subject { self == .appReplaced ? .app : .server }

    var title: String {
        switch self {
        case .appReplaced: return "Fugue Agents 已更新"
        case .serverUpdate: return "Fugue Server 更新已就绪"
        case .restartingServer: return "正在重启 Fugue Server…"
        }
    }

    var detail: String? {
        switch self {
        case .appReplaced: return "重新打开后生效，终端会继续运行"
        case .serverUpdate(.waitsForAgents): return "终端会保持运行。等所有 agent 都空闲后会自动重启"
        case .serverUpdate(.keepsTerminals): return "重启后生效，终端会继续运行"
        case .serverUpdate(.reopensTerminals): return "重启会关闭终端，随后恢复"
        case .serverUpdate(.closesTerminals): return "重启会关闭其中的终端"
        case .restartingServer: return nil
        }
    }

    /// Nil shows a spinner.
    var symbol: String? {
        switch self {
        case .appReplaced: return "shippingbox.fill"
        case .serverUpdate: return "server.rack"
        case .restartingServer: return nil
        }
    }

    var action: String? {
        switch self {
        case .appReplaced: return "立即重新打开"
        case .serverUpdate: return "立即重启"
        case .restartingServer: return nil
        }
    }

    var accessibilityID: String { self == .appReplaced ? "deck.update.app" : "deck.update.server" }
}

/// The capsules, floating over the window where the Terminal shows its own (`DeckNoticePosition`)
/// instead of taking a row of the layout. Two stand one above the other; once the one at the
/// window's edge is gone, the other takes its place. Put on the window with `deckUpdateNotices`.
struct DeckUpdateBanners: View {
    let watch: DeckInstallWatch
    let palette: DeckPalette
    /// Counts the times Deck came forward: the Terminal's setting is read again then.
    @State private var activations = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let notices = DeckUpdateNotice.visible(watch)
        let _ = activations
        let position = notices.isEmpty ? .standard : watch.environment.noticePosition()
        DeckNoticeLayout(position: position) {
            ForEach(notices, id: \.subject) { notice in
                DeckUpdateBanner(notice: notice, palette: palette, onAction: { act(on: notice) }, onClose: { close(notice) })
                    // Reopening Deck would end the restart half way.
                    .disabled(notice == .appReplaced && watch.restartingServer)
                    .transition(.opacity.combined(with: .move(edge: position.isTop ? .top : .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.92), value: notices)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !notices.isEmpty { activations &+= 1 }
        }
    }

    private func act(on notice: DeckUpdateNotice) {
        switch notice {
        case .appReplaced: watch.reopenNow()
        case .serverUpdate: Task { await watch.updateServerNow() }
        case .restartingServer: break
        }
    }

    private func close(_ notice: DeckUpdateNotice) {
        switch notice {
        case .appReplaced: watch.dismissAppBanner()
        case .serverUpdate: watch.dismissServerBanner()
        case .restartingServer: break
        }
    }
}

struct DeckUpdateBanner: View {
    let notice: DeckUpdateNotice
    let palette: DeckPalette
    let onAction: () -> Void
    let onClose: () -> Void
    @State private var closeHovered = false

    var body: some View {
        HStack(spacing: 10) {
            if let symbol = notice.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 16))
                    .foregroundStyle(palette.accent)
                    .padding(.leading, 3)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                    .frame(width: 18, height: 18)
                    .padding(.leading, 2)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title)
                    .font(.system(size: 12, weight: .medium))
                if let detail = notice.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                }
            }
            if let action = notice.action {
                Button(action: onAction) {
                    Text(action)
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(palette.accent.opacity(0.18), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(closeHovered ? 0.07 : 0)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { closeHovered = $0 }
                .deckHelp("关闭提醒")
                .accessibilityLabel("关闭提醒")
            }
        }
        .padding(12)
        .foregroundStyle(palette.fg)
        .background(palette.raisedBg, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(notice.accessibilityID)
    }
}
