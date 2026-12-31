import AppKit
import SwiftUI

/// Centralized T3 Code-inspired design tokens and shared macOS studio micro-components.
public struct DeckPalette {
    /// The band over the conversation and the inspector: 8 pt of title bar, then a 36 pt row
    /// laid out as the terminal's pane header in its sidebar layout, its content centred 25 pt
    /// below the window top with the traffic lights and the sidebar's toolbar
    /// (`DeckWindowChromeGeometry.header*`). The columns' content starts under it, 44 pt down,
    /// where the terminal's starts under its pane header.
    public static let topChromeHeight: CGFloat = 44

    public let isDark: Bool
    public let canvasBg: Color
    public let sidebarBg: Color
    public let inspectorBg: Color
    public let composerBg: Color
    public let cardBg: Color
    public let raisedBg: Color
    public let userBubbleBg: Color
    public let codeBg: Color
    public let codeHeaderBg: Color
    public let hoverBg: Color
    public let selectedBg: Color
    public let pillBg: Color
    public let border: Color
    public let borderStrong: Color
    public let fg: Color
    public let fgSecondary: Color
    public let fgTertiary: Color
    public let primaryButtonBg: Color
    public let primaryButtonFg: Color
    public let accent: Color
    public let accentSoft: Color
    public let green: Color
    public let amber: Color
    public let red: Color
    public let terminalBg: Color
    public let terminalFg: Color
    public let diffAddBg: Color
    public let diffAddGutter: Color
    public let diffDelBg: Color
    public let diffDelGutter: Color
    public let diffHunkBg: Color
    public let diffHunkFg: Color
    public let syntaxKeyword: Color
    public let syntaxType: Color
    public let syntaxString: Color
    public let syntaxNumber: Color
    public let syntaxComment: Color

    public static let dark = DeckPalette(
        isDark: true,
        canvasBg: Color(red: 0.039, green: 0.041, blue: 0.047),         // #0A0A0C Obsidian
        sidebarBg: Color(red: 0.063, green: 0.067, blue: 0.075),        // #101113
        inspectorBg: Color(red: 0.055, green: 0.059, blue: 0.067),      // #0E0F11
        composerBg: Color(red: 0.086, green: 0.090, blue: 0.102),       // #16171A
        cardBg: Color(red: 0.078, green: 0.082, blue: 0.094),           // #141518
        raisedBg: Color(red: 0.110, green: 0.114, blue: 0.133),         // #1C1D22
        userBubbleBg: Color(red: 0.106, green: 0.110, blue: 0.125),     // #1B1C20
        codeBg: Color(red: 0.067, green: 0.071, blue: 0.082),           // #111215
        codeHeaderBg: Color(red: 0.086, green: 0.090, blue: 0.106),     // #16171B
        hoverBg: Color.white.opacity(0.055),
        selectedBg: Color.white.opacity(0.09),
        pillBg: Color.white.opacity(0.06),
        border: Color.white.opacity(0.075),
        borderStrong: Color.white.opacity(0.145),
        fg: Color(red: 0.953, green: 0.957, blue: 0.965),               // #F3F4F6
        fgSecondary: Color(red: 0.612, green: 0.639, blue: 0.686),      // #9CA3AF
        fgTertiary: Color(red: 0.420, green: 0.447, blue: 0.502),       // #6B7280
        primaryButtonBg: Color(red: 0.953, green: 0.957, blue: 0.965),  // Monochrome crisp CTA
        primaryButtonFg: Color(red: 0.039, green: 0.041, blue: 0.047),
        accent: Color(red: 0.376, green: 0.647, blue: 0.980),           // #60A5FA
        accentSoft: Color(red: 0.376, green: 0.647, blue: 0.980).opacity(0.14),
        green: Color(red: 0.204, green: 0.827, blue: 0.600),            // #34D399
        amber: Color(red: 0.984, green: 0.749, blue: 0.141),            // #FBBF24
        red: Color(red: 0.973, green: 0.443, blue: 0.443),              // #F87171
        terminalBg: Color(red: 0.035, green: 0.039, blue: 0.047),       // #090A0C
        terminalFg: Color(red: 0.898, green: 0.906, blue: 0.922),
        diffAddBg: Color(red: 0.133, green: 0.773, blue: 0.369).opacity(0.12),
        diffAddGutter: Color(red: 0.133, green: 0.773, blue: 0.369).opacity(0.24),
        diffDelBg: Color(red: 0.937, green: 0.267, blue: 0.267).opacity(0.13),
        diffDelGutter: Color(red: 0.937, green: 0.267, blue: 0.267).opacity(0.25),
        diffHunkBg: Color(red: 0.376, green: 0.647, blue: 0.980).opacity(0.10),
        diffHunkFg: Color(red: 0.576, green: 0.773, blue: 0.992),
        syntaxKeyword: Color(red: 0.824, green: 0.659, blue: 0.996),
        syntaxType: Color(red: 0.494, green: 0.827, blue: 0.988),
        syntaxString: Color(red: 0.525, green: 0.937, blue: 0.675),
        syntaxNumber: Color(red: 0.992, green: 0.729, blue: 0.455),
        syntaxComment: Color(red: 0.455, green: 0.486, blue: 0.545)
    )

