import SwiftUI
import AppKit
import LaunchBoardCore

/// Settings window with toolbar panels. SwiftUI's TabView in a Settings scene gives the macOS preferences toolbar,
/// titles the window after the visible panel and restores the last panel.
struct PreferencesView: View {
    @ObservedObject var model: BoardModel
    @AppStorage("settingsPanel") private var storedPanel = "general"
    /// DEBUG checks open a given panel without writing the remembered panel.
    @State private var override: String?
    private var panel: Binding<String> {
        Binding(get: { override ?? storedPanel }, set: { if override != nil { override = $0 } else { storedPanel = $0 } })
    }
    var body: some View {
        TabView(selection: panel) {
            GeneralSettingsView(model: model)
                .tabItem { Label("일반", systemImage: "gearshape") }.tag("general")
            MonitoringSettingsView(model: model)
                .tabItem { Label("모니터링", systemImage: "waveform.path.ecg") }.tag("monitoring")
            DeveloperToolsSettingsView(model: model)
                .tabItem { Label("개발자 도구", systemImage: "terminal") }.tag("tools")
            ServersSettingsView(model: model)
                .tabItem { Label("서버", systemImage: "server.rack") }.tag("servers")
            MCPSettingsView(model: model)
                .tabItem { Label("MCP", systemImage: "sparkles") }.tag("mcp")
        }
        .frame(width: 540)
        #if DEBUG
        .onAppear { if override == nil, model.demo, let panel = UITestOptions.settingsPanel { override = panel } }
        #endif
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var model: BoardModel
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    var body: some View {
        Form {
            Section {
                Toggle("메뉴 막대에 Launch Board 표시", isOn: $showMenuBarExtra)
            } footer: {
                Text(model.lifecycle.menuBarFooter).font(.callout).foregroundStyle(.secondary)
            }
            Section("종료할 때") {
                Text(model.lifecycle.quitExplanation).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct MonitoringSettingsView: View {
    @ObservedObject var model: BoardModel
    @StateObject private var items = LoginItemsModel()
    var body: some View {
        Form {
            Section {
                LabeledContent("현재 방식") { Text(model.lifecycle.modeTitle) }
                LabeledContent("수집기 연결") { Text(model.collectorStatusText).multilineTextAlignment(.trailing) }
                LabeledContent("앱 내 수집기 버전", value: CollectorAgent.version)
                LabeledContent("마지막 응답 버전", value: model.localHello?.collector.version ?? "응답 없음")
                if let version = model.localHello?.collector.version, version != CollectorAgent.version {
                    Text("실행 중인 수집기와 앱의 버전이 다릅니다. 필요하면 아래에서 등록 해제 후 다시 등록하세요. 재등록 중에는 수집이 잠시 중단됩니다.").font(.callout).foregroundStyle(.secondary)
                }
                Button("등록 상태 다시 확인") { items.reload() }
            } footer: {
                Text(model.lifecycle.modeExplanation).font(.callout).foregroundStyle(.secondary)
            }
            LoginItemSection(kind: .collector, items: items, demo: model.demo,
                             title: "백그라운드 수집기",
                             detail: "로그인하면 이 Mac의 서비스 수집기를 시작합니다. 창이나 앱 UI를 닫아도 수집과 원격 응답이 계속됩니다. 관리 대상 서비스는 변경하지 않습니다.")
            LoginItemSection(kind: .app, items: items, demo: model.demo,
                             title: "로그인 시 Launch Board 열기",
                             detail: "보드 앱 UI만 자동으로 엽니다. 수집기 등록과는 별개입니다.")
            Section {
                Button("로그인 항목 설정 열기…") { items.openLoginItemsSettings() }
            } footer: {
                Text(model.demo ? "데모 모드에서는 실제 등록 상태만 보여주며 등록·해제 버튼을 사용할 수 없습니다." : "등록과 해제는 위 버튼을 직접 눌렀을 때만 수행합니다. 앱을 실행하는 것만으로는 아무것도 등록하지 않습니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { items.reload() }
        // The person may change Login Items in System Settings while this window is open.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in items.reload() }
    }
}

private struct LoginItemSection: View {
    let kind: LoginItemKind
    @ObservedObject var items: LoginItemsModel
    /// Demo mode shows the real status read-only and never registers anything.
    let demo: Bool
    let title: String
    let detail: String
    var body: some View {
        let status = items.status[kind]
        Section {
            LabeledContent(title) {
                if let status {
                    Label(status.title, systemImage: status.symbol)
                } else {
                    Text("확인 중…").foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if let status {
                Text(status.explanation)
                    .font(.callout).foregroundStyle(.secondary)
            }
            if status?.canRegister == true, let issue = kind.registrationIssue() {
                Text(issue).font(.callout).foregroundStyle(.secondary)
            }
            if let message = items.message[kind] { Text(message).font(.callout).textSelection(.enabled) }
            HStack {
                Spacer()
                if items.working.contains(kind) { ProgressView().controlSize(.small) }
                Button("등록 해제") { items.unregister(kind) }
                    .disabled(demo || items.working.contains(kind) || status?.canUnregister != true)
                Button("등록") { items.register(kind) }
                    .disabled(demo || items.working.contains(kind) || status?.canRegister != true || kind.registrationIssue() != nil)
            }
        } footer: {
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// Editable form values for one SSH server. Holds no credentials: keys and passwords stay with ssh and its agent.
struct ServerDraft: Equatable {
    var name = ""
    var host = ""
    var user = ""
    var port = ""
    var automaticTool = true
    var remoteCLIPath = ""

    init() {}
    init(_ descriptor: ServerDescriptor) {
        name = descriptor.name
        guard case let .ssh(config) = descriptor.transport else { return }
        host = config.host; user = config.user ?? ""; port = config.port.map(String.init) ?? ""
        automaticTool = config.remoteCommand == CollectorPaths.defaultRemoteCommand
        remoteCLIPath = automaticTool ? "" : (config.remoteCommand.first ?? "")
    }
    /// Builds the descriptor, or explains the first problem. The identity file is never set from the UI.
    func descriptor(updating existing: ServerDescriptor?) -> Result<ServerDescriptor, DraftError> {
        let name = name.trimmingCharacters(in: .whitespaces), host = host.trimmingCharacters(in: .whitespaces)
        let user = user.trimmingCharacters(in: .whitespaces), path = remoteCLIPath.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return .failure(DraftError("이름을 입력하세요.")) }
        guard !host.isEmpty else { return .failure(DraftError("호스트를 입력하세요.")) }
        var portValue: Int?
        if !port.isEmpty {
            guard let value = Int(port), (1...65_535).contains(value) else { return .failure(DraftError("포트는 1–65535 사이의 숫자여야 합니다.")) }
            portValue = value
        }
        var previous: SSHTransportConfig?
        if case let .ssh(config)? = existing?.transport { previous = config }
        let unchangedCustomPath = !automaticTool && previous?.remoteCommand != CollectorPaths.defaultRemoteCommand && previous?.remoteCommand.first == remoteCLIPath
        let selectedPath = unchangedCustomPath ? remoteCLIPath : path
        if !automaticTool && selectedPath.isEmpty { return .failure(DraftError("연결 도구 경로를 입력하세요.")) }
        if !automaticTool && !unchangedCustomPath && !selectedPath.hasPrefix("/") {
            return .failure(DraftError("연결 도구 경로는 /로 시작하는 절대 경로여야 합니다."))
        }
        let command = automaticTool ? CollectorPaths.defaultRemoteCommand : [selectedPath] + (previous?.remoteCommand == CollectorPaths.defaultRemoteCommand ? ["bridge"] : Array(previous?.remoteCommand.dropFirst() ?? ["bridge"]))
        let config = SSHTransportConfig(host: host, user: user.isEmpty ? nil : user, port: portValue, identityFile: previous?.identityFile,
                                        remoteCommand: command,
                                        connectTimeoutSeconds: previous?.connectTimeoutSeconds ?? 10)
        do { _ = try config.sshArguments() } catch { return .failure(DraftError(error.localizedDescription)) }
        var descriptor = existing ?? ServerDescriptor(name: name, transport: .ssh(config))
        let targetChanged = existing.map { $0.transport != .ssh(config) } ?? false
        descriptor.name = name
        descriptor.transport = .ssh(config)
        // A different host, account or command is a different target: the old pin no longer vouches for it.
        if targetChanged { descriptor.pinnedServerID = nil; descriptor.pinnedUserName = nil; descriptor.pinnedUID = nil; descriptor.pinnedDomain = nil }
        return .success(descriptor)
    }
}

struct DraftError: Error, Equatable { let message: String; init(_ message: String) { self.message = message } }

/// Owns the probe's SSH process so editing the form can interrupt an in-flight read without affecting saved feeds.
final class ConnectionProbe: @unchecked Sendable {
    typealias ClientFactory = @Sendable (SSHTransportConfig) throws -> MonitorClient
    private let lock = NSLock()
    private let clientFactory: ClientFactory
    private var client: MonitorClient?
    private var cancelled = false
    init(clientFactory: @escaping ClientFactory = { try SSHCollectorClient(config: $0, timeout: 10) }) {
        self.clientFactory = clientFactory
    }
    func cancel() {
        lock.lock(); cancelled = true; let current = client; lock.unlock()
        current?.close()
    }
    func run(_ candidate: ServerDescriptor) -> String {
        do {
            guard case let .ssh(config) = candidate.transport else { return "원격 서버가 아닙니다." }
            lock.lock(); let stopped = cancelled; lock.unlock()
            if stopped { return "취소됨" }
            let opened = try clientFactory(config)
            lock.lock(); client = opened; let stopAfterOpen = cancelled; lock.unlock()
            defer { opened.close() }
            if stopAfterOpen { opened.close(); return "취소됨" }
            let connection = try MonitorConnection(descriptor: candidate, client: opened)
            let app = config.remoteCommand == CollectorPaths.defaultRemoteCommand ? "표준 위치 앱·연결 도구: 응답 확인" : "사용자 지정 연결 도구: 응답 확인 · 앱 위치: 미확인"
            return "\(app) · 수집기: 연결됨 · 수집기 버전 \(connection.hello.collector.version). 서버 신원은 저장 후 별도 확인이 필요합니다."
        } catch {
            lock.lock(); let stopped = cancelled; lock.unlock()
            if stopped { return "취소됨" }
            return "연결 확인 실패: \(error.localizedDescription) 응답하지 않은 단계의 상태는 미확인입니다."
        }
    }
}

struct ConnectionCheckGate {
    private(set) var revision = UUID()
    mutating func invalidate() { revision = UUID() }
    func accepts(_ candidate: UUID, cancelled: Bool) -> Bool { !cancelled && revision == candidate }
}

struct ServersSettingsView: View {
    @ObservedObject var model: BoardModel
    @State private var selection: UUID?
    @State private var draft = ServerDraft()
    /// The entry as the form loaded it. Saving is refused when the list was reloaded meanwhile and this entry changed or disappeared.
    @State private var editing: ServerDescriptor?
    @State private var adding = false
    @State private var problem: String?
    @State private var removing: RemoteServer?
    @State private var advanced = false
    @State private var checkTask: Task<Void, Never>?
    @State private var activeProbe: ConnectionProbe?
    @State private var checkResult: String?
    @State private var checkGate = ConnectionCheckGate()
    @State private var trustTarget: TrustTarget?

    var body: some View {
        Form {
            Section {
                if model.remotes.isEmpty {
                    Text("등록한 원격 Mac이 없습니다.").foregroundStyle(.secondary)
                }
                ForEach(model.remotes) { remote in
                    Button { select(remote) } label: {
                        HStack {
                            Label(remote.descriptor.name, systemImage: "server.rack")
                            Spacer()
                            Label(remote.health.title, systemImage: remote.health.symbol).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                            if selection == remote.id && !adding { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(remote.descriptor.name), \(remote.health.title)")
                }
                HStack {
                    Button("서버 추가…") { invalidateCheck(); adding = true; selection = nil; editing = nil; draft = ServerDraft(); advanced = false; problem = nil }
                    Spacer()
                    Button("삭제…") { removing = model.remote(selection ?? UUID()) }.disabled(selection == nil || adding)
                }
                // Shared for every server action, so a refused save, a stale delete or an unreadable file stays visible without a selection.
                if let serversError = model.serversError { Text(serversError).font(.callout).foregroundStyle(.red) }
            } header: {
                Text("원격 Mac")
            } footer: {
                Text(model.demo ? "데모 모드 · 합성 서버이며 변경 내용은 저장되지 않고 연결도 하지 않습니다." : "원격 서비스는 조회 전용입니다. 지원하는 수집기와 확인된 신원에서는 서버 그룹을 편집할 수 있습니다. 비밀번호나 키는 저장하지 않습니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if adding || selection != nil {
                Section(adding ? "새 서버" : "서버 설정") {
                    TextField("이름", text: $draft.name, prompt: Text("예: Studio"))
                    TextField("호스트", text: $draft.host, prompt: Text("ssh 별칭 또는 호스트 이름"))
                    DisclosureGroup("고급 설정", isExpanded: $advanced) {
                        TextField("SSH 사용자", text: $draft.user, prompt: Text("비우면 SSH 기본값"))
                        TextField("SSH 포트", text: $draft.port, prompt: Text("비우면 SSH 기본값"))
                        Toggle("표준 앱 위치에서 자동 찾기", isOn: $draft.automaticTool)
                        if !draft.automaticTool {
                            TextField("연결 도구 경로", text: $draft.remoteCLIPath, prompt: Text("/경로/Launch Board.app/Contents/Helpers/launchboard"))
                            Text("앱 안에 포함된 연결 도구의 경로입니다. 터미널용 CLI 링크 설치는 필요하지 않습니다.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
                    if let checkResult { Text(checkResult).font(.callout).textSelection(.enabled) }
                    HStack {
                        Spacer()
                        Button(checkTask == nil ? "연결 확인" : "확인 취소") { checkTask == nil ? checkConnection() : invalidateCheck() }
                            .disabled(model.demo)
                        Button("취소") { cancel() }
                        Button(adding ? "추가" : "저장") { save() }.keyboardShortcut(.defaultAction)
                            .disabled(!adding && draft == editing.map(ServerDraft.init))
                    }
                }
                if let remote = model.remote(selection ?? UUID()), !adding { identity(remote) }
                Section {
                    Text("처음 연결할 때는 ssh가 이미 신뢰한 호스트 키(known_hosts)만 허용합니다. 연결되면 서버 신원을 보여주고 직접 신뢰를 확인해야 서비스 목록을 표시합니다. 호스트, 사용자, 포트나 경로를 바꾸면 신뢰를 다시 확인합니다.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(item: $trustTarget) { target in TrustSheet(model: model, descriptorID: target.id) }
        .formStyle(.grouped)
        .frame(minHeight: 560)
        .onChange(of: draft) { _, _ in invalidateCheck() }
        .onDisappear { invalidateCheck() }
        .confirmationDialog("‘\(removing?.descriptor.name ?? "")’ 서버를 목록에서 삭제할까요?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { remote in
            Button("삭제") {
                if model.removeServer(remote.descriptor) { selection = nil; editing = nil; problem = nil } else { reloadForm() }
                removing = nil
            }
            Button("취소", role: .cancel) { removing = nil }
        } message: { _ in
            Text("이 Mac의 연결 설정만 지웁니다. 원격 Mac의 수집기와 서비스는 그대로입니다.")
        }
    }

    @ViewBuilder func identity(_ remote: RemoteServer) -> some View {
        Section("신원") {
            if let pinned = remote.descriptor.pinnedServerID {
                LabeledContent("고정한 서버 ID", value: pinned.description).textSelection(.enabled)
                if let user = remote.descriptor.pinnedUserName { LabeledContent("고정한 계정", value: user + (remote.descriptor.pinnedUID.map { " (uid \($0))" } ?? "")) }
            } else {
                LabeledContent("고정한 서버 ID", value: "아직 없음")
            }
            LabeledContent("상태") { Label(remote.health.title, systemImage: remote.health.symbol) }
            if let detail = remote.health.detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                if case .needsTrust = remote.health {
                    Button("신원 확인…") { trustTarget = TrustTarget(id: remote.id) }
                }
                if remote.descriptor.pinnedServerID != nil {
                    Button("신원 고정 해제…") { model.forgetPin(remote.id) }
                        .help("다음 연결 때 서버 신원을 다시 확인합니다.")
                }
                Button("다시 연결") { model.retry(remote.id) }
            }
        }
    }

    func select(_ remote: RemoteServer) {
        invalidateCheck(); adding = false; selection = remote.id; editing = remote.descriptor; draft = ServerDraft(remote.descriptor); advanced = false; problem = nil
    }
    func cancel() {
        invalidateCheck(); problem = nil
        if adding { adding = false } else if let remote = model.remote(selection ?? UUID()) { editing = remote.descriptor; draft = ServerDraft(remote.descriptor) }
    }
    /// After a refused save: show the entry as it is now (or close the form if it was removed) together with the reason.
    func reloadForm() {
        invalidateCheck()
        if let remote = model.remote(selection ?? UUID()) { editing = remote.descriptor; draft = ServerDraft(remote.descriptor) }
        else { selection = nil; editing = nil }
        problem = nil
    }
    func save() {
        invalidateCheck()
        if !adding && editing == nil { return }
        switch draft.descriptor(updating: adding ? nil : editing) {
        case let .failure(error): problem = error.message
        case let .success(descriptor):
            let saved = adding ? model.addServer(descriptor) : model.updateServer(descriptor, original: editing!)
            if saved { adding = false; selection = descriptor.id; editing = descriptor; draft = ServerDraft(descriptor); problem = nil }
            else if adding { problem = nil }
            else { reloadForm() }
        }
    }
    func invalidateCheck() {
        checkGate.invalidate(); activeProbe?.cancel(); activeProbe = nil; checkTask?.cancel(); checkTask = nil; checkResult = nil
    }
    func checkConnection() {
        let candidate: ServerDescriptor
        switch draft.descriptor(updating: adding ? nil : editing) {
        case let .failure(error): problem = error.message; return
        case let .success(descriptor): candidate = descriptor
        }
        problem = nil; invalidateCheck()
        let generation = checkGate.revision
        let checkedDraft = draft, checkedSelection = selection, checkedAdding = adding, checkedEditing = editing
        let probe = ConnectionProbe(); activeProbe = probe
        checkResult = "연결 확인 중…"
        checkTask = Task {
            let report = await Task.detached(priority: .utility) { probe.run(candidate) }.value
            guard checkGate.accepts(generation, cancelled: Task.isCancelled),
                  draft == checkedDraft, selection == checkedSelection, adding == checkedAdding, editing == checkedEditing else { return }
            checkResult = report; checkTask = nil; activeProbe = nil
        }
    }
}
