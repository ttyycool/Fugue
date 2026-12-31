import SwiftUI

/// Compact live `/goal` status banner shown above Deck's composer whenever the current
/// conversation has an active, paused, or completed long-running goal.
struct DeckGoalBannerView: View {
    let goal: DeckGoalState
    let palette: DeckPalette
    var onResume: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    @State private var expanded = false

    private var statusColor: Color {
        switch goal.status {
        case .active: return palette.accent
        case .paused: return palette.amber
        case .complete: return palette.green
        }
    }

    private var statusIcon: String {
        switch goal.status {
        case .active: return "target"
        case .paused: return "pause.circle.fill"
        case .complete: return "checkmark.circle.fill"
        }
    }

    private var statusLabel: String {
        switch goal.status {
        case .active: return "Goal 进行中"
        case .paused: return "Goal 已暂停"
        case .complete: return "Goal 已完成"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: statusIcon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(statusColor)
                Text(statusLabel)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(statusColor)
                if let duration = goal.duration_label, !duration.isEmpty {
                    Text(duration)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(palette.pillBg, in: Capsule())
                }
                Spacer(minLength: 8)
                if goal.status == .paused, let onResume {
                    Button {
                        onResume()
                    } label: {
                        Text("继续目标")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(palette.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                if !goal.objective.isEmpty, goal.objective.count > 90 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgTertiary)
                    }
                    .buttonStyle(.plain)
                }
                if goal.status == .complete, let onDismiss {
                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            if !goal.objective.isEmpty {
                Text(goal.objective)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .onTapGesture {
                        if goal.objective.count > 90 {
                            withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                        }
                    }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.raisedBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(statusColor)
                .frame(width: 3)
                .padding(.vertical, 7)
                .padding(.leading, 5)
        }
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.border, lineWidth: 1))
    }
}