    public static let light = DeckPalette(
        isDark: false,
        canvasBg: Color(red: 0.988, green: 0.988, blue: 0.992),         // #FCFCFD Paper
        sidebarBg: Color(red: 0.961, green: 0.965, blue: 0.973),        // #F5F6F8 Zinc
        inspectorBg: Color(red: 0.973, green: 0.976, blue: 0.984),      // #F8F9FB
        composerBg: Color.white,
        cardBg: Color(red: 0.969, green: 0.973, blue: 0.980),           // #F7F8FA
        raisedBg: Color.white,
        userBubbleBg: Color(red: 0.937, green: 0.937, blue: 0.949),     // #EFEFF2
        codeBg: Color(red: 0.969, green: 0.973, blue: 0.980),
        codeHeaderBg: Color(red: 0.945, green: 0.949, blue: 0.961),
        hoverBg: Color.black.opacity(0.045),
        selectedBg: Color.black.opacity(0.075),
        pillBg: Color.black.opacity(0.05),
        border: Color.black.opacity(0.08),
        borderStrong: Color.black.opacity(0.16),
        fg: Color(red: 0.067, green: 0.075, blue: 0.094),               // #111318
        fgSecondary: Color(red: 0.322, green: 0.345, blue: 0.400),      // #525866
        fgTertiary: Color(red: 0.545, green: 0.573, blue: 0.627),       // #8B92A0
        primaryButtonBg: Color(red: 0.078, green: 0.082, blue: 0.094),  // Monochrome crisp CTA
        primaryButtonFg: Color.white,
        accent: Color(red: 0.145, green: 0.388, blue: 0.922),           // #2563EB
        accentSoft: Color(red: 0.145, green: 0.388, blue: 0.922).opacity(0.11),
        green: Color(red: 0.086, green: 0.639, blue: 0.290),            // #16A34A
        amber: Color(red: 0.851, green: 0.467, blue: 0.024),            // #D97706
        red: Color(red: 0.863, green: 0.149, blue: 0.149),              // #DC2626
        terminalBg: Color(red: 0.976, green: 0.980, blue: 0.984),       // #F9FAFB
        terminalFg: Color(red: 0.094, green: 0.102, blue: 0.125),
        diffAddBg: Color(red: 0.086, green: 0.639, blue: 0.290).opacity(0.09),
        diffAddGutter: Color(red: 0.086, green: 0.639, blue: 0.290).opacity(0.18),
        diffDelBg: Color(red: 0.863, green: 0.149, blue: 0.149).opacity(0.09),
        diffDelGutter: Color(red: 0.863, green: 0.149, blue: 0.149).opacity(0.18),
        diffHunkBg: Color(red: 0.145, green: 0.388, blue: 0.922).opacity(0.07),
        diffHunkFg: Color(red: 0.118, green: 0.306, blue: 0.847),
        syntaxKeyword: Color(red: 0.569, green: 0.165, blue: 0.780),
        syntaxType: Color(red: 0.055, green: 0.455, blue: 0.565),
        syntaxString: Color(red: 0.086, green: 0.522, blue: 0.243),
        syntaxNumber: Color(red: 0.761, green: 0.369, blue: 0.039),
        syntaxComment: Color(red: 0.510, green: 0.541, blue: 0.600)
    )

