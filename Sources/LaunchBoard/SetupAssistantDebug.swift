import SwiftUI
import AppKit
import ApplicationServices
import LaunchBoardCore

/// What a demo board shows in the sheet where a real one reads definition files: invented names for the invented services, so a demo (and the
/// checks that use it) never reads this Mac's definitions.
enum SetupDemo {
    static func facts(for row: SetupCandidate) -> SetupLocalFacts? {
        guard row.isLocalServer else { return SetupLocalFacts() }
        switch row.label {
        case "dev.example.atlas": return SetupLocalFacts(program: "atlas-api.js", interpreter: "node", programRoot: "~", programDepth: 2, definitionFolder: "~/Library/LaunchAgents")
        case "dev.example.sync": return SetupLocalFacts(program: "sync-helper", programRoot: "/Applications", programDepth: 3, definitionFolder: "/Library/LaunchAgents")
        case "dev.example.render": return SetupLocalFacts(program: "render-queue", programRoot: "~", programDepth: 1, definitionFolder: "~/Library/LaunchAgents")
        case "dev.example.backup": return SetupLocalFacts(program: "backup-agent", programRoot: "~", programDepth: 3, definitionFolder: "~/Library/LaunchAgents")
        case "dev.example.database": return SetupLocalFacts(program: "postgres", programRoot: "/opt/homebrew", programDepth: 2, definitionFolder: "~/Library/LaunchAgents")
        case "dev.example.preview": return SetupLocalFacts(definitionFolder: "~/Library/LaunchAgents")
        default: return SetupLocalFacts()
        }
    }
}

#if DEBUG
/// Verification-only, like `ChatDebug`: stand-ins for the system model so the states of the sheet that are hard to get from the real one can be
/// seen. `--demo --ui-test-setup-model canned|slow|fail` (and `--ui-test-explain off|preparing|unsupported|language|unavailable` for the
/// fallback). Without them the real system model is used.
@MainActor
enum SetupAssistantDebug {
    /// The controller of the sheet that is open, for the check script to press the same buttons the person would.
    static weak var controller: SetupAssistantController?

    static func model() -> (any SetupAssistantModel)? {
        if let mode = UITestOptions.value("--ui-test-setup-model").flatMap(ScriptedSetupModel.Mode.init(rawValue:)) { return ScriptedSetupModel(mode: mode) }
        return FixedAvailabilitySetupModel.state(for: UITestOptions.value("--ui-test-explain")).map { FixedAvailabilitySetupModel(state: $0) }
    }
}

/// `canned` answers each service by its source after a short wait; `slow` never answers (the progress stays on screen); `fail` always fails.
struct ScriptedSetupModel: SetupAssistantModel {
    enum Mode: String { case canned, slow, fail }
    let mode: Mode
    func availability() -> ExplainAvailability { .available }
    func suggestions(for request: SetupBatchRequest) async throws -> [SetupSuggestionDraft] {
        switch mode {
        case .fail: throw ExplainFailure.other
        case .slow:
            try await Task.sleep(for: .seconds(3_600))
            return []
        case .canned:
            try await Task.sleep(for: .milliseconds(900))
            return request.prompt.components(separatedBy: "\n").dropFirst().compactMap { line in
                let columns = line.components(separatedBy: " | ")
                guard columns.count >= 3 else { return nil }
                let source = columns[2]
                if source.hasPrefix("직접 띄움") { return SetupSuggestionDraft(serviceID: columns[0], explanation: "사용자가 직접 띄운 프로그램으로 보입니다.", suggestion: .mine, reason: "앱 밖의 직접 실행 경로") }
                if source.hasPrefix("앱이 설치함") { return SetupSuggestionDraft(serviceID: columns[0], explanation: "설치한 앱이 등록한 도우미로 보입니다.", suggestion: .appHelper, reason: "앱 번들이 근거") }
                return SetupSuggestionDraft(serviceID: columns[0], explanation: "하는 일은 알 수 없습니다.", suggestion: .unsure, reason: "근거 부족")
            }
        }
    }
}

struct FixedAvailabilitySetupModel: SetupAssistantModel {
    let state: ExplainAvailability
    static func state(for option: String?) -> ExplainAvailability? { FixedAvailabilityChatModel.state(for: option) }
    func availability() -> ExplainAvailability { state }
    func suggestions(for request: SetupBatchRequest) async throws -> [SetupSuggestionDraft] { throw ExplainFailure.unavailable(state) }
}

