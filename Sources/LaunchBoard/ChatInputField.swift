import SwiftUI
import AppKit

/// What a key press in the chat's input box does. SwiftUI's multi-line `TextField` sends on ⇧⏎ as well, so the box is a text view that
/// decides for itself: ⏎ sends, ⇧⏎ and ⌥⏎ add a line, and a Return that an input method is still composing with is left to it, so a
/// half-typed Korean syllable is committed by the first press and nothing is sent until the next.
enum ChatInputKey {
    enum Action: Equatable { case send, newline, passThrough }

    static func action(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, composing: Bool) -> Action {
        // 36 is Return, 76 the keypad's Enter.
        guard keyCode == 36 || keyCode == 76, !composing else { return .passThrough }
        return modifiers.intersection([.shift, .option]).isEmpty ? .send : .newline
    }
}

final class ChatTextView: NSTextView {
    var onSend: (() -> Void)?
    var placeholder = "" { didSet { needsDisplay = true } }
    /// Takes the keyboard focus when it first gets a window.
    var focusWhenAttached = false

    override func keyDown(with event: NSEvent) {
        switch ChatInputKey.action(keyCode: event.keyCode, modifiers: event.modifierFlags, composing: hasMarkedText()) {
        case .send: onSend?()
        case .newline: insertText("\n", replacementRange: selectedRange())
        case .passThrough: super.keyDown(with: event)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard focusWhenAttached, window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.window?.makeFirstResponder(self) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, !hasMarkedText() else { return }
        let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height)
        placeholder.draw(at: origin, withAttributes: [.font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.placeholderTextColor])
    }
}

/// The input box: grows from one line to six, then scrolls.
struct ChatInputField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isEnabled: Bool
    /// Changes when something outside (an example question) wants the box focused.
    let focusToken: Int
    let onSend: () -> Void

    static let maxLines = 6
    static let inset = NSSize(width: 0, height: 4)
    private static var font: NSFont { .systemFont(ofSize: NSFont.systemFontSize) }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = ChatTextView(frame: .zero)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.font = Self.font
        textView.textContainerInset = Self.inset
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.focusWhenAttached = true
        textView.setAccessibilityLabel("메시지 입력")
        textView.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? ChatTextView else { return }
        // Written only when it differs, so typing never moves the caret; a question sent or taken back changes it from outside.
        if textView.string != text { textView.string = text; textView.needsDisplay = true }
        textView.placeholder = placeholder
        textView.isEditable = isEnabled
        textView.alphaValue = isEnabled ? 1 : 0.5
        textView.onSend = { context.coordinator.parent.onSend() }
        if context.coordinator.focusToken != focusToken {
            context.coordinator.focusToken = focusToken
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = max(proposal.width ?? 300, 40)
        let line = ceil(Self.font.ascender - Self.font.descender + Self.font.leading)
        let measured = (text as NSString).boundingRect(with: NSSize(width: width - 10, height: .greatestFiniteMagnitude),
                                                       options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: Self.font]).height
        // The bounding box leaves out an empty last line, which the caret still sits on.
        let lines = text.isEmpty ? 1 : max(1, ceil(measured / line)) + (text.hasSuffix("\n") ? 1 : 0)
        return CGSize(width: width, height: min(lines, CGFloat(Self.maxLines)) * line + Self.inset.height * 2)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputField
        var focusToken: Int
        init(_ parent: ChatInputField) { self.parent = parent; focusToken = parent.focusToken }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? ChatTextView else { return }
            parent.text = textView.string
            textView.needsDisplay = true
        }
    }
}