    public static func forDark(_ dark: Bool) -> DeckPalette {
        dark ? .dark : .light
    }
}

// MARK: - Window Chrome & Native Drag Handle

public struct DeckWindowConfigurator: NSViewRepresentable {
    public let isDark: Bool
    public let backgroundColor: Color

    public init(isDark: Bool, backgroundColor: Color) {
        self.isDark = isDark
        self.backgroundColor = backgroundColor
    }

    public func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            apply(to: view.window)
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            apply(to: nsView.window)
        }
    }

    private func apply(to window: NSWindow?) {
        guard let window else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.isMovableByWindowBackground = false
        let appAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if NSApp.appearance?.name != appAppearance?.name {
            NSApp.appearance = appAppearance
        }
        window.appearance = appAppearance
        window.backgroundColor = NSColor(backgroundColor)
    }
}

/// Transparent background area allowing native macOS window dragging inside top bars
/// without interfering with child SwiftUI buttons or text selection in the canvas.
public struct DeckWindowDragArea: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSView {
        DraggableHeaderNSView()
    }

    public func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DraggableHeaderNSView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.zoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

// MARK: - Resizable Hairline Divider

public struct DeckResizableDivider: View {
    public enum Orientation {
        case vertical   // left/right panels
        case horizontal // top/bottom terminal drawer
    }

    /// The room the divider takes between two panels (its line is 1 pt, the rest is grab area).
    public static let thickness: CGFloat = 7

    let orientation: Orientation
    @Binding var dimension: CGFloat
    let direction: CGFloat
    /// Asked for at each step of a drag: a limit may depend on the window's width.
    let range: () -> ClosedRange<CGFloat>
    let palette: DeckPalette
    var showsLine: Bool = true
    /// Where the line sits in the grab area: centred between two panels, or on the edge of the
    /// panel the divider lies over.
    var lineAlignment: Alignment = .center
    let onCommit: () -> Void

    @State private var isHovered = false
    @State private var dragStartDimension: CGFloat?

    public init(
        orientation: Orientation,
        dimension: Binding<CGFloat>,
        direction: CGFloat = 1,
        range: @escaping @autoclosure () -> ClosedRange<CGFloat>,
        palette: DeckPalette,
        showsLine: Bool = true,
        lineAlignment: Alignment = .center,
        onCommit: @escaping () -> Void
    ) {
        self.showsLine = showsLine
        self.lineAlignment = lineAlignment
        self.orientation = orientation
        self._dimension = dimension
        self.direction = direction
        self.range = range
        self.palette = palette
        self.onCommit = onCommit
    }

    public var body: some View {
        ZStack(alignment: lineAlignment) {
            Color.clear
            Rectangle()
                .fill(!showsLine ? Color.clear : isDraggingOrHovered ? palette.accent.opacity(0.45) : palette.border)
                .frame(
                    width: orientation == .vertical ? (isDraggingOrHovered ? 2 : 1) : nil,
                    height: orientation == .horizontal ? (isDraggingOrHovered ? 2 : 1) : nil
                )
        }
        .frame(
            width: orientation == .vertical ? Self.thickness : nil,
            height: orientation == .horizontal ? Self.thickness : nil
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                (orientation == .vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartDimension == nil {
                        dragStartDimension = dimension
                    }
                    let base = dragStartDimension ?? dimension
                    let delta = (orientation == .vertical ? value.translation.width : value.translation.height) * direction
                    let limits = range()
                    dimension = min(max(base + delta, limits.lowerBound), limits.upperBound)
                }
                .onEnded { _ in
                    dragStartDimension = nil
                    onCommit()
                }
        )
    }

