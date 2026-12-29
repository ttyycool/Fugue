import AppKit
import ObjectiveC
import SwiftUI

// The building blocks of every Fugue Settings window: the Terminal app's Settings, Fugue Agents'
// Settings and the "Fugue Server" menu bar helper's Server Settings all draw their pages with
// these, so the three cannot drift apart.

/// Theme colours the Settings window hands to views that draw their own surfaces
/// (popovers, fields). Nil members mean "use the system colour" (Tint with theme off, and always
/// in Deck and the menu bar helper, which have no terminal theme).
public struct SettingsInk {
    public var background: Color?
    public var secondary: Color?
    public var field: Color?
    public init(background: Color? = nil, secondary: Color? = nil, field: Color? = nil) {
        self.background = background
        self.secondary = secondary
        self.field = field
    }
}

private struct SettingsInkKey: EnvironmentKey { static let defaultValue = SettingsInk() }

extension EnvironmentValues {
    public var settingsInk: SettingsInk {
        get { self[SettingsInkKey.self] }
        set { self[SettingsInkKey.self] = newValue }
    }
}

/// Detail lines inside Settings cards (Notifications, Integrations, Developer): Build 1853
/// sets them in 11 pt in the theme's secondary colour ((110,104,123) in Lavender Postcard).
public struct SettingsDetailText: ViewModifier {
    @Environment(\.settingsInk) private var ink
    public init() {}
    public func body(content: Content) -> some View {
        content
            .font(.system(size: 11))
            .foregroundStyle(ink.secondary.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
    }
}

/// A rule between rows of a Settings card: the text colour at 7 %, as the separators.
public struct SettingsCardRule: View {
    public init() {}
    public var body: some View {
        Rectangle()
            .fill(.primary.opacity(0.07))
            .frame(height: 1)
            .padding(.horizontal, 10)
    }
}

extension View {
    public func settingsDetail() -> some View { modifier(SettingsDetailText()) }
    /// Footnotes under Settings cards: 10 pt, the text colour at half strength.
    public func settingsFootnote() -> some View { font(.system(size: 10)).foregroundStyle(.secondary) }
}

/// Rounded container card shared across Settings pages.
public struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: () -> Content
    public init(@ViewBuilder content: @escaping () -> Content) { self.content = content }
    public var body: some View {
        VStack(spacing: 0, content: content)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Titled section wrapper with optional subtitle above one or more `SettingsCard`s, and an
/// optional accessory (a status line, a button) at the title's trailing edge.
public struct SettingsCardSection<Content: View, Accessory: View>: View {
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsLocalizer) private var localize
    let title: String
    var subtitle: String? = nil
    var spacing: CGFloat = 10
    @ViewBuilder let accessory: () -> Accessory
    @ViewBuilder let content: () -> Content

    public init(title: String, subtitle: String? = nil, spacing: CGFloat = 10,
                @ViewBuilder accessory: @escaping () -> Accessory, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.spacing = spacing
        self.accessory = accessory
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if Accessory.self == EmptyView.self {
                heading.padding(.horizontal, 10)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    heading
                    Spacer(minLength: 8)
                    accessory()
                }
                .padding(.horizontal, 10)
            }
            content()
        }
    }

    @ViewBuilder private var heading: some View {
        if let subtitle {
            VStack(alignment: .leading, spacing: 2) {
                Text(localize(title))
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(localize(subtitle)).settingsDetail()
            }
        } else {
            Text(localize(title))
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        }
    }
}

extension SettingsCardSection where Accessory == EmptyView {
    public init(title: String, subtitle: String? = nil, spacing: CGFloat = 10, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, spacing: spacing, accessory: { EmptyView() }, content: content)
    }
}

/// Full-width row inside a `SettingsCard`.
public struct SettingsCardRow<Content: View>: View {
    var horizontal: CGFloat = 10
    var vertical: CGFloat = 10
    @ViewBuilder let content: () -> Content

    public init(horizontal: CGFloat = 10, vertical: CGFloat = 10, @ViewBuilder content: @escaping () -> Content) {
        self.horizontal = horizontal
        self.vertical = vertical
        self.content = content
    }

    public var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
    }
}

