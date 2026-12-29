import SwiftUI

/// One line shown in the first of its `forms`, roomiest first, that is no wider than the row; the
/// last form takes whatever width is left. What `ViewThatFits` picks, without its cost: that
/// builds every form anew each time the views around it are measured, several times for each
/// change in the window.
///
/// Here the row's own size never depends on what it shows, so a change inside it lays out nothing
/// around it, and the forms' widths are kept: only the form shown is built, and, while a narrower
/// one is shown, the roomier ones out of sight, to tell when they fit again.
struct DeckFittingRow<Form: Hashable, Content: View>: View {
    let forms: [Form]
    let height: CGFloat
    var alignment: Alignment = .trailing
    /// `shown` is false for a form built only to be measured: it reports nothing to the outside.
    @ViewBuilder let content: (_ form: Form, _ shown: Bool) -> Content

    @State private var available: CGFloat?
    /// Each form's own width, once measured. The last form's is not needed.
    @State private var widths: [Form: CGFloat] = [:]

    /// The first of `forms` that fits. One not measured yet is taken to fit: shown, it is measured.
    static func fitting(_ forms: [Form], widths: [Form: CGFloat], in available: CGFloat?) -> Int {
        guard let available else { return 0 }
        return forms.dropLast().firstIndex { (widths[$0] ?? 0) <= available } ?? forms.count - 1
    }

    var body: some View {
        let index = Self.fitting(forms, widths: widths, in: available)
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { available = $0 }
            .overlay(alignment: alignment) {
                measured(forms[index], shown: true, fixed: index < forms.count - 1)
                    .id(forms[index])
            }
            .background {
                ForEach(forms.prefix(index), id: \.self) { form in
                    measured(form, shown: false, fixed: true)
                        .hidden()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private func measured(_ form: Form, shown: Bool, fixed: Bool) -> some View {
        content(form, shown)
            .fixedSize(horizontal: fixed, vertical: false)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                if fixed { widths[form] = width }
            }
    }
}
