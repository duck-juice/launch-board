import SwiftUI
import AppKit
import LaunchBoardCore

@main
struct LaunchBoardApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @FocusedObject private var focusedUI: BoardUIState?
    // Shared with the app delegate so observation starts with the app, not when a window first appears.
    @StateObject private var model = BoardModel.shared
    @StateObject private var ui = BoardUIState()
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    init() {
        #if DEBUG
        // Before anything reads the demo data: the board model is created lazily, after this.
        if let scenario = UITestOptions.demoSet { DemoData.scenario = scenario }
        #endif
    }
    var body: some Scene {
        Window("Launch Board", id: "board") {
            BoardView(model: model, ui: ui)
                .frame(minWidth: ui.inspectorShown ? 1080 : 700, minHeight: 460)
                .focusedSceneObject(ui)
                .background(BoardWindowOpener(delegate: delegate, model: model, ui: ui))
                .background(BoardWindowMinimumWidth(inspectorShown: ui.inspectorShown))
                .onAppear {
                    #if DEBUG
                    UITestOptions.applyAppearance()
                    UITestOptions.applyState(model: model, ui: ui)
                    UITestOptions.presentConfirmation(model: model, ui: ui)
                    #endif
                }
                #if DEBUG
                .background(UITestWindowHook())
                #endif
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("Launch Board에 관하여") { AboutPanel.show() }
            }
            CommandGroup(after: .newItem) {
                Button("서비스 검색") { focusedUI?.searchPresented = true }
                    .keyboardShortcut(AppShortcut.search.key, modifiers: AppShortcut.search.modifiers).disabled(focusedUI == nil)
            }
            CommandGroup(before: .toolbar) {
                Button("새로고침") { model.refreshAll() }.keyboardShortcut(AppShortcut.refresh.key, modifiers: AppShortcut.refresh.modifiers).disabled(model.busy)
                #if DEBUG
                Toggle("합성 데모 데이터 사용", isOn: Binding(get: { model.demo }, set: { if $0 != model.demo { model.changeSource() } }))
                    .disabled(model.busy)
                #endif
            }
            CommandGroup(after: .sidebar) {
                // Titles reflect the current state, as the HIG asks for show/hide items.
                Button(ui.sidebarHidden ? "사이드바 보기" : "사이드바 가리기") { focusedUI?.toggleSidebar() }
                    .keyboardShortcut(AppShortcut.sidebar.key, modifiers: AppShortcut.sidebar.modifiers).disabled(focusedUI == nil)
                Button(ui.inspectorShown ? "인스펙터 가리기" : "인스펙터 보기") { focusedUI?.toggleInspector() }
                    .keyboardShortcut(AppShortcut.inspector.key, modifiers: AppShortcut.inspector.modifiers).disabled(focusedUI == nil)
                // ⌥⌘I stays for the macOS convention; a menu item has one key, so the second one is an item of its own.
                Button(ui.inspectorShown ? "인스펙터 가리기" : "인스펙터 보기") { focusedUI?.toggleInspector() }
                    .keyboardShortcut(AppShortcut.inspectorAlternate.key, modifiers: AppShortcut.inspectorAlternate.modifiers).disabled(focusedUI == nil)
                Button("서버 정보") { if let focusedUI { focusedUI.showServerInfo(model: model) } }
                    .keyboardShortcut(AppShortcut.serverInfo.key, modifiers: AppShortcut.serverInfo.modifiers).disabled(focusedUI == nil)
                // The same popover as the toolbar's scope button, so the scope can be changed without the mouse (persona round 1, item 3).
                Button("서버 범위 선택…") { focusedUI?.toggleScopePicker() }
                    .keyboardShortcut(AppShortcut.serverScope.key, modifiers: AppShortcut.serverScope.modifiers).disabled(focusedUI == nil)
                // A view option, so a checkmark item rather than one whose title flips (D-0026). The toolbar button is the same value.
                // Off where the list folds its groups itself ("내 서비스", a group); the toolbar button is off under the same condition.
                Toggle(AppShortcut.grouping.title, isOn: $model.grouping)
                    .keyboardShortcut(AppShortcut.grouping.key, modifiers: AppShortcut.grouping.modifiers).disabled(focusedUI == nil || !model.groupingAvailable)
                ChatMenuItem(ui: ui)
            }
            CommandMenu("서비스") {
                ServiceMenuItems(model: model, ui: focusedUI, row: model.selectedRow, rows: model.selectedRows)
            }
            CommandMenu("내 서비스") {
                Button("새 서비스 찾기…") { focusedUI?.setupShown = true }.disabled(focusedUI == nil)
            }
            // Quit says what it stops: in collector mode only the UI ends, in local-only mode observation ends too.
            CommandGroup(replacing: .appTermination) {
                Button(model.lifecycle.quitTitle) { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            CommandGroup(replacing: .help) {
                HelpMenuItems()
            }
        }
        Settings { PreferencesView(model: model) }
        Window("키보드 단축키", id: "shortcuts") { ShortcutsHelpView() }
            .windowResizability(.contentSize)
        Window(GlossaryHelpView.windowTitle, id: "glossary") { GlossaryHelpView() }
            .windowResizability(.contentSize)
        MenuBarExtra(isInserted: $showMenuBarExtra) {
            MenuContents(model: model, ui: ui)
        } label: {
            Image(nsImage: MenuBarIcon.image(attention: model.attention > 0))
                .accessibilityLabel(model.attention > 0 ? "Launch Board, 주의 필요 \(model.attention)개" : "Launch Board")
        }
        .menuBarExtraStyle(.menu)
    }
}