/// Portal-free Settings switch rendered directly inside the SwiftUI layer tree.
///
/// On macOS 26 (Tahoe), native `.toggleStyle(.switch)` delegates thumb rendering
/// to `AppKit.LiftPortalView` (an out-of-hierarchy `WindowPortal`), which can
/// detach and leave only the capsule track when hosted inside `NSScrollView` /
/// `NSHostingView` across identity rebuilds, window activation changes, or
/// disabled-state transitions. Drawing both track and thumb in-hierarchy keeps
/// the knob present in every state while preserving the exact `36×16` (`44×20`
/// for `.small`) visual geometry and `AXCheckBox` / `AXToggle` accessibility contract.
public struct SettingsSwitchToggleStyle: ToggleStyle {
    /// The height a Settings form row's switch takes at least, as the native switch's form rows
    /// did. nil: the switch's own height, for a card row whose text sets its height (the native
    /// mini switch those rows had took no more than its 16 pt track).
    let minHeight: CGFloat?
    public init(minHeight: CGFloat? = 18) { self.minHeight = minHeight }
    public func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            SettingsSwitchControl(configuration: configuration)
        } label: {
            configuration.label
        }
        .frame(minHeight: minHeight)
    }
}

private struct SettingsSwitchControl: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.controlSize) private var controlSize

    private var width: CGFloat { controlSize == .small ? 44 : 36 }
    private var height: CGFloat { controlSize == .small ? 20 : 16 }
    private var thumbWidth: CGFloat { controlSize == .small ? 25 : 21 }
    private var thumbHeight: CGFloat { controlSize == .small ? 16 : 13 }
    private var inset: CGFloat { controlSize == .small ? 2 : 1.5 }

    var body: some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            EmptyView()
        }
        .buttonStyle(
            SettingsSwitchButtonStyle(
                isOn: configuration.isOn,
                width: width,
                height: height,
                thumbWidth: thumbWidth,
                thumbHeight: thumbHeight,
                inset: inset
            )
        )
        .modifier(SettingsSwitchAccessibilityModifier(configuration: configuration))
    }
}

private struct SettingsSwitchButtonStyle: ButtonStyle {
    let isOn: Bool
    let width: CGFloat
    let height: CGFloat
    let thumbWidth: CGFloat
    let thumbHeight: CGFloat
    let inset: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trackFill: AnyShapeStyle {
        if isOn {
            if activeState == .inactive {
                return AnyShapeStyle(colorScheme == .dark ? Color.white.opacity(0.28) : Color.black.opacity(0.22))
            }
            return AnyShapeStyle(.tint)
        }
        if !isEnabled {
            return AnyShapeStyle(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12))
        }
        if activeState == .inactive {
            return AnyShapeStyle(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.11))
        }
        return AnyShapeStyle(colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.16))
    }

    private var trackOpacity: Double {
        (isOn && !isEnabled) ? 0.45 : 1
    }

    private var trackStroke: Color {
        if isOn { return .clear }
        return colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }

    /// Always opaque so track color never bleeds through the knob when disabled.
    private var thumbFill: Color {
        if isEnabled { return .white }
        return colorScheme == .dark
            ? Color(nsColor: NSColor(srgbRed: 0.68, green: 0.68, blue: 0.71, alpha: 1))
            : Color(nsColor: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1))
    }

    private var thumbShadowOpacity: Double {
        if isEnabled { return colorScheme == .dark ? 0.32 : 0.18 }
        return colorScheme == .dark ? 0.18 : 0.10
    }

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        let renderedThumbWidth = thumbWidth + (pressed ? 2 : 0)
        let thumbOffsetX = isOn ? (width - inset - renderedThumbWidth) : inset
        ZStack(alignment: .leading) {
            Capsule()
                .fill(trackFill)
                .overlay(Capsule().strokeBorder(trackStroke, lineWidth: 0.5))
                .opacity(trackOpacity)
            Capsule()
                .fill(thumbFill)
                .overlay(Capsule().strokeBorder(Color.black.opacity(colorScheme == .dark ? 0.14 : 0.06), lineWidth: 0.5))
                .shadow(color: Color.black.opacity(thumbShadowOpacity), radius: 1.5, y: 0.5)
                .frame(width: renderedThumbWidth, height: thumbHeight)
                .offset(x: thumbOffsetX)
        }
        .frame(width: width, height: height)
        .contentShape(Capsule())
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.82), value: isOn)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
    }
}

private struct SettingsSwitchAccessibilityModifier: ViewModifier {
    let configuration: ToggleStyleConfiguration
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.modifier(SettingsSwitchAccessibilityModifier15(configuration: configuration))
        } else {
            content.accessibilityRepresentation {
                Toggle("", isOn: configuration.$isOn)
            }
        }
    }
}

@available(macOS 15.0, *)
private struct SettingsSwitchAccessibilityModifier15: ViewModifier {
    let configuration: ToggleStyleConfiguration
    @Environment(\.labelsVisibility) private var labelsVisibility
    func body(content: Content) -> some View {
        if labelsVisibility == .hidden {
            content.accessibilityRepresentation {
                Toggle("", isOn: configuration.$isOn)
            }
        } else {
            content.accessibilityRepresentation {
                Toggle(configuration)
            }
        }
    }
}

