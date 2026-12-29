import SwiftUI

// MARK: - Quota Color Styling

enum DeckQuotaColor {
    static func barColor(usedPercent: Double, palette: DeckPalette) -> Color {
        if usedPercent >= 95.0 { return palette.red }
        if usedPercent >= 80.0 { return palette.amber }
        return palette.accent
    }

    static func badgeForeground(usedPercent: Double, palette: DeckPalette) -> Color {
        if usedPercent >= 95.0 { return palette.red }
        if usedPercent >= 80.0 { return palette.amber }
        return palette.fgTertiary
    }

    static func warningDotColor(maxUsedPercent: Double?, palette: DeckPalette) -> Color? {
        guard let pct = maxUsedPercent, pct >= 80.0 else { return nil }
        return pct >= 95.0 ? palette.red : palette.amber
    }
}

// MARK: - Composer Footer Quota Badge (beside the context window ring)

/// Compact account-quota indicator placed beside the composer context meter.
/// - Unsupported agents (TRAE, Cursor): renders nothing (`EmptyView`).
/// - Supported agents (Codex, Claude Code, Antigravity): shows all resolved windows in order
///   (e.g. `5h 18% · 7d 14%`, or `7d 3%` when the account only exposes a weekly window), or a
///   dimmed placeholder when no snapshot exists or all windows have reset.
/// - Recomputes countdowns and expiry locally every 60 seconds with zero network calls.
public struct DeckComposerQuotaBadge: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let nowProvider: () -> Date
    /// False in a narrow composer: the dot alone, its colour and tooltip as with the numbers.
    let showsNumbers: Bool

    public init(store: DeckStore, palette: DeckPalette) {
        self.init(store: store, palette: palette, nowProvider: Date.init)
    }

    init(store: DeckStore, palette: DeckPalette, showsNumbers: Bool = true, nowProvider: @escaping () -> Date = Date.init) {
        self.store = store
        self.palette = palette
        self.showsNumbers = showsNumbers
        self.nowProvider = nowProvider
    }

    public var body: some View {
        let agent = store.effectiveComposerAgent
        if store.showsAccountQuota(for: agent), !store.composerIsOnOwnAccount {
            TimelineView(.periodic(from: .now, by: 60.0)) { ctx in
                badgeContent(agent: agent, now: ctx.date)
            }
            .deckLiveHelp(above: true, refreshInterval: 1.0) {
                let now = nowProvider()
                let liveAgent = store.effectiveComposerAgent
                guard store.showsAccountQuota(for: liveAgent) else { return "" }
                let liveState = store.accountQuotaDisplayState(for: liveAgent, now: now)
                let liveNowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
                return liveState.tooltipText(nowMs: liveNowMs)
            }
        }
    }

    @ViewBuilder
    private func badgeContent(agent: DeckAgentPreset, now: Date) -> some View {
        let state = store.accountQuotaDisplayState(for: agent, now: now)
        switch state {
        case .unsupported:
            EmptyView()

        case .dimmed:
            let label = state.composerDimLabel ?? "额度 --"
            HStack(spacing: 4) {
                Circle()
                    .stroke(palette.fgTertiary.opacity(0.45), lineWidth: 1.5)
                    .frame(width: 7, height: 7)
                if showsNumbers {
                    Text(label)
                        .font(.system(size: 10.8, weight: .medium))
                        .foregroundStyle(palette.fgTertiary.opacity(0.65))
                        .monospacedDigit()
                }
            }
            .fixedSize()
            .padding(.horizontal, 6)
            .frame(height: 28)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(state.composerAccessibilityLabel ?? "\(agent.shortName) \(label)")

        case .active(_, let windows, _, _, _, _):
            if let tightest = state.tightestActiveWindow, !windows.isEmpty {
                let tint = DeckQuotaColor.barColor(usedPercent: tightest.usedPercent, palette: palette)
                HStack(spacing: 4.5) {
                    Circle()
                        .fill(tint.opacity(tightest.usedPercent >= 80 ? 0.95 : 0.72))
                        .frame(width: 6, height: 6)
                    if showsNumbers {
                        HStack(spacing: 3.5) {
                            ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                                if index > 0 {
                                    Text("·")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(palette.fgTertiary.opacity(0.6))
                                }
                                if window.isExpired {
                                    Text("\(window.label) 已重置")
                                        .font(.system(size: 10.8, weight: .medium))
                                        .foregroundStyle(palette.fgTertiary.opacity(0.65))
                                        .monospacedDigit()
                                } else {
                                    Text("\(window.label) \(window.roundedPercent)%")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(DeckQuotaColor.badgeForeground(usedPercent: window.usedPercent, palette: palette))
                                        .monospacedDigit()
                                }
                            }
                        }
                    }
                }
                .fixedSize()
                .padding(.horizontal, 6)
                .frame(height: 28)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityLabel(state.composerAccessibilityLabel ?? "\(agent.shortName) 账号额度")
            }
        }
    }
}

// MARK: - Model Picker Account Quota Footer (Column 2 bottom, under the model list)

/// Account quota panel docked at the bottom of the model picker's model list column when a
/// supported agent tab (`codex`, `claude`, `agy`) is selected.
/// - Unsupported agents render nothing (zero chrome, no divider).
/// - Antigravity updates its routed bucket immediately as the user switches models.
public struct DeckModelPickerQuotaFooter: View {
    @Bindable var store: DeckStore
    let agent: DeckAgentPreset
    let modelHint: String?
    let palette: DeckPalette
    let nowProvider: () -> Date