    private var isDraggingOrHovered: Bool {
        isHovered || dragStartDimension != nil
    }
}

// MARK: - Reusable Micro-Components

public struct DeckIconButton: View {
    let systemImage: String
    let palette: DeckPalette
    var isActive: Bool = false
    var size: CGFloat = 28
    var iconSize: CGFloat = 12.5
    var helpText: String = ""
    let action: () -> Void

    @State private var hovered = false

    public init(
        systemImage: String,
        palette: DeckPalette,
        isActive: Bool = false,
        size: CGFloat = 28,
        iconSize: CGFloat = 12.5,
        helpText: String = "",
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.palette = palette
        self.isActive = isActive
        self.size = size
        self.iconSize = iconSize
        self.helpText = helpText
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(isActive ? palette.fg : (hovered ? palette.fg : palette.fgSecondary))
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isActive ? palette.selectedBg : (hovered ? palette.hoverBg : Color.clear))
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .deckHelp(helpText)
    }
}

public struct DeckKeyCap: View {
    let text: String
    let palette: DeckPalette

    public init(_ text: String, palette: DeckPalette) {
        self.text = text
        self.palette = palette
    }

    public var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(palette.fgTertiary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(palette.border, lineWidth: 1))
    }
}

public struct DeckDiffStatPill: View {
    let stat: DeckDiffStat
    let palette: DeckPalette
    var compact: Bool = true

    public init(stat: DeckDiffStat, palette: DeckPalette, compact: Bool = true) {
        self.stat = stat
        self.palette = palette
        self.compact = compact
    }

