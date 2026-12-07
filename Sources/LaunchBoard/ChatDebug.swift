import SwiftUI
import AppKit
import LaunchBoardCore

#if DEBUG
/// Verification-only, like `ExplainDebug`: `--demo --ui-test-explain off|preparing|unsupported|language|unavailable` makes the chat behave as if
/// the system model were in that state. Without the option the real system model is used.
enum ChatDebug {
    static func model() -> (any ChatModel)? {
        if let mode = UITestOptions.value("--ui-test-chat-model").flatMap(DemoChatModel.Mode.init(rawValue:)) { return DemoChatModel(mode: mode) }
        return FixedAvailabilityChatModel.state(for: UITestOptions.value("--ui-test-explain")).map { FixedAvailabilityChatModel(state: $0) }
    }
}

/// `--ui-test-chat-model long|refused|context` stands in for the system model so the states that are hard to get from the real one can be seen:
/// long answers (which fill the window and cut the history), a refusal, and an over-long conversation.
struct DemoChatModel: ChatModel {
    enum Mode: String { case long, refused, context }
    let mode: Mode
    func availability() -> ExplainAvailability { .available }
    func reply(to request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                switch mode {
                case .refused: continuation.finish(throwing: ExplainFailure.refused)
                case .context: continuation.finish(throwing: ExplainFailure.contextTooLong)
                case .long:
                    let sentence = "이 서비스는 앱이 설치한 동기화 도우미로 보이며 최근 종료 코드는 78입니다. "
                    var text = ""
                    for _ in 0..<12 {
                        text += sentence
                        continuation.yield(text)
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Verification-only scripting of the conversation tab for a Mac where the automation tools are not available. Honoured with `--demo` like
/// the other `--ui-test-*` options, it changes nothing on disk except the files it is asked to write:
/// `--ui-test-chat dump` only writes the "before" step, `--ui-test-chat open` opens the inspector's conversation tab once the board is up, `--ui-test-chat-ask "<question>"` then sends that
/// question to the real model, `--ui-test-chat-fill <n>` makes a long conversation, `--ui-test-chat-keys 1` types with real key events, and
/// `--ui-test-dump <dir>` writes, at each step, the windows, the accessibility tree of each and a bitmap of it (a view-level drawing, so
/// toolbar glass and some SwiftUI layers can be missing).
@MainActor
enum ChatQA {
    private static var started = false

    /// The board view appears again whenever its window is shown, so the script must not start twice.
    static func start(model: BoardModel, ui: BoardUIState) {
        let mode = UITestOptions.value("--ui-test-chat")
        guard mode == "open" || mode == "dump", !started else { return }
        started = true
        let directory = UITestOptions.value("--ui-test-dump").map { URL(fileURLWithPath: $0, isDirectory: true) }
        // SwiftUI builds its accessibility tree only while an assistive client is attached; this asks the app itself to build it, so the
        // dump below has more than the window frame. It is in-process and changes no system setting.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            dump(directory, tag: "before", ui: ui)
            if mode == "dump" { return }
            ui.showChat()
            try? await Task.sleep(for: .seconds(1))
            dump(directory, tag: "opened", ui: ui)
            let chat = ui.chat
            if let question = UITestOptions.value("--ui-test-chat-ask") {
                chat.draft = question
                chat.send { ChatContext.make(model: model) }
                try? await Task.sleep(for: .seconds(1))
                dump(directory, tag: "asking", ui: ui)
                await waitForAnswer(chat)
                dump(directory, tag: "answered", ui: ui)
            }
            if let count = UITestOptions.value("--ui-test-chat-fill").flatMap(Int.init) {
                for index in 1...max(1, count) {
                    chat.draft = "질문 \(index)번: 서비스 상태를 알려 주세요"
                    chat.send { ChatContext.make(model: model) }
                    await waitForAnswer(chat)
                }
                dump(directory, tag: "filled", ui: ui)
                chat.draft = "마지막으로 한 번 더 알려 주세요"
                chat.send { ChatContext.make(model: model) }
                await waitForAnswer(chat)
                dump(directory, tag: "filled-last", ui: ui)
            }
            if UITestOptions.value("--ui-test-chat-keys") != nil { await keys(directory, chat: chat, ui: ui) }
        }
    }

    private static func waitForAnswer(_ chat: ChatController) async {
        let started = Date()
        while chat.isResponding, Date().timeIntervalSince(started) < 60 { try? await Task.sleep(for: .milliseconds(200)) }
        try? await Task.sleep(for: .seconds(1))
    }

    /// Types into the focused input with real key events: ⇧⏎ must add a line, ⏎ must send.
    private static func keys(_ directory: URL?, chat: ChatController, ui: BoardUIState) async {
        guard let window = NSApp.keyWindow else { return }
        func insert(_ text: String) { (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                    NSApp.sendEvent(event)
                }
            }
        }
        func note(_ text: String) {
            guard let directory else { return }
            let line = text + "\n"
            let url = directory.appendingPathComponent("keys.txt")
            if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() } else { try? line.write(to: url, atomically: true, encoding: .utf8) }
        }
        note("first responder: \(String(describing: type(of: window.firstResponder as Any)))")
        insert("서비스가")
        note("after typing: draft=\(chat.draft.debugDescription)")
        key(36, "\r", .shift)
        try? await Task.sleep(for: .milliseconds(300))
        note("after shift-return: draft=\(chat.draft.debugDescription) messages=\(chat.messages.count) responding=\(chat.isResponding)")
        insert("모두 몇 개야?")
        note("after second line: draft=\(chat.draft.debugDescription)")
        dump(directory, tag: "typed", ui: ui)
        key(36, "\r")
        try? await Task.sleep(for: .milliseconds(500))
        note("after return: draft=\(chat.draft.debugDescription) messages=\(chat.messages.count) responding=\(chat.isResponding) first=\(chat.messages.first?.text.debugDescription ?? "-")")
        dump(directory, tag: "sent", ui: ui)
        await waitForAnswer(chat)
        note("answer: \(chat.messages.last?.text.debugDescription ?? "-")")
        dump(directory, tag: "keys-answered", ui: ui)
    }

    static func dump(_ directory: URL?, tag: String, ui: BoardUIState) {
        guard let directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The tree is rebuilt on a layout change, so every step asks for it first and gives SwiftUI a moment.
        for window in NSApp.windows { NSAccessibility.post(element: window, notification: .layoutChanged) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        var lines = ["inspector shown: \(ui.inspectorShown)", "inspector tab: \(ui.inspectorPane.rawValue)", "sidebar hidden: \(ui.sidebarHidden)", "appearance: \(NSApp.effectiveAppearance.name.rawValue)"]
        let windows = NSApp.windows.filter(\.isVisible)
        for (index, window) in windows.enumerated() {
            lines.append("window \(index): title=‘\(window.title)’ key=\(window.isKeyWindow) frame=\(NSStringFromRect(window.frame))")
            if let frameView = window.contentView?.superview, let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
                frameView.cacheDisplay(in: frameView.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("\(tag)-window\(index).png"))
            }
            var tree: [String] = []
            outline(window, depth: 0, into: &tree)
            try? tree.joined(separator: "\n").write(to: directory.appendingPathComponent("\(tag)-window\(index)-ax.txt"), atomically: true, encoding: .utf8)
        }
        try? lines.joined(separator: "\n").write(to: directory.appendingPathComponent("\(tag)-windows.txt"), atomically: true, encoding: .utf8)
        var menu: [String] = []
        for top in NSApp.mainMenu?.items ?? [] { menuLines(top, depth: 0, into: &menu) }
        try? menu.joined(separator: "\n").write(to: directory.appendingPathComponent("\(tag)-menu.txt"), atomically: true, encoding: .utf8)
    }

    private static func menuLines(_ item: NSMenuItem, depth: Int, into lines: inout [String]) {
        if item.isSeparatorItem { return }
        let keys = item.keyEquivalent.isEmpty ? "" : " [" + (item.keyEquivalentModifierMask.contains(.shift) ? "⇧" : "") + (item.keyEquivalentModifierMask.contains(.option) ? "⌥" : "")
            + (item.keyEquivalentModifierMask.contains(.control) ? "⌃" : "") + (item.keyEquivalentModifierMask.contains(.command) ? "⌘" : "") + item.keyEquivalent.uppercased() + "]"
        lines.append(String(repeating: "  ", count: depth) + item.title + keys + (item.isEnabled ? "" : " (비활성)"))
        for sub in item.submenu?.items ?? [] { menuLines(sub, depth: depth + 1, into: &lines) }
    }

    private static func outline(_ node: Any, depth: Int, into lines: inout [String]) {
        guard depth < 16, let element = node as? NSAccessibilityProtocol else { return }
        let role = element.accessibilityRole()?.rawValue ?? "?"
        let label = element.accessibilityLabel() ?? ""
        let value = (element.accessibilityValue() as? String) ?? ""
        let title = element.accessibilityTitle() ?? ""
        if !(role == "?" && label.isEmpty && value.isEmpty && title.isEmpty) {
            lines.append(String(repeating: "  ", count: depth) + "\(role)" + (title.isEmpty ? "" : " title=‘\(title)’") + (label.isEmpty ? "" : " label=‘\(label.prefix(160))’") + (value.isEmpty ? "" : " value=‘\(value.prefix(160))’"))
        }
        for child in element.accessibilityChildren() ?? [] { outline(child, depth: depth + 1, into: &lines) }
    }
}

struct FixedAvailabilityChatModel: ChatModel {
    let state: ExplainAvailability
    static func state(for option: String?) -> ExplainAvailability? {
        let states: [String: ExplainAvailability] = ["off": .appleIntelligenceOff, "preparing": .preparing, "unsupported": .deviceUnsupported,
                                                     "language": .languageUnsupported, "unavailable": .unavailable]
        return option.flatMap { states[$0] }
    }
    func availability() -> ExplainAvailability { state }
    func reply(to request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: ExplainFailure.unavailable(state)) }
    }
}
#endif