/// Standard mini-switch toggle row inside a `SettingsCard`.
public struct SettingsToggleRow: View {
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsLocalizer) private var localize
    let title: String
    var subtitle: String? = nil
    var subtitleSpacing: CGFloat = 3
    @Binding var isOn: Bool
    let identifier: String
    var vertical: CGFloat = 11
    var disabled: Bool = false
    var busy: Bool = false

    public init(title: String, subtitle: String? = nil, subtitleSpacing: CGFloat = 3, isOn: Binding<Bool>,
                identifier: String, vertical: CGFloat = 11, disabled: Bool = false, busy: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleSpacing = subtitleSpacing
        _isOn = isOn
        self.identifier = identifier
        self.vertical = vertical
        self.disabled = disabled
        self.busy = busy
    }

    public var body: some View {
        SettingsCardRow(vertical: vertical) {
            HStack {
                if let subtitle {
                    VStack(alignment: .leading, spacing: subtitleSpacing) {
                        Text(localize(title))
                        Text(localize(subtitle))
                            .settingsDetail()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(localize(title))
                }
                Spacer()
                if busy {
                    ProgressView().controlSize(.small)
                }
                // A card row is as tall as its text and padding (Notifications, Developer): an
                // 18 pt switch made each row 2 pt taller than the native mini switch it replaced.
                Toggle(localize(title), isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(SettingsSwitchToggleStyle(minHeight: nil))
                    .controlSize(.mini)
                    .disabled(disabled)
                    .accessibilityIdentifier(identifier)
            }
        }
    }
}

extension View {
    /// Text fields in Settings take the keyboard without a focus ring. AppKit draws its ring, which
    /// animates in, only around bordered fields, so some Settings fields glowed when clicked and
    /// others did not. Every Settings window (and each sheet it opens) applies this at its root so
    /// all fields behave alike, without the ring: whichever text field of the window takes the
    /// keyboard loses its ring first (`SettingsFocusRing`). SwiftUI's own focus effect is turned off
    /// as well.
    public func settingsInputsWithoutFocusRing() -> some View {
        focusEffectDisabled().background(SettingsFocusRingSuppressor().frame(width: 0, height: 0))
    }
}

/// Takes the focus ring away from the text fields of a Settings window.
public enum SettingsFocusRing {
    /// The text field `responder` stands for (itself, or the field it edits when it is the
    /// window's field editor), with its focus ring removed. Returns that field.
    @MainActor @discardableResult
    public static func strip(_ responder: NSResponder?) -> NSTextField? {
        let field: NSTextField?
        if let textField = responder as? NSTextField {
            field = textField
        } else if let editor = responder as? NSTextView, editor.isFieldEditor {
            field = editor.delegate as? NSTextField
        } else {
            field = nil
        }
        guard let field else { return nil }
        if field.focusRingType != .none {
            field.focusRingType = .none
            field.noteFocusRingMaskChanged()
        }
        // SwiftUI sets its text fields' ring back to the default each time one takes the
        // keyboard; the guard puts it back at once, before anything is drawn.
        if objc_getAssociatedObject(field, &ringGuardKey) == nil {
            let ringGuard = RingGuard()
            ringGuard.observation = field.observe(\.focusRingType, options: [.new]) { field, _ in
                MainActor.assumeIsolated {
                    if field.focusRingType != .none { field.focusRingType = .none }
                }
            }
            objc_setAssociatedObject(field, &ringGuardKey, ringGuard, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        return field
    }

    private final class RingGuard: NSObject {
        var observation: NSKeyValueObservation?
    }

    nonisolated(unsafe) private static var ringGuardKey: UInt8 = 0

    /// Every editable text field under `view`, its focus ring removed.
    @MainActor
    public static func stripAll(in view: NSView) {
        if let field = view as? NSTextField, field.isEditable { strip(field) }
        for subview in view.subviews { stripAll(in: subview) }
    }
}

/// Follows its window's first responder and removes the focus ring of each text field that
/// takes the keyboard, before AppKit draws it.
private struct SettingsFocusRingSuppressor: NSViewRepresentable {
    func makeNSView(context: Context) -> SuppressorView { SuppressorView() }
    func updateNSView(_ view: SuppressorView, context: Context) {}

    final class SuppressorView: NSView {
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = nil
            guard let window else { return }
            SettingsFocusRing.strip(window.firstResponder)
            observation = window.observe(\.firstResponder, options: [.new]) { window, _ in
                MainActor.assumeIsolated { _ = SettingsFocusRing.strip(window.firstResponder) }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