    public var body: some View {
        if !stat.isEmpty {
            HStack(spacing: compact ? 3 : 5) {
                if stat.additions > 0 {
                    Text("+\(stat.additions)")
                        .foregroundStyle(palette.green)
                }
                if stat.deletions > 0 {
                    Text("-\(stat.deletions)")
                        .foregroundStyle(palette.red)
                }
            }
            .font(.system(size: compact ? 10.5 : 11, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

public struct DeckTextField: View {
    let placeholder: String
    @Binding var text: String
    let palette: DeckPalette
    var isMonospace: Bool = false
    var isSecure: Bool = false
    /// When `onSubmit` is provided, controls whether plain Return submits or requires ⌘+Return.
    var sendShortcut: DeckSendShortcut = .enter
    /// Return / ⌘+Return in the field, when it is not confirming an input method's composition.
    var onSubmit: (() -> Void)?

    @FocusState private var focused: Bool
    @State private var appKitFocused: Bool = false

    public init(
        _ placeholder: String,
        text: Binding<String>,
        palette: DeckPalette,
        isMonospace: Bool = false,
        isSecure: Bool = false,
        sendShortcut: DeckSendShortcut = .enter,
        onSubmit: (() -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.palette = palette
        self.isMonospace = isMonospace
        self.isSecure = isSecure
        self.sendShortcut = sendShortcut
        self.onSubmit = onSubmit
    }

    private var isFieldFocused: Bool {
        (onSubmit != nil && !isSecure) ? appKitFocused : focused
    }

    public var body: some View {
        Group {
            if let onSubmit, !isSecure {
                DeckSubmitTextFieldRepresentable(
                    placeholder: placeholder,
                    text: $text,
                    isFocused: $appKitFocused,
                    palette: palette,
                    isMonospace: isMonospace,
                    sendShortcut: sendShortcut,
                    onSubmit: onSubmit
                )
            } else if let onSubmit {
                SecureField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: isMonospace ? .monospaced : .default))
                    .foregroundStyle(palette.fg)
                    .focused($focused)
                    .onSubmit(onSubmit)
            } else {
                Group {
                    if isSecure {
                        SecureField(placeholder, text: $text)
                    } else {
                        TextField(placeholder, text: $text)
                    }
                }
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: isMonospace ? .monospaced : .default))
                .foregroundStyle(palette.fg)
                .focused($focused)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
        .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isFieldFocused ? palette.accent : palette.borderStrong, lineWidth: isFieldFocused ? 1.5 : 1)
        )
    }
}

/// AppKit `NSTextField` backing `DeckTextField` when `onSubmit` is set (agent question cards):
/// respects `sendShortcut` (plain Return vs ⌘+Return) and active CJK IME marked text.
fileprivate struct DeckSubmitTextFieldRepresentable: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    let palette: DeckPalette
    let isMonospace: Bool
    let sendShortcut: DeckSendShortcut
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> DeckSubmitNSTextField {
        let field = DeckSubmitNSTextField()
        field.delegate = context.coordinator
        field.coordinator = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        applyAppearance(to: field)
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: DeckSubmitNSTextField, context: Context) {
        context.coordinator.parent = self
        applyAppearance(to: field)
        // Do not clobber uncommitted IME text while the user is composing.
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true {
            return
        }
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DeckSubmitNSTextField, context: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize
        let height = max(16, intrinsic.height.isFinite ? intrinsic.height : 16)
        let width = proposal.width ?? max(120, intrinsic.width.isFinite ? intrinsic.width : 120)
        return CGSize(width: width, height: height)
    }

    private func applyAppearance(to field: DeckSubmitNSTextField) {
        let font = isMonospace
            ? NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
            : NSFont.systemFont(ofSize: 12.5, weight: .regular)
        if field.font != font { field.font = font }
        let color = NSColor(palette.fg)
        if field.textColor != color { field.textColor = color }
        let placeholderColor = NSColor(palette.fgTertiary)
        let currentPlaceholder = field.placeholderAttributedString
        let currentPlaceholderColor: NSColor? = (currentPlaceholder?.length ?? 0) > 0
            ? currentPlaceholder?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            : nil
        if field.placeholderString != placeholder || currentPlaceholderColor != placeholderColor {
            field.placeholderAttributedString = NSAttributedString(
                string: placeholder,
                attributes: [
                    .font: font,
                    .foregroundColor: placeholderColor
                ]
            )
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: DeckSubmitTextFieldRepresentable

        init(_ parent: DeckSubmitTextFieldRepresentable) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = true
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = false
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let value = field.stringValue
            if parent.text != value {
                parent.text = value
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
            if textView.hasMarkedText() { return false }

            let mods: NSEvent.ModifierFlags
            if let event = NSApp.currentEvent, event.type == .keyDown, DeckSendShortcut.isReturnKeyCode(event.keyCode) {
                mods = event.modifierFlags
            } else {
                mods = []
            }
            switch parent.sendShortcut.singleLineReplyReturnAction(
                keyCode: 36,
                modifiers: mods,
                hasMarkedText: false
            ) {
            case .submit:
                let current = textView.string
                if parent.text != current { parent.text = current }
                parent.onSubmit()
                return true
            case .ignore:
                return true
            case .passThrough:
                return false
            }
        }

        func handleCommandReturn(textView: NSTextView) {
            let current = textView.string
            if parent.text != current { parent.text = current }
            parent.onSubmit()
        }
    }
}

final class DeckSubmitNSTextField: NSTextField {
    fileprivate weak var coordinator: DeckSubmitTextFieldRepresentable.Coordinator?

    override var placeholderString: String? {
        get { super.placeholderString ?? placeholderAttributedString?.string }
        set { super.placeholderString = newValue }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let coord = coordinator,
              let editor = currentEditor() as? NSTextView,
              window?.firstResponder === editor,
              event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if mods == .command,
           coord.parent.sendShortcut.singleLineReplyReturnAction(
               keyCode: event.keyCode,
               modifiers: event.modifierFlags,
               hasMarkedText: editor.hasMarkedText()
           ) == .submit {
            coord.handleCommandReturn(textView: editor)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
