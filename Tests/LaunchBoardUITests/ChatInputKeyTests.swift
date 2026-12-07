import XCTest
import AppKit
@testable import LaunchBoard

/// What a key press in the chat's input box does: ⏎ sends, ⇧⏎ (or ⌥⏎) adds a line, and a Return that a Korean (or any) input method is
/// still composing with is left to the input method, so it never sends a half-typed syllable.
final class ChatInputKeyTests: XCTestCase {
    func testReturnSendsAndShiftOrOptionReturnAddsALine() {
        XCTAssertEqual(ChatInputKey.action(keyCode: 36, modifiers: [], composing: false), .send)
        XCTAssertEqual(ChatInputKey.action(keyCode: 76, modifiers: [], composing: false), .send, "the keypad Enter key too")
        XCTAssertEqual(ChatInputKey.action(keyCode: 36, modifiers: [.command], composing: false), .send)
        XCTAssertEqual(ChatInputKey.action(keyCode: 36, modifiers: [.shift], composing: false), .newline)
        XCTAssertEqual(ChatInputKey.action(keyCode: 36, modifiers: [.option], composing: false), .newline)
        XCTAssertEqual(ChatInputKey.action(keyCode: 36, modifiers: [.shift, .command], composing: false), .newline)
    }

    func testAReturnDuringCompositionBelongsToTheInputMethod() {
        for modifiers: NSEvent.ModifierFlags in [[], [.shift], [.option]] {
            XCTAssertEqual(ChatInputKey.action(keyCode: 36, modifiers: modifiers, composing: true), .passThrough)
        }
    }

    func testOtherKeysAreLeftAlone() {
        XCTAssertEqual(ChatInputKey.action(keyCode: 0, modifiers: [], composing: false), .passThrough)
        XCTAssertEqual(ChatInputKey.action(keyCode: 53, modifiers: [], composing: false), .passThrough, "escape")
        XCTAssertEqual(ChatInputKey.action(keyCode: 48, modifiers: [.shift], composing: false), .passThrough, "shift-tab")
    }

    @MainActor
    func testTheTextViewSendsOnReturnAndInsertsALineOnShiftReturn() throws {
        var sent = 0
        let view = ChatTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        view.onSend = { sent += 1 }
        view.string = "첫 줄"
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        func press(_ modifiers: NSEvent.ModifierFlags) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                                                       characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            view.keyDown(with: event)
        }
        try press(.shift)
        XCTAssertEqual(view.string, "첫 줄\n", "⇧⏎ adds a line and sends nothing")
        XCTAssertEqual(sent, 0)
        try press([])
        XCTAssertEqual(sent, 1, "⏎ sends")
        XCTAssertEqual(view.string, "첫 줄\n", "and leaves the text to the caller, which clears it when it accepts the question")
    }
}

/// The model's text is shown with a little Markdown (bold, code), but its output is not trusted: a link in it (written `[text](url)` or
/// `<url>`) must come out as plain text, so a prompt-injected answer cannot hand the reader something to click.
final class ChatMarkdownTests: XCTestCase {
    func testNoLinkSurvivesButTheTextAndTheStylingDo() {
        let text = ChatMarkdown.attributed("먼저 [여기](https://example.invalid/a)를 보세요. <https://example.invalid/b> 그리고 **굵게** 쓴 것")
        XCTAssertTrue(text.runs.allSatisfy { $0.link == nil }, "no run carries a link")
        let plain = String(text.characters)
        XCTAssertTrue(plain.contains("여기를 보세요"), "the words of a link stay, as text")
        XCTAssertTrue(text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }, "bold is still shown")
    }

    func testAnImageOrAScriptLinkIsNotAnInteractiveRunEither() {
        let text = ChatMarkdown.attributed("![그림](https://example.invalid/i.png) [x](javascript:alert(1)) [y](file:///etc/hosts)")
        XCTAssertTrue(text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
    }

    func testPlainTextAndBrokenMarkdownPassThrough() {
        XCTAssertEqual(String(ChatMarkdown.attributed("그냥 문장입니다.").characters), "그냥 문장입니다.")
        XCTAssertEqual(String(ChatMarkdown.attributed("짝이 안 맞는 **굵게").characters).contains("굵게"), true)
        XCTAssertEqual(String(ChatMarkdown.attributed("첫 줄\n둘째 줄").characters), "첫 줄\n둘째 줄", "line breaks stay")
    }
}
