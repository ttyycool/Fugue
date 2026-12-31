import AppKit
import SwiftUI
import os

struct ThemeChromaPicker: View {
    @Environment(\.locale) private var interfaceLocale
    let label: String
    @Binding var value: UInt32
    let cancelEditor: () -> Void
    @State private var editing: ThemePickerEditingState
    init(label: String, value: Binding<UInt32>, cancelEditor: @escaping () -> Void) {
        self.label = label
        _value = value
        self.cancelEditor = cancelEditor
        _editing = State(initialValue: ThemePickerEditingState(rgb: value.wrappedValue))
    }
    private func emit(_ color: ThemePickerColor) {
        value = editing.emit(color)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L(label)).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 4)
                ThemePickerHexField(text: $editing.hex, label: label, cancel: cancelEditor)
                    .frame(width: 65, height: 22)
                    .accessibilityLabel("Hex value for " + label).accessibilityIdentifier("fugue-theme-picker-hex")
                    .overlay {
                        if ThemeHex.parse(editing.hex) == nil {
                            RoundedRectangle(cornerRadius: 4).stroke(.red, lineWidth: 1)
                        }
                    }
                    .onChange(of: editing.hex) { _, text in
                        if let rgb = editing.acceptHex(text) { value = rgb }
                    }
            }.frame(height: 20)
            Color.clear.frame(height: 12)
            ThemeChromaPlane(
                color: editing.coordinates, selected: value, label: label,
                change: { x, y in
                    var c = editing.coordinates
                    c.setPlane(x: x, y: y)
                    emit(c)
                }, escape: cancelEditor
            ).frame(width: 184, height: 184)
            VStack(spacing: 4) {
                ForEach(ThemePickerComponent.allCases, id: \.self) { component in
                    ThemeChromaSlider(
                        component: component, color: editing.coordinates, selected: value, label: label,
                        change: { fraction in
                            var c = editing.coordinates
                            switch component {
                            case .hue:
                                c.hue = fraction * 360
                                c.mapping = .adjustLightness
                            case .chroma:
                                c.chroma = fraction * ThemePickerColor.maximumChroma
                                c.mapping = .adjustLightness
                            case .lightness:
                                c.lightness = fraction
                                c.mapping = .reduceChroma
                            }
                            emit(c)
                        }, escape: cancelEditor
                    ).frame(width: 184, height: 34)
                }
            }
        }.frame(width: 184).padding(10)
            .onChange(of: value) { _, rgb in
                editing.receive(rgb)
            }
            .onExitCommand(perform: cancelEditor)
            .background(ThemeEditorKeyScope(cancel: cancelEditor).frame(width: 0, height: 0))
    }
}

private enum ThemePickerComponent: CaseIterable {
    case hue, chroma, lightness
    var label: String {
        switch self {
        case .hue: return "Hue"
        case .chroma: return "Chroma"
        case .lightness: return "Lightness"
        }
    }
    func fraction(_ color: ThemePickerColor) -> Double {
        switch self {
        case .hue: return color.hue / 360
        case .chroma: return color.chroma / ThemePickerColor.maximumChroma
        case .lightness: return color.lightness
        }
    }
    func caption(requested: ThemePickerColor, selected: UInt32) -> String {
        let actual = ThemePickerColor(rgb: selected)
        switch self {
        case .hue: return String(format: "%.0f°", requested.hue)
        case .chroma: return String(format: "%.3f", actual.chroma)
        case .lightness: return String(format: "%.3f", actual.lightness)
        }
    }
}

private struct ThemeChromaPlane: NSViewRepresentable {
    let color: ThemePickerColor, selected: UInt32, label: String
    let change: (Double, Double) -> Void, escape: () -> Void
    func makeNSView(context: Context) -> ThemeChromaPlaneView { ThemeChromaPlaneView() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ThemeChromaPlaneView, context: Context) -> CGSize? {
        CGSize(width: 184, height: 184)
    }
    func updateNSView(_ view: ThemeChromaPlaneView, context: Context) {
        view.configure(selected: selected, label: label, change: change, escape: escape)
    }
    static func dismantleNSView(_ view: ThemeChromaPlaneView, coordinator: ()) { view.retire() }
}