/// The accessibility tree as the system's own API reads it (`AXUIElement`, the interface System Events and VoiceOver use), asked of this very
/// process. `ChatQA.dump` walks `NSAccessibility` objects, which lists SwiftUI's content only down to a group; this goes through the same
/// bridge an assistive client does. It needs no permission when the question is about the asking process, and it changes nothing. An
/// in-process question is answered on the thread that asks, and SwiftUI reads its bindings (main-actor isolated) while answering, so it is
/// asked on the main thread: asked from another it trapped on the actor check.
enum SetupAXDump {
    private static func text(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { return nil }
        if let string = value as? String { return string.isEmpty ? nil : string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private static func walk(_ element: AXUIElement, depth: Int, into lines: inout [String]) {
        guard depth < 24, lines.count < 1_500 else { return }
        let role = text(element, kAXRoleAttribute) ?? "?"
        var parts = [String(repeating: "  ", count: depth) + role]
        if let subrole = text(element, kAXSubroleAttribute) { parts.append("subrole=\(subrole)") }
        if let title = text(element, kAXTitleAttribute) { parts.append("title=‘\(title.prefix(120))’") }
        if let description = text(element, kAXDescriptionAttribute) { parts.append("description=‘\(description.prefix(160))’") }
        if let value = text(element, kAXValueAttribute) { parts.append("value=‘\(value.prefix(120))’") }
        if let identifier = text(element, "AXIdentifier") { parts.append("id=\(identifier)") }
        lines.append(parts.joined(separator: " "))
        for child in children(element) { walk(child, depth: depth + 1, into: &lines) }
    }

    /// Every window of this process, as lines; or one line saying why the system refused.
    static func lines() -> [String] {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var windows: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
        guard status == .success, let list = windows as? [AXUIElement] else { return ["AXUIElement windows: error \(status.rawValue) (\(status == .apiDisabled ? "API disabled: this process is not trusted" : "see AXError"))"] }
        var lines: [String] = []
        for (index, window) in list.enumerated() {
            lines.append("== window \(index)")
            walk(window, depth: 0, into: &lines)
        }
        return lines
    }
}

/// Verification-only scripting of the sheet for a Mac where the automation tools are not available (see `ChatQA`): opens it, presses the same
/// controller functions the buttons call, and writes the window list, the accessibility tree and a bitmap of each window at every step.
/// `--ui-test-setup open --ui-test-dump <dir>` opens the sheet; `--ui-test-setup flow` also checks the suggested rows, adds them, closes the
/// sheet and dumps the board; `--ui-test-setup-wait <seconds>` is how long it waits before each dump (default 4).
@MainActor
enum SetupQA {
    private static var started = false

    /// What the system's accessibility API (the System Events path) reads, written beside the other dumps.
    static func systemTree(_ directory: URL?, tag: String) async {
        guard let directory else { return }
        let lines = SetupAXDump.lines()
        try? lines.joined(separator: "\n").write(to: directory.appendingPathComponent("\(tag)-axapi.txt"), atomically: true, encoding: .utf8)
    }

    static func start(model: BoardModel, ui: BoardUIState) {
        let mode = UITestOptions.value("--ui-test-setup")
        guard mode == "open" || mode == "flow" || mode == "dismiss", !started else { return }
        started = true
        let directory = UITestOptions.value("--ui-test-dump").map { URL(fileURLWithPath: $0, isDirectory: true) }
        let wait = UITestOptions.value("--ui-test-setup-wait").flatMap(Double.init) ?? 4
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            ChatQA.dump(directory, tag: "board-before", ui: ui)
            await systemTree(directory, tag: "board-before")
            ui.setupShown = true
            try? await Task.sleep(for: .seconds(1))
            ChatQA.dump(directory, tag: "setup-opening", ui: ui)
            try? await Task.sleep(for: .seconds(wait))
            ChatQA.dump(directory, tag: "setup-opened", ui: ui)
            await systemTree(directory, tag: "setup-opened")
            guard mode != "open", let controller = SetupAssistantDebug.controller else { return }
            if mode == "flow" {
                controller.selectSuggested()
                try? await Task.sleep(for: .milliseconds(600))
                ChatQA.dump(directory, tag: "setup-suggested-checked", ui: ui)
                await systemTree(directory, tag: "setup-suggested-checked")
                controller.addChecked()
                try? await Task.sleep(for: .milliseconds(600))
                ChatQA.dump(directory, tag: "setup-added", ui: ui)
                ui.setupShown = false
                try? await Task.sleep(for: .seconds(1))
                ChatQA.dump(directory, tag: "board-after-add", ui: ui)
            } else {
                // The person keeps the first suggestion and tells the assistant not to ask about the rest; then looks at what was skipped.
                if let first = controller.offered.first { controller.setChecked(first.key, true) }
                controller.dismissUnchecked()
                try? await Task.sleep(for: .milliseconds(600))
                ChatQA.dump(directory, tag: "setup-dismissed", ui: ui)
                await systemTree(directory, tag: "setup-dismissed")
                controller.showsSkipped = true
                try? await Task.sleep(for: .seconds(wait))
                ChatQA.dump(directory, tag: "setup-skipped-shown", ui: ui)
                await systemTree(directory, tag: "setup-skipped-shown")
            }
        }
    }
}
#endif
