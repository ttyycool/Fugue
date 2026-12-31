import AppKit
import SwiftUI

/// Collapsible Bottom or Full-Pane Terminal View with true ANSI SGR color rendering,
/// direct PTY command input, compact micro-keycaps, and maximize/close controls.
public struct DeckTerminalView: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let showHeader: Bool

    @State private var rawInputDraft: String = ""

    private let quickKeys: [(label: String, seq: String, danger: Bool)] = [
        ("Esc", "\u{1B}", false),
        ("Tab", "\t", false),
        ("Ctrl+C", "\u{03}", true),
        ("Ctrl+D", "\u{04}", false),
        ("↑", "\u{1B}[A", false),
        ("↓", "\u{1B}[B", false),
        ("↵", "\r", false)
    ]

    public init(store: DeckStore, palette: DeckPalette, showHeader: Bool = true) {
        self.store = store
        self.palette = palette
        self.showHeader = showHeader
    }

    public var body: some View {
        VStack(spacing: 0) {
            if showHeader {
                terminalHeaderBar
            }

            // ANSI-Colored Viewport Output
            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if store.activeRawTerminalANSI.isEmpty {
                            Text("等待终端输出…")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(palette.fgTertiary)
                        } else {
                            Text(
                                DeckANSIParser.attributedString(
                                    from: store.activeRawTerminalANSI,
                                    defaultForeground: palette.terminalFg,
                                    defaultBackground: palette.terminalBg,
                                    isDark: palette.isDark
                                )
                            )
                            .font(.system(size: 12, design: .monospaced))
                            .lineSpacing(3)
                            .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    Color.clear.frame(height: 1).id("term-bottom")
                }
                .background(palette.terminalBg)
                .onChange(of: store.activeRawTerminalANSI.count) { _, _ in
                    proxy.scrollTo("term-bottom", anchor: .bottom)
                }
            }

            Rectangle().fill(palette.border).frame(height: 1)

            // Interactive Direct PTY Command Line + Micro Keycaps
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("$")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                    TextField("向终端直发命令或按键…", text: $rawInputDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.fg)
                        .onSubmit {
                            let cmd = rawInputDraft
                            rawInputDraft = ""
                            store.sendPrompt(cmd)
                        }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.border, lineWidth: 1))

                HStack(spacing: 4) {
                    ForEach(quickKeys, id: \.label) { item in
                        Button {
                            store.sendRawInput(item.seq)
                        } label: {
                            Text(item.label)
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(item.danger ? palette.red : palette.fgSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(palette.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(palette.sidebarBg)
        }
    }

    private var terminalHeaderBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                Text("Terminal")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fg)

                let prog = store.selectedBlock?.program_name ?? (store.activeLinkedTerminalLink != nil ? "Fugue Agents" : "")
                if !prog.isEmpty {
                    Text(prog)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(palette.pillBg, in: Capsule())
                }
            }

            Spacer()

            DeckIconButton(
                systemImage: "doc.on.doc",
                palette: palette,
                size: 24,
                iconSize: 10.5,
                helpText: "复制终端纯文本输出"
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(store.activeRawTerminal, forType: .string)
                store.showToast("已复制终端输出")
            }

            DeckIconButton(
                systemImage: store.centerMode == .terminal
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                palette: palette,
                size: 24,
                iconSize: 10.5,
                helpText: store.centerMode == .terminal ? "还原为对话分栏视图" : "全屏展开终端视图"
            ) {
                withAnimation(.easeInOut(duration: 0.16)) {
                    if store.centerMode == .terminal {
                        store.centerMode = .conversation
                        store.bottomTerminalVisible = true
                    } else {
                        store.centerMode = .terminal
                    }
                }
            }

            DeckIconButton(
                systemImage: "xmark",
                palette: palette,
                size: 24,
                iconSize: 10,
                helpText: "收起终端抽屉 (⌘J)"
            ) {
                withAnimation(.easeInOut(duration: 0.16)) {
                    store.centerMode = .conversation
                    store.bottomTerminalVisible = false
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(palette.sidebarBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.border).frame(height: 1)
        }
    }
}