private final class ThemeChromaPlaneView: NSView {
    private static let workerQueue = DispatchQueue(label: "fugue.theme-chroma-plane", qos: .userInitiated)
    private var bitmap: CGImage?
    private var desiredLightness: Double?
    private var imageLightness: Double?
    private var rendering = false, retired = false
    private var selected: UInt32 = 0
    private var change: ((Double, Double) -> Void)?, escape: (() -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !retired }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier("fugue-theme-picker-plane")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    func configure(
        selected: UInt32, label: String, change: @escaping (Double, Double) -> Void, escape: @escaping () -> Void
    ) {
        self.selected = selected
        self.change = change
        self.escape = escape
        setAccessibilityLabel(label + " color")
        setAccessibilityHelp("Drag around the center to change hue and outward to increase chroma.")
        desiredLightness = ThemePickerColor(rgb: selected).lightness
        requestImage()
        needsDisplay = true
    }
    func retire() {
        retired = true
        change = nil
        escape = nil
    }
    private func requestImage() {
        guard !retired, !rendering, let lightness = desiredLightness, imageLightness != lightness else { return }
        rendering = true
        Self.workerQueue.async { [weak self] in
            let image = ThemeChromaRaster.image(lightness: lightness)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.retired else { return }
                self.bitmap = image
                self.imageLightness = lightness
                self.rendering = false
                self.needsDisplay = true
                self.requestImage()
            }
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.addEllipse(in: bounds)
        context.clip()
        if let bitmap {
            context.saveGState()
            context.interpolationQuality = .low
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(bitmap, in: bounds)
            context.restoreGState()
        }
        context.setFillColor(NSColor.labelColor.withAlphaComponent(0.16).cgColor)
        for y in stride(from: 4.0, to: Double(bounds.height), by: 8) {
            for x in stride(from: 4.0, to: Double(bounds.width), by: 8) {
                context.fillEllipse(in: CGRect(x: x - 0.3, y: y - 0.3, width: 0.6, height: 0.6))
            }
        }
        context.restoreGState()
        let c = ThemePickerColor(rgb: selected)
        let r = min(bounds.width, bounds.height) / 2
        let point = CGPoint(
            x: bounds.midX + cos(c.hue * .pi / 180) * c.chroma / ThemePickerColor.maximumChroma * r,
            y: bounds.midY - sin(c.hue * .pi / 180) * c.chroma / ThemePickerColor.maximumChroma * r)
        context.setShadow(
            offset: CGSize(width: 0, height: 0.5), blur: 1.5, color: NSColor.black.withAlphaComponent(0.5).cgColor)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(2)
        context.strokeEllipse(in: CGRect(x: point.x - 6.5, y: point.y - 6.5, width: 13, height: 13))
    }
    private func update(_ event: NSEvent) {
        guard !retired, NSApp.isActive, window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor else { return }
        let p = convert(event.locationInWindow, from: nil)
        let r = max(1, min(bounds.width, bounds.height) / 2)
        change?(Double((p.x - bounds.midX) / r), Double((p.y - bounds.midY) / r))
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        update(event)
    }
    override func mouseDragged(with event: NSEvent) { update(event) }
    override func mouseUp(with event: NSEvent) { update(event) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { escape?() } else { super.keyDown(with: event) }
    }
}

private struct ThemeChromaSlider: NSViewRepresentable {
    let component: ThemePickerComponent, color: ThemePickerColor, selected: UInt32, label: String
    let change: (Double) -> Void, escape: () -> Void
    func makeNSView(context: Context) -> ThemeChromaSliderView { ThemeChromaSliderView() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ThemeChromaSliderView, context: Context) -> CGSize? {
        CGSize(width: 184, height: 34)
    }
    func updateNSView(_ view: ThemeChromaSliderView, context: Context) {
        view.configure(
            component: component, color: color, selected: selected, label: label, change: change, escape: escape)
    }
    static func dismantleNSView(_ view: ThemeChromaSliderView, coordinator: ()) { view.retire() }
}