    public init(store: DeckStore, agent: DeckAgentPreset, modelHint: String? = nil, palette: DeckPalette) {
        self.init(store: store, agent: agent, modelHint: modelHint, palette: palette, nowProvider: Date.init)
    }

    init(
        store: DeckStore,
        agent: DeckAgentPreset,
        modelHint: String? = nil,
        palette: DeckPalette,
        nowProvider: @escaping () -> Date
    ) {
        self.store = store
        self.agent = agent
        self.modelHint = modelHint
        self.palette = palette
        self.nowProvider = nowProvider
    }

    public var body: some View {
        if store.showsAccountQuota(for: agent) {
            TimelineView(.periodic(from: .now, by: 60.0)) { ctx in
                footerContent(now: ctx.date)
            }
            .deckLiveHelp(above: false, refreshInterval: 1.0) {
                let now = nowProvider()
                let liveState = store.accountQuotaDisplayState(for: agent, modelHint: modelHint, now: now)
                let liveNowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
                return liveState.tooltipText(nowMs: liveNowMs)
            }
        }
    }

    @ViewBuilder
    private func footerContent(now: Date) -> some View {
        let state = store.accountQuotaDisplayState(for: agent, modelHint: modelHint, now: now)
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())

        switch state {
        case .unsupported:
            EmptyView()

        case .dimmed(_, let reason):
            let scopeLabel: String? = {
                if case .modelBucketUnavailable(let label, _) = reason { return label }
                return nil
            }()
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Circle()
                        .stroke(palette.fgTertiary.opacity(0.45), lineWidth: 1.4)
                        .frame(width: 6.5, height: 6.5)
                    Text(scopeLabel.map { "账号额度 · \($0)" } ?? "账号额度")
                        .font(.system(size: 10.2, weight: .medium))
                        .foregroundStyle(palette.fgTertiary.opacity(0.75))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(state.pickerDimMessage ?? "下次对话后更新")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgTertiary.opacity(0.68))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.sidebarBg.opacity(0.45))
            .overlay(alignment: .top) {
                Rectangle().fill(palette.border).frame(height: 1)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(agent.shortName) 账号额度：\(state.pickerDimMessage ?? "下次对话后更新")")

        case .active(_, let windows, let bucketLabel, let updatedAtMs, let planType, _):
            let scopeTag = bucketLabel ?? DeckQuotaFormatting.planDisplayLabel(planType)
            let updatedText = DeckQuotaFormatting.updatedAgo(updatedAtMs: updatedAtMs, nowMs: nowMs)
            let hasAnyReset = windows.contains { $0.resetCountdownText(nowMs: nowMs) != nil }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text(scopeTag.map { "账号额度 · \($0)" } ?? "账号额度")
                        .font(.system(size: 10.2, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text(updatedText)
                        .font(.system(size: 9.5))
                        .foregroundStyle(palette.fgTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }

                VStack(spacing: 4) {
                    ForEach(windows) { window in
                        quotaWindowRow(window, nowMs: nowMs, reserveResetWidth: hasAnyReset)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.sidebarBg.opacity(0.45))
            .overlay(alignment: .top) {
                Rectangle().fill(palette.border).frame(height: 1)
            }
            .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func quotaWindowRow(
        _ window: DeckQuotaResolvedWindow,
        nowMs: Int64,
        reserveResetWidth: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Text(window.label)
                .font(.system(size: 10.2, weight: .medium).monospacedDigit())
                .foregroundStyle(window.isExpired ? palette.fgTertiary.opacity(0.62) : palette.fgSecondary)
                .frame(width: 24, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.borderStrong.opacity(window.isExpired ? 0.55 : 0.9))
                    if !window.isExpired {
                        let ratio = CGFloat(min(1.0, max(0.0, window.usedPercent / 100.0)))
                        Capsule()
                            .fill(DeckQuotaColor.barColor(usedPercent: window.usedPercent, palette: palette))
                            .frame(width: max(ratio > 0 ? 3 : 0, geo.size.width * ratio))
                    }
                }
            }
            .frame(height: 4)

            if window.isExpired {
                Text("已重置")
                    .font(.system(size: 9.8, weight: .medium))
                    .foregroundStyle(palette.fgTertiary.opacity(0.68))
                    .fixedSize()
            } else {
                Text("\(window.roundedPercent)%")
                    .font(.system(size: 10.2, weight: .semibold).monospacedDigit())
                    .foregroundStyle(
                        window.usedPercent >= 80
                            ? DeckQuotaColor.barColor(usedPercent: window.usedPercent, palette: palette)
                            : palette.fg
                    )
                    .frame(minWidth: 28, alignment: .trailing)

                if let reset = window.resetCountdownText(nowMs: nowMs) {
                    Text(reset)
                        .font(.system(size: 9.8).monospacedDigit())
                        .foregroundStyle(palette.fgTertiary)
                        .lineLimit(1)
                        .frame(minWidth: 38, alignment: .trailing)
                        .fixedSize()
                } else if reserveResetWidth {
                    Color.clear
                        .frame(width: 38, height: 1)
                }
            }
        }
        .frame(height: 13)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            window.isExpired
                ? "\(window.label) 已重置"
                : "\(window.label) 已用 \(window.roundedPercent)%"
        )
    }
}
