import SwiftUI
import AppKit
import LaunchBoardCore

@MainActor
final class CLISettingsModel: ObservableObject {
    @Published private(set) var state: CLIInstallation.State?
    @Published private(set) var terminalLinked = false
    @Published private(set) var canRemove = false
    @Published private(set) var message: String?
    let installation: CLIInstallation
    let stableApp: Bool

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let app = Bundle.main.bundleURL.standardizedFileURL
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) } ?? ""
        let zdotdir = ProcessInfo.processInfo.environment["ZDOTDIR"]
        installation = CLIInstallation(home: home, helper: app.appendingPathComponent("Contents/Helpers/launchboard"),
                                       supportedShell: shell == "/bin/zsh" && (zdotdir == nil || zdotdir == home.path))
        stableApp = app.deletingLastPathComponent().path == "/Applications" || app.deletingLastPathComponent() == home.appendingPathComponent("Applications")
    }
    func reload() {
        message = nil
        do { state = try installation.state() }
        catch { state = nil; message = error.localizedDescription }
        do { terminalLinked = try installation.terminalLinked() }
        catch {
            terminalLinked = false
            message = [message, error.localizedDescription].compactMap { $0 }.joined(separator: "\n")
        }
        do { canRemove = try installation.canRemove() }
        catch { canRemove = false; message = [message, error.localizedDescription].compactMap { $0 }.joined(separator: "\n") }
    }
    func install() { perform { guard stableApp else { throw CLIInstallation.Problem("응용 프로그램 폴더의 앱에서 설치하세요.") }; try installation.install() } }
    func connect() { perform { try installation.connectTerminal() } }
    func uninstall() { perform { try installation.uninstall() } }
    private func perform(_ action: () throws -> Void) {
        do { try action(); reload() }
        catch { let problem = error.localizedDescription; reload(); message = problem }
    }
}

struct DeveloperToolsSettingsView: View {
    @ObservedObject var model: BoardModel
    @StateObject private var cli = CLISettingsModel()
    @State private var removing = false
    var body: some View {
        Form {
            Section {
                LabeledContent("CLI 상태", value: cli.state?.title ?? "확인할 수 없음")
                LabeledContent("앱에 포함된 버전", value: CollectorAgent.version)
                LabeledContent("설치 위치") { Text("~/.local/bin/launchboard").textSelection(.enabled) }
                if !cli.stableApp {
                    Text("응용 프로그램 폴더에 설치한 Launch Board에서 CLI를 설치하세요. 다운로드 폴더의 앱을 지워도 연결이 끊어지지 않도록 합니다.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let message = cli.message { Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                HStack {
                    Button("상태 다시 확인") { cli.reload() }
                    Spacer()
                    Button("제거…") { removing = true }
                        .disabled(model.demo || !cli.canRemove)
                    Button(cli.state == .repair ? "연결 복구" : "CLI 설치") { cli.install() }
                        .disabled(model.demo || !cli.stableApp || !(cli.state == .absent || cli.state == .repair))
                }
            } header: {
                Text("명령줄 도구")
            } footer: {
                Text("CLI는 앱 내부 실행 파일에 연결됩니다. 같은 위치의 앱을 업데이트하면 CLI도 함께 갱신됩니다. 온라인 새 버전 확인은 제공하지 않습니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("터미널 연결") {
                LabeledContent("zsh PATH 설정", value: cli.terminalLinked ? "설정됨 · 새 터미널부터 적용" : "미설정")
                Button("터미널에 연결") { cli.connect() }
                    .disabled(model.demo || cli.state != .connected || cli.terminalLinked || !cli.installation.supportedShell)
                Text("연결하면 ~/.zprofile에 ~/.local/bin을 PATH에 추가하는 줄을 넣습니다. 기존 설정의 복구 사본을 보관합니다. 새 터미널 창에서 launchboard --version으로 확인하세요.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("사용자 지정 zsh 설정이나 다른 셸은 자동 확인하지 않습니다. 다른 launchboard 명령이 먼저 실행되면 PATH 순서를 확인하세요.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("서비스 조회") {
                Text("서비스·부하 조회에는 백그라운드 수집기가 필요합니다. 설정 > 모니터링에서 등록하고 연결 상태를 확인하세요. AI 에이전트 연결은 설정 > MCP를 참고하세요.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 530)
        .onAppear { cli.reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in cli.reload() }
        .confirmationDialog("CLI 연결을 제거할까요?", isPresented: $removing) {
            Button("CLI 연결 제거", role: .destructive) { cli.uninstall() }
        } message: {
            Text("이 앱이 만든 명령 링크만 제거합니다. 앱과 수집기, 다른 프로그램도 사용할 수 있는 PATH 설정은 유지됩니다.")
        }
    }
}