private enum ThemeHueCuspCache {
    typealias Cusp = (lightness: Double, chroma: Double)
    private static let workerQueue = DispatchQueue(label: "fugue.theme-chroma-cusps", qos: .userInitiated)
    private static let lock = OSAllocatedUnfairLock<Void>()
    private static var cachedCusps: [Cusp]?
    private static var computing = false
    private static var waiters: [([Cusp]) -> Void] = []

    static func cached() -> [Cusp]? {
        lock.lock()
        defer { lock.unlock() }
        return cachedCusps
    }

    static func loadAsync(completion: @escaping ([Cusp]) -> Void) {
        lock.lock()
        if let existing = cachedCusps {
            lock.unlock()
            completion(existing)
            return
        }
        waiters.append(completion)
        guard !computing else {
            lock.unlock()
            return
        }
        computing = true
        lock.unlock()

        workerQueue.async {
            let cusps = (0...60).map { ThemePickerColor.cusp(hue: Double($0) * 6) }
            lock.lock()
            cachedCusps = cusps
            computing = false
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            DispatchQueue.main.async {
                pending.forEach { $0(cusps) }
            }
        }
    }
}

private final class ThemeChromaSliderView: NSView {
    private var component = ThemePickerComponent.hue, color = ThemePickerColor(rgb: 0), selected: UInt32 = 0
    private var gradient: CGGradient?
    private var cachedCuspHue: Double?
    private var cachedCusp: (lightness: Double, chroma: Double)?
    private var change: ((Double) -> Void)?, escape: (() -> Void)?
    private var retired = false
    private var inputAdmitted: Bool {
        !retired && NSApp.isActive && window?.isKeyWindow == true && !isHiddenOrHasHiddenAncestor
    }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !retired }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    func configure(
        component: ThemePickerComponent, color: ThemePickerColor, selected: UInt32, label: String,
        change: @escaping (Double) -> Void, escape: @escaping () -> Void
    ) {
        let needsGradient = self.color != color || self.component != component || gradient == nil
        self.component = component
        self.color = color
        self.selected = selected
        self.change = change
        self.escape = escape
        setAccessibilityIdentifier("fugue-theme-picker-" + component.label.lowercased())
        setAccessibilityLabel(label + " " + component.label)
        if needsGradient {
            rebuildGradient()
        }
        needsDisplay = true
    }
    private func rebuildGradient() {
        switch component {
        case .hue:
            if let cusps = ThemeHueCuspCache.cached() {
                applyHueGradient(cusps: cusps)
            } else {
                let targetColor = color
                ThemeHueCuspCache.loadAsync { [weak self] cusps in
                    guard let self, !self.retired, self.component == .hue else { return }
                    if self.color == targetColor || self.gradient == nil {
                        self.applyHueGradient(cusps: cusps)
                        self.needsDisplay = true
                    }
                }
            }
        case .chroma:
            let cusp: (lightness: Double, chroma: Double)
            if cachedCuspHue == color.hue, let existing = cachedCusp {
                cusp = existing
            } else {
                let computed = ThemePickerColor.cusp(hue: color.hue)
                cachedCuspHue = color.hue
                cachedCusp = computed
                cusp = computed
            }
            let colors = (0...60).map { i -> CGColor in
                var c = color
                c.chroma = (Double(i) / 60) * ThemePickerColor.maximumChroma
                c.mapping = .adjustLightness
                return NSColor(rgb: c.rgb(cusp: cusp)).cgColor
            }
            gradient = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)
        case .lightness:
            let colors = (0...60).map { i -> CGColor in
                var c = color
                c.lightness = Double(i) / 60
                c.mapping = .reduceChroma
                return NSColor(rgb: c.rgb(cusp: nil)).cgColor
            }
            gradient = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)
        }
    }
    private func applyHueGradient(cusps: [(lightness: Double, chroma: Double)]) {
        let colors = (0...60).map { i -> CGColor in
            var c = color
            c.hue = (Double(i) / 60) * 360
            c.mapping = .adjustLightness
            return NSColor(rgb: c.rgb(cusp: cusps[i])).cgColor
        }
        gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)
    }
    func retire() {
        retired = true
        change = nil
        escape = nil
    }
    override func draw(_ dirtyRect: NSRect) {
        let caption = component.caption(requested: color, selected: selected)
        (component.label as NSString).draw(
            at: NSPoint(x: 0, y: 0),
            withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.labelColor
        ]
        (caption as NSString).draw(
            at: NSPoint(x: bounds.width - (caption as NSString).size(withAttributes: attributes).width, y: 0),
            withAttributes: attributes)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let track = CGRect(x: 0, y: 24, width: bounds.width, height: 10)
        context.saveGState()
        context.addPath(CGPath(roundedRect: track, cornerWidth: 5, cornerHeight: 5, transform: nil))
        context.clip()
        if let gradient {
            context.drawLinearGradient(
                gradient, start: CGPoint(x: 0, y: 29), end: CGPoint(x: bounds.width, y: 29), options: [])
        }
        context.restoreGState()
        let x = 8 + CGFloat(min(1, max(0, component.fraction(color)))) * max(0, bounds.width - 16)
        let thumb = CGRect(x: x - 6.5, y: 22.5, width: 13, height: 13)
        context.setShadow(
            offset: CGSize(width: 0, height: 0.5), blur: 1.5, color: NSColor.black.withAlphaComponent(0.4).cgColor)
        context.setFillColor(NSColor(rgb: selected).cgColor)
        context.fillEllipse(in: thumb)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(2)
        context.strokeEllipse(in: thumb)
    }
    private func update(_ event: NSEvent) {
        guard inputAdmitted else { return }
        let x = convert(event.locationInWindow, from: nil).x
        change?(Double(min(1, max(0, (x - 8) / max(1, bounds.width - 16)))))
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        update(event)
    }
    override func mouseDragged(with event: NSEvent) { update(event) }
    override func mouseUp(with event: NSEvent) { update(event) }
    override func accessibilityValue() -> Any? { component.fraction(color) }
    override func accessibilityMinValue() -> Any? { 0.0 }
    override func accessibilityMaxValue() -> Any? { 1.0 }
    override func accessibilityPerformIncrement() -> Bool {
        guard inputAdmitted else { return false }
        change?(min(1, component.fraction(color) + 0.01))
        return true
    }
    override func accessibilityPerformDecrement() -> Bool {
        guard inputAdmitted else { return false }
        change?(max(0, component.fraction(color) - 0.01))
        return true
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: escape?()
        case 123, 125: _ = accessibilityPerformDecrement()
        case 124, 126: _ = accessibilityPerformIncrement()
        default: super.keyDown(with: event)
        }
    }
}

/// Keeps an internal hex echo distinct from a user edit. A SwiftUI parent
/// binding may still report its previous RGB while the local echo is delivered.
struct ThemePickerEditingState {
    private(set) var coordinates: ThemePickerColor
    private(set) var lastEmitted: UInt32
    var hex: String
    init(rgb: UInt32) {
        coordinates = ThemePickerColor(rgb: rgb)
        lastEmitted = rgb
        hex = ThemeHex.string(rgb)
    }
    mutating func emit(_ color: ThemePickerColor) -> UInt32 {
        coordinates = color
        lastEmitted = color.rgb
        hex = ThemeHex.string(lastEmitted)
        return lastEmitted
    }
    mutating func acceptHex(_ text: String) -> UInt32? {
        guard let rgb = ThemeHex.parse(text), rgb != lastEmitted else { return nil }
        coordinates = ThemePickerColor(rgb: rgb)
        lastEmitted = rgb
        return rgb
    }
    mutating func receive(_ rgb: UInt32) {
        guard rgb != lastEmitted else { return }
        coordinates = ThemePickerColor(rgb: rgb)
        lastEmitted = rgb
        hex = ThemeHex.string(rgb)
    }
}