/// SwiftUI's changing frame minimum does not resize an already-open NSWindow when the inspector appears.
private struct BoardWindowMinimumWidth: NSViewRepresentable {
    let inspectorShown: Bool
    func makeNSView(context: Context) -> MinimumWidthView { MinimumWidthView() }
    func updateNSView(_ view: MinimumWidthView, context: Context) { view.minimumWidth = inspectorShown ? 1080 : 700 }

    final class MinimumWidthView: NSView {
        var minimumWidth: CGFloat = 700 { didSet { applyMinimum() } }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyMinimum() }
        private func applyMinimum() {
            guard let window else { return }
            window.contentMinSize = NSSize(width: minimumWidth, height: 460)
            if window.contentLayoutRect.width < minimumWidth {
                // contentLayoutRect excludes the title/toolbar area; using it here shrinks the window.
                let contentHeight = window.contentRect(forFrameRect: window.frame).height
                window.setContentSize(NSSize(width: minimumWidth, height: max(contentHeight, 460)))
            }
        }
    }
}

/// Keeps the app (and observation) alive after the board window closes, and reopens it from the Dock
/// even when the menu bar extra is hidden.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var openBoard: (() -> Void)?
    /// Observation follows the app's lifetime: it begins here even if no board window is ever shown,
    /// and closing the window (X, ⌘W) does not stop it.
    /// Appearance is never set here: the app follows the system setting (D-0004).
    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        BoardModel.shared.begin()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let openBoard else { return true }
        openBoard()
        return false
    }
}

/// Captures the scene's `openWindow` action for the app delegate.
private struct BoardWindowOpener: View {
    let delegate: AppDelegate
    let model: BoardModel
    let ui: BoardUIState
    @Environment(\.openWindow) private var openWindow
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif
    var body: some View {
        Color.clear.onAppear {
            delegate.openBoard = { [openWindow] in openWindow(id: "board") }
            #if DEBUG
            if UITestOptions.settingsPanel != nil { openSettings() }
            ChatQA.start(model: model, ui: ui)
            GroupingQA.start(model: model, ui: ui)
            SetupQA.start(model: model, ui: ui)
            #endif
        }
    }
}

/// Menu bar status. Every line states its own freshness: the collector, this app's list and each remote Mac separately.
struct MenuContents: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var ui: BoardUIState
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(model.demo ? "합성 데모 데이터" : "이 Mac · \(model.services.count)개 서비스" + (model.lastRefresh.map { " · 확인 \($0.formatted(date: .omitted, time: .standard))" } ?? ""))
        Text("수집기: " + model.collectorStatusText)
        if model.mode == .collector, let detail = model.localHealth.detail, model.localHealth.needsAttention { Text(detail) }
        if !model.remotes.isEmpty {
            Divider()
            ForEach(model.remotes) { remote in
                Text("\(remote.descriptor.name): \(remote.health.title)" + (remote.observedLocal.map { " · 마지막 관측 \($0.formatted(date: .omitted, time: .standard)) (\(MetricFormat.age($0)))" } ?? ""))
            }
        }
        Divider()
        Text("주의 필요: 서비스 \(model.attention - model.attentionServers)개 · 서버 \(model.attentionServers)대")
        Button("Launch Board 열기") { openWindow(id: "board"); NSApp.activate() }
        // The conversation is a tab of the board's inspector: open the panel on it, and the board window when it was closed.
        Button("Apple Intelligence 대화") { ui.showChat(); openWindow(id: "board"); NSApp.activate() }
        Button("새로고침") { model.refreshAll() }.disabled(model.busy)
        Divider()
        SettingsLink { Text("설정…") }
        Divider()
        Button(model.lifecycle.quitTitle) { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

struct HelpMenuItems: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("키보드 단축키") { openWindow(id: "shortcuts") }
        Button(GlossaryHelpView.windowTitle) { openWindow(id: "glossary") }
    }
}

