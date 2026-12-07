import SwiftUI
import AppKit
import LaunchBoardCore

/// The two MCP permissions, read from and written to the collector data root so `launchboard mcp` sees them without the app.
/// Demo mode keeps them in memory and never writes the person's settings.
@MainActor
final class MCPSettingsModel: ObservableObject {
    @Published private(set) var settings = MCPSettings.off
    @Published private(set) var problem: String?
    private var store: MCPSettingsStore?

    func reload(store: MCPSettingsStore?) {
        self.store = store
        guard let store else { problem = nil; return }
        let effective = store.effective()
        settings = effective.settings; problem = effective.problem
    }
    func set(_ change: (inout MCPSettings) -> Void) {
        var next = settings
        change(&next)
        guard let store else { settings = next; return }
        do { try store.save(next); settings = next; problem = nil }
        catch { problem = "설정을 저장하지 못했습니다. \(error.localizedDescription)"; reload(store: store) }
    }
}

struct MCPSettingsView: View {
    @ObservedObject var model: BoardModel
    @StateObject private var mcp = MCPSettingsModel()
    @State private var copied: String?

    private var command: String {
        MCPConnectionCommand.executable(home: FileManager.default.homeDirectoryForCurrentUser,
                                        helper: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/launchboard"), demo: model.demo) + " mcp"
    }

    var body: some View {
        Form {
            Section {
                Text("Claude Code, Codex 같은 AI 에이전트가 이 Mac과 등록한 원격 Mac의 서비스를 조회·분석하게 합니다. 에이전트가 앱 내부 CLI를 표준 입출력(stdio)으로 실행하며 네트워크 포트를 열지 않습니다.")
                    .font(.callout).foregroundStyle(.secondary)
                CommandRow(title: "Claude Code", text: "claude mcp add launchboard -- \(command)", copied: $copied)
                CommandRow(title: "Codex", text: "codex mcp add launchboard -- \(command)", copied: $copied)
            } header: {
                Text("AI 에이전트 연결 (MCP)")
            } footer: {
                Text("명령을 터미널에서 직접 실행하세요. 앱은 에이전트 설정 파일을 바꾸지 않습니다. 조회에는 백그라운드 수집기가 필요하고, 원격 Mac은 신원을 고정한 서버만 읽기 전용으로 조회합니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Toggle("MCP 제어 허용", isOn: Binding(get: { mcp.settings.allowControl }, set: { value in mcp.set { $0.allowControl = value } }))
                Text("켜면 에이전트가 요청마다 묻지 않고 이 Mac의 내 LaunchAgent(~/Library/LaunchAgents의 내 일반 plist)를 시작·재시작·중지할 수 있습니다. 시스템 서비스·원격 Mac은 제어하지 않으며, 모든 요청과 결과가 이벤트 기록에 ‘MCP’로 남습니다.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("MCP 로그 읽기 허용", isOn: Binding(get: { mcp.settings.allowLogs }, set: { value in mcp.set { $0.allowLogs = value } }))
                Text("켜면 서비스 정의에 지정된 stdout/stderr 로그 파일의 마지막 최대 64KB를 에이전트가 읽을 수 있습니다. 로그에는 개인 정보가 있을 수 있습니다. 이 Mac의 로그만 해당합니다.")
                    .font(.callout).foregroundStyle(.secondary)
                if let problem = mcp.problem { Text(problem).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            } header: {
                Text("권한")
            } footer: {
                Text(model.demo ? "데모 모드에서는 실제 설정을 바꾸지 않습니다." : "기본값은 둘 다 꺼짐입니다. 바꾸면 실행 중인 MCP 연결에도 다음 요청부터 적용됩니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { mcp.reload(store: model.mcpSettingsStore) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in mcp.reload(store: model.mcpSettingsStore) }
    }
}

private struct CommandRow: View {
    let title: String
    let text: String
    @Binding var copied: String?
    var body: some View {
        LabeledContent(title) {
            HStack(alignment: .firstTextBaseline) {
                Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled).lineLimit(3).multilineTextAlignment(.leading)
                Button(copied == text ? "복사됨" : "복사") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = text
                }
                .accessibilityLabel("\(title) 연결 명령 복사")
            }
        }
    }
}

/// Which executable the copyable connection command names.
enum MCPConnectionCommand {
    /// `~/.local/bin/launchboard` only when it is the symlink to this app's own helper; anything else (missing, a regular file,
    /// a link to an older or other app) would start a different program, so the helper's own path is used (quoted: the bundle name has a space).
    /// Demo mode shows the standard link so checks and screenshots carry no local path.
    static func executable(home: URL, helper: URL, demo: Bool) -> String {
        if demo { return "~/.local/bin/launchboard" }
        let link = home.appendingPathComponent(".local/bin/launchboard")
        func canonical(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path),
           canonical(URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent())) == canonical(helper),
           FileManager.default.isExecutableFile(atPath: link.path) {
            return "~/.local/bin/launchboard"
        }
        return "\"\(helper.standardizedFileURL.path)\""
    }
}
