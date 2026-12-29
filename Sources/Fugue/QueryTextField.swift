import AppKit

/// Native field-editor undo can update NSTextField without a control change
/// notification. Live query clients need the same delegate update as typing.
class QueryTextField: NSTextField {
    private var undoObservers: [NSObjectProtocol] = []
    var presentationEligible: () -> Bool = { true }
    override var acceptsFirstResponder: Bool { presentationEligible() && super.acceptsFirstResponder }
    override var canBecomeKeyView: Bool { presentationEligible() && super.canBecomeKeyView }

    @discardableResult
    func focusAndActivateInputContext(selectAll: Bool = false) -> Bool {
        guard let window, self.window === window, !isHiddenOrHasHiddenAncestor, acceptsFirstResponder else {
            return false
        }
        let existingEditor = currentEditor() as? NSTextView
        let alreadyFocused = existingEditor != nil && window.firstResponder === existingEditor
        if !alreadyFocused {
            guard window.makeFirstResponder(self) else { return false }
        }
        guard let editor = currentEditor() as? NSTextView else { return window.firstResponder === self }
        if selectAll && !editor.hasMarkedText() {
            editor.selectAll(nil)
        }
        if NSApp.isActive, window.isKeyWindow, let context = editor.inputContext, NSTextInputContext.current !== context {
            context.activate()
        }
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeUndoObservers()
        guard window != nil else { return }
        for name in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let self, let manager = notification.object as? UndoManager,
                      let editor = self.currentEditor() as? NSTextView,
                      self.window?.firstResponder === editor,
                      editor.undoManager === manager, !self.isHiddenOrHasHiddenAncestor else { return }
                self.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: self))
            })
        }
    }

    private func removeUndoObservers() {
        undoObservers.forEach(NotificationCenter.default.removeObserver)
        undoObservers.removeAll()
    }
    deinit { removeUndoObservers() }
}
