import AppKit
import SwiftUI

/// The text field that replaces an item's label while it's being renamed: wrapped and centered
/// like the label, in the fence's text size and theme colors. Return or a click away commits,
/// Esc cancels.
final class RenameTextField: NSTextField, NSTextFieldDelegate {
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    /// What's selected when editing starts.
    var initialSelection = NSRange(location: 0, length: 0)
    private(set) var finished = false
    private var resignObserver: NSObjectProtocol?

    /// What's typed so far, including text the field editor hasn't handed over yet.
    var currentText: String { currentEditor()?.string ?? stringValue }

    init(text: String, selection: NSRange, fontSize: CGFloat, style: ThemeStyle) {
        super.init(frame: .zero)
        stringValue = text
        initialSelection = selection
        delegate = self
        font = .systemFont(ofSize: fontSize)
        alignment = .center
        isBordered = false
        isBezeled = false
        focusRingType = .none
        usesSingleLineMode = false
        cell?.wraps = true
        cell?.isScrollable = false
        lineBreakMode = .byWordWrapping
        maximumNumberOfLines = 0
        // A field in the theme's own colors, with the accent around it so it reads as editing.
        textColor = NSColor(style.bodyText)
        drawsBackground = true
        backgroundColor = style.isLight ? NSColor.white.withAlphaComponent(0.92) : NSColor.black.withAlphaComponent(0.4)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.borderWidth = 1.5
        layer?.borderColor = NSColor.controlAccentColor.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    /// Takes the size SwiftUI offers (two lines of label), not the one line the text would need.
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        // Another window taking over, or the app going away, commits like a click elsewhere.
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.commit() }
        }
        // Once the tile is laid out, so the field editor has somewhere to go.
        DispatchQueue.main.async { [weak self] in self?.beginEditing() }
    }

    private func beginEditing() {
        guard let window, !finished else { return }
        window.makeKey()
        guard window.makeFirstResponder(self), let editor = currentEditor() as? NSTextView else { return }
        editor.insertionPointColor = textColor ?? .labelColor
        let length = (stringValue as NSString).length
        editor.selectedRange = NSRange(
            location: min(initialSelection.location, length),
            length: min(initialSelection.length, max(length - initialSelection.location, 0))
        )
    }

    func commit() {
        guard !finished else { return }
        finished = true
        onCommit?(currentText)
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        onCancel?()
    }

    // MARK: Delegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            commit()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancel()
            return true
        default:
            return false
        }
    }

    /// Tab, a click on another control, or anything else that takes focus away.
    func controlTextDidEndEditing(_ notification: Notification) {
        commit()
    }
}

struct RenameField: NSViewRepresentable {
    let itemID: UUID
    let text: String
    let selection: NSRange
    let fontSize: CGFloat
    let style: ThemeStyle
    let coordinator: FenceCoordinator

    func makeNSView(context: Context) -> RenameTextField {
        let field = RenameTextField(text: text, selection: selection, fontSize: fontSize, style: style)
        field.onCommit = { [weak coordinator] text in coordinator?.finishRename(itemID, text: text) }
        field.onCancel = { [weak coordinator] in coordinator?.finishRename(itemID, text: nil) }
        coordinator.renameField = field
        return field
    }

    func updateNSView(_ field: RenameTextField, context: Context) {
        coordinator.renameField = field
    }

    /// The tile went away while its name was being edited, say with its tab: what's typed counts.
    static func dismantleNSView(_ field: RenameTextField, coordinator: ()) {
        guard !field.finished else { return }
        let text = field.currentText
        DispatchQueue.main.async {
            MainActor.assumeIsolated { field.commit(text) }
        }
    }
}

extension RenameTextField {
    /// Commits `text` once the field has left the screen.
    fileprivate func commit(_ text: String) {
        guard !finished else { return }
        finished = true
        onCommit?(text)
    }
}