@MainActor
enum AboutPanel {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0" }
    static func show() {
        let credits = NSAttributedString(string: "이 Mac 제어 · 원격 Mac 읽기 전용 조회. 부하 이력은 백그라운드 수집기가 보관합니다.\n건강 상태 확인, 원격 제어와 관리자 서비스 제어는 후속 버전에서 제공합니다.",
                                         attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "Launch Board", .applicationVersion: version, .credits: credits])
        NSApp.activate()
    }
}

struct ShortcutsHelpView: View {
    /// The same table the menus read (`AppShortcut`): a shortcut listed here is one the menus have.
    static let items: [(String, String)] = AppShortcut.allCases.map { ($0.title, $0.display) }
    static let glossaryHint = "실행 중·미확인·지난 관측 같은 상태·관측 용어의 뜻은 도움말 ▸ ‘상태·관측 용어’ 창에서 볼 수 있습니다."
    static let focusHint = "키보드 이동: Tab·⇧Tab으로 사이드바·검색·표 사이를 오가고, ⌘F는 검색으로, ⌘L은 인스펙터 열고 닫기, ⌃⌘S는 서버 범위 팝오버를 엽니다. 시스템 설정 ▸ 키보드 ▸ ‘키보드 탐색’을 켜면 Tab이 단추와 표 머리글에도 닿습니다."
    var body: some View {
        Form {
            Section("키보드 단축키") {
                ForEach(Self.items, id: \.0) { item in LabeledContent(item.0, value: item.1) }
            }
            Section("모니터링") {
                Text("앱이 실행 중이면 10초마다 서비스 상태와 각 서버 연결을 확인합니다. 창을 닫아도(X, ⌘W) 관측은 계속됩니다. 백그라운드 수집기를 등록하면 앱을 종료해도 수집기가 기록을 계속하고, 수집기가 없으면 앱 종료와 함께 관측도 멈춥니다.")
                    .foregroundStyle(.secondary)
                Text(Self.focusHint).foregroundStyle(.secondary)
                Text(Self.glossaryHint).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
    }
}

#if DEBUG
/// Verification-only launch options, compiled into DEBUG builds and honoured only together with `--demo`.
/// `--ui-test-appearance light|dark`, `--ui-test-width <pt>` and `--ui-test-confirm <action>` affect this process only: nothing is written to
/// UserDefaults, the window frame is not autosaved, and the macOS appearance setting is untouched.
enum UITestOptions {
    /// Honoured with `--demo`, or with `--ui-test-collector-root` (synthetic collector over real IPC).
    static var enabled: Bool { CommandLine.arguments.contains("--demo") || CommandLine.arguments.contains("--ui-test-collector-root") }
    /// `--ui-test-collector-root <dir>`: connect to a synthetic collector started with `launchboard-collector --root <dir> --fixture`.
    /// Uses that root's socket and servers file, skips the login-item lookup, reads no real definition folders and disables control.
    /// Not combinable with `--demo`. Use an isolated bundle identifier so settings stay apart.
    static var collectorRoot: URL? {
        let args = CommandLine.arguments
        guard !args.contains("--demo"), let index = args.firstIndex(of: "--ui-test-collector-root"), args.indices.contains(index + 1),
              args[index + 1].hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: args[index + 1], isDirectory: true)
    }
    static func value(_ flag: String) -> String? {
        let args = CommandLine.arguments
        guard enabled, let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }
    @MainActor static func applyAppearance() {
        switch value("--ui-test-appearance") {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
    }
    /// `--ui-test-confirm start|restart|stop` shows the real confirmation alert for a synthetic demo service.
    /// Confirming still goes through `model.perform`, whose control guard refuses demo data.
    @MainActor static func presentConfirmation(model: BoardModel, ui: BoardUIState) {
        guard let raw = value("--ui-test-confirm"),
              let action = ["start": ServiceAction.start, "restart": .restart, "stop": .stop][raw] else { return }
        DispatchQueue.main.async {
            guard model.demo, let row = model.selectedRow ?? model.localRows.first else { return }
            ui.request(action, row)
        }
    }
    static var width: CGFloat? { value("--ui-test-width").flatMap(Double.init).map { CGFloat($0) } }
    /// Demo-only view state for checks: `--ui-test-scope all|local|<server name prefix>`, `--ui-test-select <label>`,
    /// `--ui-test-filter <sidebar filter title>`, `--ui-test-tab overview|load|logs|history`, `--ui-test-trust` (opens the trust sheet), `--ui-test-settings <panel>`,
    /// `--ui-test-mine none` (the demo's own-services list starts empty), `--ui-test-select-many <label,label,…>`, `--ui-test-pane info|chat`,
    /// `--ui-test-inspector show|hide`, `--ui-test-server-info local|<server name prefix>`, `--ui-test-sidebar hidden`,
    /// `--ui-test-grouping on|off`, `--ui-test-groups dup|same`, `--ui-test-expand all`, `--ui-test-select-parent <title>`, `--ui-test-query <text>`, and the table script of `GroupingQA`.
    /// Sets in-memory state only (the inspector options also use this bundle's own defaults, which a QA bundle keeps apart).
    @MainActor static func applyState(model: BoardModel, ui: BoardUIState) {
        guard enabled, model.demo else { return }
        DispatchQueue.main.async {
            switch value("--ui-test-scope") {
            case "all"?: model.scope = .all
            case "local"?: model.scope = .server(BoardModel.localDescriptorID)
            case let name?: if let remote = model.remotes.first(where: { $0.descriptor.name.hasPrefix(name) }) { model.scope = .server(remote.id) }
            case nil: break
            }
            if value("--ui-test-mine") == "none" { model.demoCollections = ServiceCollections() }
            // Groups that overlap, to see a row in two places and two groups with the same services (`GroupingQA`): `dup` puts atlas in the second
            // group too, `same` makes the second group hold exactly what the first holds (atlas and database).
            if let overlap = value("--ui-test-groups"), model.demoCollections.groups.count > 1,
               let atlas = model.rows.first(where: { $0.service.label == "dev.example.atlas" }), let database = model.rows.first(where: { $0.service.label == "dev.example.database" }) {
                if overlap == "dup" { model.demoCollections.groups[1].members.insert(ServiceCollections.key(atlas)) }
                if overlap == "same" { model.demoCollections.groups[1].members = [ServiceCollections.key(atlas), ServiceCollections.key(database)] }
            }
            switch value("--ui-test-grouping") {
            case "on"?: model.grouping = true
            case "off"?: model.grouping = false
            default: break
            }
            if let filter = value("--ui-test-filter") { model.filter = filter }
            if let query = value("--ui-test-query") { model.query = query }
            if let label = value("--ui-test-select"), let row = model.scopedRows.first(where: { $0.service.label == label }) { model.selection = row.id }
            if let labels = value("--ui-test-select-many") {
                let wanted = Set(labels.split(separator: ",").map(String.init))
                model.selectedIDs = Set(model.scopedRows.filter { wanted.contains($0.service.label) }.map(\.id))
            }
            if value("--ui-test-expand") == "all" { ui.expandedParents = Set(BoardNode.flattened(model.displayedNodes(sortOrder: [])).filter(\.isParent).map(\.id)) }
            if let title = value("--ui-test-select-parent") {
                let nodes = model.displayedNodes(sortOrder: [])
                if let parent = nodes.first(where: { $0.isParent && $0.title == title }) { model.userSelect(nodeIDs: [parent.id], in: nodes) }
            }
            switch value("--ui-test-inspector") {
            case "show"?: ui.inspectorShown = true
            case "hide"?: ui.inspectorShown = false
            default: break
            }
            if value("--ui-test-sidebar") == "hidden" { ui.sidebarVisibility = .detailOnly }
            if let name = value("--ui-test-server-info") {
                let id = name == "local" ? BoardModel.localDescriptorID : model.remotes.first(where: { $0.descriptor.name.hasPrefix(name) })?.id
                if let id { ui.showServerInfo(id, model: model) }
            }
            if let pane = value("--ui-test-pane").flatMap({ raw in InspectorPane.allCases.first { "\($0)" == raw } }) { ui.inspectorPane = pane; ui.inspectorShown = true }
            DispatchQueue.main.async {
                if let tab = value("--ui-test-tab").flatMap({ raw in InspectorTab.allCases.first { "\($0)" == raw } }) { ui.tab = tab }
                if CommandLine.arguments.contains("--ui-test-trust"), let remote = model.remotes.first(where: { if case .needsTrust = $0.health { return true }; return false }) {
                    ui.trustTarget = TrustTarget(id: remote.id)
                }
            }
        }
    }
    static var settingsPanel: String? { value("--ui-test-settings") }
    /// `--demo-set sample|ops`: which invented data set the demo shows (`DemoScenario`). Only with `--demo`; nil (the sample set) otherwise,
    /// and for a missing or unknown value.
    static var demoSet: DemoScenario? { demoSet(in: CommandLine.arguments) }
    static func demoSet(in args: [String]) -> DemoScenario? {
        guard args.contains("--demo"), let index = args.firstIndex(of: "--demo-set"), args.indices.contains(index + 1) else { return nil }
        return DemoScenario(rawValue: args[index + 1])
    }
}

/// Resizes the board window to `--ui-test-width` without saving the frame or restorable state.
private struct UITestWindowHook: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        guard let width = UITestOptions.width else { return view }
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.setFrameAutosaveName("")
            window.isRestorable = false
            var frame = window.frame
            frame.size.width = width
            window.setFrame(frame, display: true)
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
#endif
