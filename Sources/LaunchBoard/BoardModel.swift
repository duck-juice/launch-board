import SwiftUI
import AppKit
import ServiceManagement
import LaunchBoardCore

/// Which server rows a board window shows.
enum ServerScope: Hashable {
    case all
    case server(UUID)
}

/// A server as the board shows it: the local Mac or one configured remote Mac.
struct ServerRef: Hashable {
    /// Descriptor ID for remote servers, `BoardModel.localDescriptorID` for this Mac.
    let descriptorID: UUID
    let name: String
    let isLocal: Bool
    /// Collector-reported identity; nil for the local Mac while no collector has answered yet.
    let serverID: ServerID?
    /// SSH host as configured, shown next to remote names so the target is never ambiguous.
    let host: String?
}

/// One table row: a service on a specific server.
struct BoardRow: Identifiable, Equatable, SortableBoardRow {
    /// `ServiceKey.id`, or "local|domain/label" while the local server ID is unknown.
    let id: String
    let server: ServerRef
    /// Local rows carry definition paths and logs from this Mac's own definition scan; remote rows are rebuilt from the
    /// snapshot and have neither.
    let service: Service
    /// Source shown for this row: the automatic classification, or the person's override marked as manual.
    let provenance: ServiceProvenance
    /// Collector metrics. nil when there is no collector sample for the current process.
    let metrics: ServiceMetrics?
    /// When the state shown in this row was observed, on this Mac's clock.
    let observedAt: Date?
    /// False when the row's feed is stale or disconnected (last observation).
    let current: Bool
    /// `provenance` defaults to the service's automatic classification.
    init(id: String, server: ServerRef, service: Service, provenance: ServiceProvenance? = nil, metrics: ServiceMetrics?, observedAt: Date?, current: Bool) {
        self.id = id; self.server = server; self.service = service; self.provenance = provenance ?? service.provenance
        self.metrics = metrics; self.observedAt = observedAt; self.current = current
    }

    var name: String { service.name }
    var memoryText: String { MetricFormat.memory(bytes: metrics?.rssBytes.map { Double($0) }) }
    var tcpPortsText: String {
        guard service.observed else { return "미확인" }
        guard service.runtime?.pid != nil else { return "—" }
        guard let ports = service.tcpListeners else { return "미확인" }
        return ports.isEmpty ? "관측 없음" : Set(ports.map(\.port)).sorted().map(String.init).joined(separator: ", ")
    }
    var tcpPortsDetail: String {
        guard service.runtime?.pid != nil else { return "실행 PID 없음" }
        guard let ports = service.tcpListeners else { return "조회 실패·권한 제한 또는 수집기 버전 미지원으로 확인할 수 없습니다." }
        return ports.isEmpty ? "현재 권한으로 관측된 TCP 수신 포트 없음" : ports.map(\.display).joined(separator: "\n")
    }
    var sortName: String { service.name }
    var sortServer: String { server.name }
    /// Category order first, then the installing app's name.
    var sortOrigin: String { "\(provenance.kind.rank)|\(provenance.appName ?? "")" }
    var sortDomain: String { service.domain }
    var sortStateRank: Int { service.stateRank }
    var sortPID: Double? { service.runtime?.pid.map { Double($0) } }
    var sortCPUInterval: Double? { metrics?.cpuPercent }
    var sortCPUMean: Double? { metrics?.cpuAverage1m }
    var sortRSS: Double? { metrics?.rssBytes.map { Double($0) } }
}

/// A configured remote server and the last thing its feed reported.
struct RemoteServer: Identifiable, Equatable {
    var descriptor: ServerDescriptor
    /// What the feed itself reported.
    var feedHealth: ServerHealth = .connecting
    var hello: MonitorHello?
    var snapshot: MonitorSnapshot?
    var clock: FeedClock?
    /// Set when this entry's pinned identity is this Mac or is pinned by an earlier entry; such an entry is never polled or shown.
    var conflict: String?
    var id: UUID { descriptor.id }
    var host: String? { if case let .ssh(config) = descriptor.transport { return config.host }; return nil }
    var health: ServerHealth { conflict.map { .configuration($0) } ?? feedHealth }
    /// Last observation on this Mac's clock, derived from the feed clock rather than the server's wall clock.
    var observedLocal: Date? { clock?.observedLocal() }
}
enum RemoteGroupFeed: Equatable {
    case loading, unsupported, loaded(GroupSnapshot), failed(String)
}

/// Selected-service metric history for the inspector chart.
struct HistoryState: Equatable {
    enum Phase: Equatable { case idle, loading, loaded(MetricHistory, clockOffset: TimeInterval), failed(String), unavailable(String) }
    var rowID: String?
    var range: HistoryRange = .hour
    var phase: Phase = .idle
}

enum HistoryRange: String, CaseIterable, Identifiable {
    case quarter = "15분", hour = "1시간", sixHours = "6시간", day = "24시간", week = "7일"
    var id: String { rawValue }
    var seconds: TimeInterval {
        switch self { case .quarter: 900; case .hour: 3600; case .sixHours: 21_600; case .day: 86_400; case .week: 604_800 }
    }
}

@MainActor
final class BoardModel: ObservableObject {
    static let shared = BoardModel()
    /// Fixed descriptor ID for this Mac; remote descriptors use their own UUIDs.
    static let localDescriptorID = UUID(uuidString: "00000000-0000-4000-8000-00000000000A")!
    static let localServerIDKey = "localServerID"
    static let groupingKey = "boardGrouping"

    /// How this Mac is observed. nil until the first collector probe finishes.
    enum Mode: Equatable { case demo, collector, localOnly }

    let preferences: UserDefaults
    /// DEBUG-only synthetic collector root (`--ui-test-collector-root`): no registration lookup, no real definition folders, no control.
    let testCollectorRoot: URL?
    @Published private var storedFavorites: FavoriteStore
    /// Demo favorites are in memory only so demo checks never touch the person's saved favorites.
    @Published private var demoFavorites = FavoriteStore(migratedTo: DemoData.localServerID)
    @Published var demo: Bool
    @Published private(set) var mode: Mode?
    @Published var services: [Service] = [] { didSet { denials = [:] } }
    /// The rows the table highlights. One row is the usual case and what the inspector shows; several are for marking services together.
    @Published var selectedIDs: Set<String> = []
    /// The server shown in the inspector (a server row of the sidebar, ⌘I); nil when the inspector shows a service. Choosing a service
    /// through `userSelect` puts the service back, and so does any change of the server scope.
    @Published var inspectedServer: UUID?
    /// The lines of the grouped table the person last chose, as the table reported them (node IDs). It only steers which line is shown as
    /// selected when several would do (`BoardNodeSelection.highlighted`); the selection itself is `selectedIDs`. Not published.
    var tableSelection: Set<String> = []
    @Published var scope: ServerScope = .all
    @Published var filter = BoardModel.defaultFilter { didSet { if filter != oldValue { scopeReturnNotice = nil } } }
    /// Shown under the title after a scope change had to replace the filter (see `selectServer`); cleared by the next list choice or scope change.
    @Published var scopeReturnNotice: String?
    @Published var storedCollections = ServiceCollections()
    var storedCollectionsRevision: String?
    @Published var demoCollections = ServiceCollections()
    @Published private var storedOverrides: ProvenanceOverrides
    /// Demo overrides are in memory only, like demo favorites.
    @Published private var demoOverrides = ProvenanceOverrides()
    @Published var collectionError: String?
    let collectionStore: ServiceCollectionStore?
    @Published var query = ""
    /// "앱·그룹으로 묶어 보기" (D-0026): the one thing about grouping that is saved. Folding state is not.
    @Published var grouping = true { didSet { if grouping != oldValue { preferences.set(grouping, forKey: Self.groupingKey) } } }
    @Published var busy = false
    /// Local-only mode: the app's own launchctl read failed.
    @Published var error: String?
    @Published var warning: String?
    /// When the local list was last observed, on this Mac's clock.
    @Published var lastRefresh: Date?
    /// Session history for the current data source. Demo and live histories are kept apart and survive switching.
    var events: [BoardEvent] {
        get { history.events(for: source) }
        set { history.replace(newValue, in: source) }
    }
    @Published private(set) var history = SessionHistory()
    /// Definition problems from the last definition scan (kind, path, service ID only) for the warning detail view.
    @Published var issues: [DefinitionIssue] = [] { didSet { denials = [:] } }
    @Published var notice: String?
    @Published var noticeTarget: String?
    @Published var log = "로그 파일을 선택하고 ‘읽기’를 누르세요. 로그는 외부로 전송되지 않습니다."
    @Published var logPath = "" {
        didSet {
            if oldValue != logPath { logRequest = UUID(); logBusy = false; log = "선택한 로그를 읽으려면 ‘읽기’를 누르세요." }
        }
    }
    @Published var logBusy = false

    // Collector and servers.
    @Published private(set) var localHealth: ServerHealth = .connecting
    @Published private(set) var localHello: MonitorHello?
    @Published private(set) var localSnapshot: MonitorSnapshot?
    @Published private(set) var localClock: FeedClock?
    @Published private(set) var localServerID: ServerID?
    @Published private(set) var remotes: [RemoteServer] = []
    @Published var remoteGroupFeeds: [UUID: RemoteGroupFeed] = [:]
    @Published var editingRemoteGroups: Set<UUID> = []
    @Published private(set) var serversError: String?
    @Published var chart = HistoryState()

    private var timer: Timer?
    private var inFlight = false
    private var logRequest = UUID()
    /// Last successful local observation; state changes are diffed against it, never against a list degraded by a failure.
    private var observedServices: [Service]?
    /// Policy results per service ID until the next scan; the policy reads the plist, so avoid repeating it on every render.
    private var denials: [String: ControlDenial?] = [:]
    private var paths: CollectorPaths?
    private var localChannel: ServerChannel?
    private var channels: [UUID: ServerChannel] = [:]
    func channel(for descriptorID: UUID) -> ServerChannel? { channels[descriptorID] }
    func isCurrentChannel(_ channel: ServerChannel, for descriptorID: UUID) -> Bool { channels[descriptorID] === channel }
    /// Servers whose poll is running; a tick never starts a second poll for the same server.
    private var polling: Set<UUID> = []
    private var failures: [UUID: Int] = [:]
    private var nextAttempt: [UUID: Date] = [:]
    /// The servers file as last read or written by this app; saves are compared with it so a CLI edit is never overwritten.
    /// Nil while the file cannot be read, which blocks saving until it is fixed.
    private var serversBaseline: ServerConfigSnapshot?
    /// Logic tests turn this off so editing the list never starts an ssh process.
    var pollsRemotes = true
    /// Saves run on the main actor, so another writer holding the lock fails fast as busy instead of freezing the window.
    private static let serversLockTimeout: TimeInterval = 0.2
    /// Snapshot sequence already turned into the local list, so an unchanged snapshot is not rescanned.
    private var hydratedSequence: (CollectorSessionID, UInt64)?
    /// MCP records already copied into the event history (by record ID, bounded) and the record file version last read successfully.
    private var mcpRecordsSeen: Set<String> = []
    private var mcpRecordsSeenOrder: [String] = []
    private var mcpRecordVersion: MCPAuditLog.Version?
    private var historyRequest = UUID()
    private var historyInFlight = false
    private var historyRange: HistoryRange?

    var source: DataSource { demo ? .demo : .live }
    var favorites: FavoriteStore { demo ? demoFavorites : storedFavorites }

    /// `preferences` and `demo` are injectable so logic tests use their own defaults suite and never the person's settings.
    init(preferences: UserDefaults = .standard, demo: Bool = BoardModel.debugDemoRequested, testCollectorRoot: URL? = BoardModel.debugCollectorRoot,
         collectionStore: ServiceCollectionStore? = nil) {
        self.preferences = preferences
        self.collectionStore = collectionStore ?? (preferences === UserDefaults.standard ? ServiceCollectionStore(url: Self.standardCollectionsURL) : nil)
        preferences.removeObject(forKey: "theme") // Retire the MVP appearance override.
        storedFavorites = FavoriteStore(defaults: preferences)
        storedOverrides = ProvenanceOverrides(defaults: preferences)
        grouping = preferences.object(forKey: Self.groupingKey) as? Bool ?? true
        demoCollections = .demoSeed(for: DemoData.scenario)
        let effectiveDemo = demo && Self.debugDemoAvailable
        self.demo = effectiveDemo
        self.testCollectorRoot = effectiveDemo ? nil : testCollectorRoot
        localServerID = preferences.string(forKey: Self.localServerIDKey).flatMap(ServerID.init)
        configureSource()
        reloadCollections()
    }

    /// The ‘내 서비스’ file of the standard collector root: the same file the installed collector and `launchboard mcp` edit (D-0036).
    /// The tick re-reads it every 10 seconds (`reloadCollections`), so their edits reach an open window without a file watcher.
    static var standardCollectionsURL: URL {
        ServiceCollectionStore.url(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LaunchBoard", isDirectory: true))
    }

    static var debugCollectorRoot: URL? {
        #if DEBUG
        UITestOptions.collectorRoot
        #else
        nil
        #endif
    }
    static var debugDemoAvailable: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
    static var debugDemoRequested: Bool {
        #if DEBUG
        CommandLine.arguments.contains("--demo")
        #else
        false
        #endif
    }

    // MARK: Lifecycle

    /// Starts observation for the app's lifetime. Called once from the app delegate, not from a window.
    func begin() {
        guard timer == nil else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
    }
    func tick() {
        if demo { refreshDemo(); return }
        refreshFreshness()
        pollLocalCollector()
        refresh()
        reloadServersIfChanged()
        reloadCollections()
        pollRemotes()
        importMCPRecords()
    }
    func changeSource() {
        guard Self.debugDemoAvailable else { return }
        guard !busy, !inFlight else { return }
        demo.toggle(); services = []; selection = nil; inspectedServer = nil; issues = []; warning = nil; error = nil; notice = nil; noticeTarget = nil; lastRefresh = nil
        observedServices = nil; hydratedSequence = nil
        chart = HistoryState(range: chart.range); resetLog()
        configureSource()
        tick()
    }
    private func configureSource() {
        for channel in channels.values { channel.invalidate() }
        localChannel?.invalidate(); localChannel = nil
        channels = [:]; polling = []; failures = [:]; nextAttempt = [:]
        remoteGroupFeeds = [:]
        localHello = nil; localSnapshot = nil; localClock = nil; serversError = nil; serversBaseline = nil; hydratedSequence = nil
        if demo {
            mode = .demo
            localHealth = .ok
            remotes = DemoData.descriptors().map(Self.demoRemote)
            if let studio = remotes.first(where: { $0.descriptor.pinnedServerID == DemoData.studioID }) {
                remoteGroupFeeds[studio.id] = .loaded(GroupSnapshot(serverID: DemoData.studioID, collectorSessionID: studio.hello!.collector.sessionID,
                    revision: String(repeating: "a", count: 64), groups: [DemoData.studioGroup]))
            }
            if let mini = remotes.first(where: { $0.descriptor.pinnedServerID == DemoData.miniID }) { remoteGroupFeeds[mini.id] = .failed("서버에 연결할 수 없어 그룹이 최신인지 확인하지 못했습니다.") }
            recomputeConflicts()
            return
        }
        mode = nil
        localHealth = .connecting
        do {
            let paths = try testCollectorRoot.map { CollectorPaths(root: $0) } ?? CollectorPaths.standard()
            self.paths = paths
            localChannel = ServerChannel(descriptor: ServerDescriptor(id: Self.localDescriptorID, name: "이 Mac", transport: .local), paths: paths, requiresPin: false)
            loadServers(paths)
        } catch {
            paths = nil
            mode = .localOnly
            localHealth = .configuration("수집기 경로를 확인하지 못했습니다: \(error.localizedDescription)")
            remotes = []
        }
    }

    // MARK: MCP

    /// Where `launchboard mcp` reads its permissions; nil in demo mode so demo checks never write the person's settings.
    var mcpSettingsStore: MCPSettingsStore? { demo ? nil : paths.map(MCPSettingsStore.init(paths:)) }
    /// Copies new MCP control and log-access records into the live event history, labelled MCP, in file order.
    /// The checkpoint moves only after a successful read, so a failed read is retried on the next tick; records are told apart by ID, not time.
    func importMCPRecords() {
        guard !demo, let paths else { return }
        let log = MCPAuditLog(paths: paths)
        guard let version = log.version(), version != mcpRecordVersion else { return }
        guard let entries = try? log.entries() else { return }
        mcpRecordVersion = version
        let fresh = entries.filter { !mcpRecordsSeen.contains($0.key) }
        for entry in fresh.suffix(SessionHistory.limit) {
            let name = entry.serviceID.map { ServiceKey(serverID: ServerID(UUID()), serviceID: $0)?.label ?? $0 }
            history.record(BoardEvent(text: "MCP · " + (name.map { "\($0): " } ?? "") + entry.text, serviceID: entry.serviceID, outcome: entry.eventOutcome, date: entry.date, serverID: Self.localDescriptorID), in: .live)
        }
        for entry in fresh where mcpRecordsSeen.insert(entry.key).inserted { mcpRecordsSeenOrder.append(entry.key) }
        // The file keeps at most a few thousand records; remember a little more than that.
        let limit = 8_192
        if mcpRecordsSeenOrder.count > limit {
            let dropped = mcpRecordsSeenOrder.prefix(mcpRecordsSeenOrder.count - limit)
            mcpRecordsSeen.subtract(dropped); mcpRecordsSeenOrder.removeFirst(dropped.count)
        }
    }

    // MARK: Demo

    private static func demoRemote(_ descriptor: ServerDescriptor) -> RemoteServer {
        let state = DemoData.remoteState(for: descriptor)
        return RemoteServer(descriptor: descriptor, feedHealth: state.health, hello: state.hello, snapshot: state.snapshot, clock: state.clock)
    }
    /// Demo feeds are regenerated on every tick so connected demo servers stay fresh and the dropped one keeps ageing.
    private func refreshDemo() {
        refresh()
        for index in remotes.indices where remotes[index].descriptor.pinnedServerID != DemoData.miniID {
            let descriptor = remotes[index].descriptor
            let conflict = remotes[index].conflict
            remotes[index] = Self.demoRemote(descriptor)
            remotes[index].conflict = conflict
        }
    }

    // MARK: Servers

    var localRef: ServerRef {
        ServerRef(descriptorID: Self.localDescriptorID, name: demo ? "이 Mac (데모)" : "이 Mac", isLocal: true,
                  serverID: demo ? DemoData.localServerID : (localHello?.server.serverID ?? localServerID), host: nil)
    }
    func ref(_ remote: RemoteServer) -> ServerRef {
        ServerRef(descriptorID: remote.id, name: remote.descriptor.name, isLocal: false, serverID: remote.descriptor.pinnedServerID, host: remote.host)
    }
    var serverRefs: [ServerRef] { [localRef] + remotes.map(ref) }
    func remote(_ id: UUID) -> RemoteServer? { remotes.first { $0.id == id } }
    var currentLocalServerID: ServerID? { demo ? DemoData.localServerID : (localHello?.server.serverID ?? localServerID) }

    private func loadServers(_ paths: CollectorPaths) {
        remotes = []
        adoptServers(Result { try ServerConfigStore(url: paths.serversFile).loadSnapshot() })
    }
    /// Picks up edits made elsewhere (the CLI, another app instance). Called every tick; unchanged bytes cost one small read.
    func reloadServersIfChanged() {
        guard !demo, let paths else { return }
        let result = Result { try ServerConfigStore(url: paths.serversFile).loadSnapshot() }
        switch result {
        case let .success(snapshot) where snapshot == serversBaseline: return
        case .failure where serversBaseline == nil: return   // Still unreadable; already reported.
        default: adoptServers(result)
        }
    }
    /// Makes `result` the save baseline and the remote list. An unreadable file empties the list and blocks saving; it is never overwritten.
    private func adoptServers(_ result: Result<ServerConfigSnapshot, Error>) {
        switch result {
        case let .success(snapshot):
            serversBaseline = snapshot
            serversError = nil
            applyRemotes(snapshot.servers.filter { if case .ssh = $0.transport { return true }; return false })
        case let .failure(error):
            serversBaseline = nil
            serversError = "서버 목록을 읽지 못했습니다: \(error.localizedDescription) 파일을 고치기 전에는 서버 목록을 저장하지 않습니다."
            applyRemotes([])
        }
    }
    /// Replaces the remote list. An unchanged entry keeps its feed; an edited, re-pinned or removed one drops its connection and observation,
    /// so a new host or pin never inherits the old feed.
    private func applyRemotes(_ descriptors: [ServerDescriptor]) {
        let previous = Dictionary(remotes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        remotes = descriptors.map { descriptor in
            if let old = previous[descriptor.id], old.descriptor == descriptor { return old }
            return demo ? Self.demoRemote(descriptor) : RemoteServer(descriptor: descriptor)
        }
        for (id, channel) in channels where previous[id]?.descriptor != remote(id)?.descriptor {
            channel.invalidate(); channels[id] = nil; polling.remove(id); failures[id] = nil; nextAttempt[id] = nil
            remoteGroupFeeds[id] = nil
        }
        recomputeConflicts()
        // The server of the scope is gone: the same rule as choosing ‘전체 서버’ (its server-group filter returns to ‘내 서비스’ with the notice).
        if case let .server(id) = scope, remote(id) == nil { selectServer(.all) }
    }
    /// A pinned identity may appear only once: not this Mac's own ID and not an ID an earlier entry already pinned.
    /// Applies to the saved file as loaded, not only to entries added in this session.
    private func recomputeConflicts() {
        var seen: [ServerID: String] = [:]
        let local = currentLocalServerID
        for index in remotes.indices {
            var conflict: String?
            if let pinned = remotes[index].descriptor.pinnedServerID {
                if pinned == local { conflict = "이 Mac 자신의 서버 ID가 고정되어 있습니다. 같은 Mac을 원격으로 다시 등록한 것으로 보여 표시하지 않습니다. 설정 > 서버에서 항목을 삭제하거나 신원 고정을 해제하세요." }
                else if let first = seen[pinned] { conflict = "‘\(first)’ 항목과 같은 서버 ID가 고정되어 있습니다. 같은 서버가 두 번 표시되지 않도록 이 항목은 연결하지 않습니다." }
                else { seen[pinned] = remotes[index].descriptor.name }
            }
            if conflict != nil, let channel = channels[remotes[index].id] { channel.invalidate(); channels[remotes[index].id] = nil }
            remotes[index].conflict = conflict
        }
    }
    /// Replaces the remote server list. Demo edits stay in memory; live edits are written to the shared servers file only if it still
    /// matches what this app last read. Otherwise nothing is written, the current file is shown instead and `serversError` says so.
    func saveServers(_ descriptors: [ServerDescriptor]) {
        if !demo {
            guard let paths else { serversError = "수집기 경로를 확인하지 못해 저장할 수 없습니다."; return }
            guard let baseline = serversBaseline else {
                serversError = "서버 설정 파일을 읽지 못한 상태라 저장하지 않았습니다. 파일을 확인한 뒤 다시 시도하세요."
                return
            }
            let store = ServerConfigStore(url: paths.serversFile, lockTimeout: Self.serversLockTimeout)
            do {
                // Keep a local entry the CLI may have written; the board only edits SSH entries.
                let locals = baseline.servers.filter { if case .local = $0.transport { return true }; return false }
                serversBaseline = try store.save(locals + descriptors, expected: baseline)
                serversError = nil
            } catch ServerConfigError.conflict {
                adoptServers(Result { try store.loadSnapshot() })
                if serversBaseline != nil {
                    serversError = "다른 곳(launchboard 명령 등)에서 서버 설정이 바뀌어 이 변경은 저장하지 않았습니다. 최신 목록을 불러왔으니 확인한 뒤 다시 적용하세요."
                }
                pollRemotes()
                return
            } catch {
                serversError = "서버 목록을 저장하지 못했습니다: \(error.localizedDescription)"
                return
            }
        }
        applyRemotes(descriptors)
        pollRemotes()
    }
    static let staleServerEditMessage = "이 서버 설정이 다른 곳(launchboard 명령 등)에서 바뀌었거나 삭제되어 저장하지 않았습니다. 현재 설정을 확인한 뒤 다시 적용하세요."
    /// Adds an entry from the settings form to the current list.
    @discardableResult
    func addServer(_ descriptor: ServerDescriptor) -> Bool {
        saveServers(remotes.map(\.descriptor) + [descriptor])
        return remote(descriptor.id)?.descriptor == descriptor
    }
    /// Saves an edit from the settings form. `original` is the entry as the form loaded it; when the list was reloaded meanwhile and that
    /// entry changed or disappeared (re-pinned or removed by the CLI, for example), nothing is saved, so an old form cannot revert it.
    @discardableResult
    func updateServer(_ edited: ServerDescriptor, original: ServerDescriptor) -> Bool {
        guard edited.id == original.id, let index = remotes.firstIndex(where: { $0.id == original.id }), remotes[index].descriptor == original else {
            serversError = Self.staleServerEditMessage
            return false
        }
        var descriptors = remotes.map(\.descriptor)
        descriptors[index] = edited
        saveServers(descriptors)
        return remote(edited.id)?.descriptor == edited
    }
    /// Removes an entry the person confirmed, only if it is still the entry they saw.
    @discardableResult
    func removeServer(_ original: ServerDescriptor) -> Bool {
        guard remote(original.id)?.descriptor == original else { serversError = Self.staleServerEditMessage; return false }
        saveServers(remotes.map(\.descriptor).filter { $0.id != original.id })
        return remote(original.id) == nil
    }
    /// Concerns for a first-contact hello, against the current configuration.
    func trustConcerns(_ descriptorID: UUID, hello: MonitorHello) -> [TrustConcern] {
        guard let remote = remote(descriptorID) else { return [] }
        return TrustCheck.concerns(hello, descriptor: remote.descriptor, localServerID: currentLocalServerID, others: remotes.map(\.descriptor))
    }
    /// Pins the identity the person confirmed. Only called from the trust sheet's confirm button, and refused when the
    /// identity is this Mac or already pinned elsewhere.
    @discardableResult
    func trust(_ descriptorID: UUID, hello: MonitorHello) -> Bool {
        guard let index = remotes.firstIndex(where: { $0.id == descriptorID }) else { return false }
        guard !trustConcerns(descriptorID, hello: hello).contains(where: \.blocksTrust) else { return false }
        // Only the identity this entry is waiting on; a list reloaded meanwhile (for example pinned by the CLI) is not re-pinned from an old sheet.
        guard case let .needsTrust(seen, _) = remotes[index].feedHealth, seen.server.serverID == hello.server.serverID, !remotes[index].descriptor.isPinned else { return false }
        var descriptors = remotes.map(\.descriptor)
        descriptors[index] = descriptors[index].pinned(to: hello)
        let pinned = descriptors[index]
        saveServers(descriptors)
        guard remote(descriptorID)?.descriptor == pinned else { return false }
        addEvent("\(pinned.name): 서버 신원 신뢰 · \(hello.server.serverID.description.prefix(8))…", serverID: descriptorID)
        return true
    }
    /// Clears a pin so the next contact asks again. Explicit action only.
    func forgetPin(_ descriptorID: UUID) {
        var descriptors = remotes.map(\.descriptor)
        guard let index = descriptors.firstIndex(where: { $0.id == descriptorID }) else { return }
        descriptors[index].pinnedServerID = nil; descriptors[index].pinnedUserName = nil; descriptors[index].pinnedUID = nil; descriptors[index].pinnedDomain = nil
        let unpinned = descriptors[index]
        saveServers(descriptors)
        if remote(descriptorID)?.descriptor == unpinned { addEvent("\(unpinned.name): 서버 신원 고정 해제", serverID: descriptorID) }
    }
    /// Retries one server now instead of waiting for its backoff.
    func retry(_ descriptorID: UUID) {
        nextAttempt[descriptorID] = nil
        if descriptorID == Self.localDescriptorID { pollLocalCollector() }
        else {
            // A mismatch or first-contact state waits for the person; an explicit retry starts a fresh contact.
            if let index = remotes.firstIndex(where: { $0.id == descriptorID }), !remotes[index].feedHealth.isFreshnessState { remotes[index].feedHealth = .connecting }
            pollRemotes()
        }
    }

    /// Re-judges every feed's freshness with the time that has passed, even when a poll is still running or hung.
    private func refreshFreshness() {
        if let snapshot = localSnapshot, let hello = localHello, let clock = localClock, localHealth.isFreshnessState {
            localHealth = ServerHealth(snapshot: snapshot, hello: hello, clock: clock)
        }
        for index in remotes.indices {
            let remote = remotes[index]
            guard remote.feedHealth.isFreshnessState, let snapshot = remote.snapshot, let hello = remote.hello, let clock = remote.clock else { continue }
            let health = ServerHealth(snapshot: snapshot, hello: hello, clock: clock)
            if health != remote.feedHealth { remotes[index].feedHealth = health }
        }
    }

    private func pollLocalCollector() {
        guard !demo, let channel = localChannel, !polling.contains(Self.localDescriptorID) else { return }
        if let next = nextAttempt[Self.localDescriptorID], next > Date() { return }
        polling.insert(Self.localDescriptorID)
        let testMode = testCollectorRoot != nil
        Task {
            let outcome: Result<(hello: MonitorHello, snapshot: MonitorSnapshot?), Error>
            do { outcome = .success(try await channel.poll()) } catch { outcome = .failure(error) }
            let received = ContinuousClock.now, receivedAt = Date()
            // Only consult registration when the collector did not answer; the status read is a system call, keep it off the main actor.
            let registration: LoginItemStatus? = (try? outcome.get()) == nil && !testMode
                ? await Task.detached { LoginItemStatus(SMAppService.agent(plistName: CollectorAgent.plistName).status) }.value : nil
            guard localChannel === channel else { polling.remove(Self.localDescriptorID); return }
            switch outcome {
            case let .success(result):
                failures[Self.localDescriptorID] = nil
                if let previous = localHello, previous.collector.sessionID != result.hello.collector.sessionID {
                    addEvent("이 Mac 수집기가 다시 시작됨 · 새 세션 \(result.hello.collector.startedAt.formatted(date: .omitted, time: .standard))", serverID: Self.localDescriptorID)
                }
                localHello = result.hello
                adoptLocalServerID(result.hello.server.serverID)
                if mode != .collector { error = nil; warning = nil }
                mode = .collector
                if let snapshot = result.snapshot {
                    let clock = FeedClock(snapshot: snapshot, received: received, receivedAt: receivedAt)
                    localSnapshot = snapshot; localClock = clock
                    localHealth = ServerHealth(snapshot: snapshot, hello: result.hello, clock: clock)
                    await hydrateLocal(snapshot, clock: clock)
                } else {
                    localHealth = .stale("수집기 스냅샷이 없습니다.")
                }
            case let .failure(error) where (error as? MonitorClientError)?.kind == .sessionChanged:
                // The local collector restarted between hello and snapshot; the next tick reconnects to the new session.
                nextAttempt[Self.localDescriptorID] = nil
            case let .failure(error):
                let count = (failures[Self.localDescriptorID] ?? 0) + 1
                failures[Self.localDescriptorID] = count
                nextAttempt[Self.localDescriptorID] = Date().addingTimeInterval(Backoff.delay(failures: count))
                let configured = testMode || registration == .enabled || registration == .requiresApproval || localHello != nil
                if configured {
                    // A configured collector that stopped answering is shown as such; the app does not quietly take over.
                    if mode != .collector || !localHealth.needsAttention { addEvent("이 Mac 수집기에 연결할 수 없음", outcome: .observationFailed, serverID: Self.localDescriptorID) }
                    mode = .collector
                    localHealth = registration == .requiresApproval
                        ? .unreachable("수집기가 등록됐지만 허용되지 않았습니다. 설정 > 모니터링에서 로그인 항목을 확인하세요.")
                        : .unreachable("수집기에 연결할 수 없습니다. 꺼졌거나 다시 시작하는 중일 수 있습니다. (\(ServerHealth(error: error).detail ?? error.localizedDescription))")
                } else {
                    let wasUnknown = mode == nil
                    mode = .localOnly
                    localHealth = .localOnly
                    localSnapshot = nil; localClock = nil
                    if wasUnknown { polling.remove(Self.localDescriptorID); refresh(); return }
                }
            }
            polling.remove(Self.localDescriptorID)
        }
    }
    /// Turns a collector snapshot into the local list. The collector is the only source of state and metrics in this mode;
    /// definition files are read only to attach paths and logs for this Mac's own controls. No launchctl or ps here.
    private func hydrateLocal(_ snapshot: MonitorSnapshot, clock: FeedClock) async {
        let key = (snapshot.collectorSessionID, snapshot.sequence)
        if let done = hydratedSequence, done == key { lastRefresh = clock.observedLocal(); return }
        let home: URL? = testCollectorRoot == nil ? FileManager.default.homeDirectoryForCurrentUser : nil
        let uid = getuid()
        let hydrated = await Task.detached { Self.hydrate(snapshot, home: home, uid: uid) }.value
        guard localSnapshot?.collectorSessionID == snapshot.collectorSessionID, localSnapshot?.sequence == snapshot.sequence else { return }
        hydratedSequence = key
        applyLocal(services: hydrated.services, issues: hydrated.issues, date: clock.observedLocal() ?? Date())
        ensureSelection()
    }
    /// Collector snapshot → local services. With `home` the user's definition folders are scanned for paths and logs;
    /// without it (synthetic test collector) rows carry no paths and stay uncontrollable.
    nonisolated static func hydrate(_ snapshot: MonitorSnapshot, home: URL?, uid: uid_t) -> (services: [Service], issues: [DefinitionIssue]) {
        let domain = "gui/\(uid)"
        guard let home else { return (snapshot.services.map(Service.init(snapshot:)), []) }
        var runtime: [String: RuntimeEntry] = [:]
        for item in snapshot.services where item.domain == domain && item.observed && item.state != .notLoaded {
            runtime[item.label] = RuntimeEntry(pid: item.pid, exit: item.lastExitStatus ?? 0)
        }
        let scanned = ServiceLoader.scan(runtime: runtime, domain: domain, roots: ServiceLoader.standardRoots(domain: domain, home: home))
        let known = Set(scanned.services.map(\.id))
        let extra = snapshot.services.filter { !known.contains($0.serviceID) }.map(Service.init(snapshot:))
        let ports = Dictionary(snapshot.services.map { ($0.serviceID, $0) }, uniquingKeysWith: { first, _ in first })
        let hydrated = scanned.services.map { service in
            var value = service
            if let item = ports[service.id], item.pid == service.runtime?.pid { value.tcpListeners = item.tcpListeners }
            // No standard definition here: the collector already asked launchd (SMAppService); this app does not run launchctl in collector mode.
            if service.path == nil, let provenance = ports[service.id]?.provenance { value.provenance = provenance.displayable }
            return value
        }
        return (ServiceLoader.uniqueServices(hydrated + extra), scanned.issues)
    }
    private func adoptLocalServerID(_ id: ServerID) {
        if let old = localServerID, old != id {
            // Same Mac and account, new collector identity (reinstalled): carry this Mac's favorites and selection over.
            let moved = storedFavorites.remap(from: old, to: id)
            if moved > 0 { addEvent("이 Mac 서버 ID가 바뀌어 즐겨찾기 \(moved)개를 옮김", serverID: Self.localDescriptorID) }
        }
        if localServerID != id {
            let oldPrefix = localServerID.map { $0.description + "|" } ?? "local|"
            selectedIDs = Set(selectedIDs.map { $0.hasPrefix(oldPrefix) ? id.description + "|" + $0.dropFirst(oldPrefix.count) : $0 })
            localServerID = id
            preferences.set(id.description, forKey: Self.localServerIDKey)
            recomputeConflicts()
        }
        if storedFavorites.migratedTo == nil {
            let added = storedFavorites.migrate(localServerID: id)
            if added > 0 { addEvent("기존 즐겨찾기 \(added)개를 이 Mac 서버 ID로 옮김", serverID: Self.localDescriptorID) }
        }
        storedFavorites.save(to: preferences)
    }

    private func pollRemotes() {
        guard !demo, pollsRemotes, let paths else { return }
        for remote in remotes {
            let id = remote.id
            guard remote.conflict == nil, !polling.contains(id) else { continue }
            if let next = nextAttempt[id], next > Date() { continue }
            // Waiting for the person: do not reconnect to an unconfirmed or mismatched server on every tick.
            switch remote.feedHealth { case .needsTrust, .identityMismatch, .versionMismatch, .configuration: continue; default: break }
            let channel = channels[id] ?? ServerChannel(descriptor: remote.descriptor, paths: paths, requiresPin: true)
            channels[id] = channel
            polling.insert(id)
            Task {
                let outcome: Result<(hello: MonitorHello, snapshot: MonitorSnapshot?), Error>
                do { outcome = .success(try await channel.poll()) } catch { outcome = .failure(error) }
                let received = ContinuousClock.now, receivedAt = Date()
                defer { polling.remove(id) }
                guard channels[id] === channel, let index = remotes.firstIndex(where: { $0.id == id }) else { return }
                var server = remotes[index]
                var groupFeed: RemoteGroupFeed?
                var requiresCurrentChannel = false
                let before = server.feedHealth
                switch outcome {
                case let .success(result):
                    failures[id] = nil
                    if let snapshot = result.snapshot {
                        requiresCurrentChannel = true
                        if let previous = server.hello, previous.collector.sessionID != result.hello.collector.sessionID {
                            addEvent("\(server.descriptor.name): 수집기가 다시 시작됨", serverID: id)
                        }
                        let clock = FeedClock(snapshot: snapshot, received: received, receivedAt: receivedAt)
                        server.hello = result.hello
                        server.snapshot = snapshot
                        server.clock = clock
                        server.feedHealth = ServerHealth(snapshot: snapshot, hello: result.hello, clock: clock)
                        if result.hello.capabilities.contains("groups.read") {
                            do { groupFeed = .loaded(try await channel.groups()) }
                            catch { groupFeed = .failed("서버 그룹을 읽지 못했습니다: \(error.localizedDescription)") }
                        } else { groupFeed = .unsupported }
                    } else {
                        // First contact: show the identity and wait. The connection is closed so nothing more is read until trusted.
                        channel.invalidate(); channels[id] = nil
                        server.hello = result.hello
                        server.feedHealth = .needsTrust(result.hello, TrustCheck.concerns(result.hello, descriptor: server.descriptor, localServerID: currentLocalServerID, others: remotes.map(\.descriptor)))
                        groupFeed = .failed("서버 신원을 먼저 확인하세요.")
                    }
                case let .failure(error):
                    if (error as? MonitorClientError)?.kind == .sessionChanged {
                        // The remote collector restarted: reconnect on the next tick and verify the new session's hello again.
                        addEvent("\(server.descriptor.name): 수집기가 다시 시작되어 다시 연결합니다", serverID: id)
                        nextAttempt[id] = nil
                        groupFeed = .failed("수집기가 다시 시작되어 서버 그룹을 다시 확인합니다.")
                    } else {
                        let count = (failures[id] ?? 0) + 1
                        failures[id] = count
                        nextAttempt[id] = Date().addingTimeInterval(Backoff.delay(failures: count))
                        server.feedHealth = ServerHealth(error: error)
                        groupFeed = .failed("서버에 연결할 수 없어 그룹이 최신인지 확인하지 못했습니다.")
                    }
                }
                if server.feedHealth.title != before.title, server.feedHealth.needsAttention {
                    addEvent("\(server.descriptor.name): \(server.feedHealth.title)", outcome: .observationFailed, serverID: id)
                }
                guard let currentIndex = remotes.firstIndex(where: { $0.id == id }),
                      remotes[currentIndex].descriptor == server.descriptor,
                      (!requiresCurrentChannel || channels[id] === channel) else { return }
                remotes[currentIndex] = server
                if let groupFeed, !editingRemoteGroups.contains(id) { remoteGroupFeeds[id] = groupFeed }
            }
        }
    }

    // MARK: Rows

    /// Whether the local list is current: the collector feed in collector mode, the app's own read in local-only mode.
    var localCurrent: Bool {
        switch mode {
        case .demo: true
        case .collector: localHealth == .ok
        case .localOnly: error == nil
        case nil: false
        }
    }
    /// This app's own read of the local list failed (local-only mode): the rows and `lastRefresh` are a last observation, as the error banner says.
    var localReadFailed: Bool { error != nil }
    /// Local list has not been observed yet; counts would read as a real zero.
    var localLoading: Bool {
        switch mode {
        case nil: true
        case .demo, .localOnly: lastRefresh == nil && error == nil
        case .collector: localSnapshot == nil && localHealth == .connecting
        }
    }
    /// Collector metrics for local rows, only while the local feed is fresh and only for the same PID.
    private var localMetrics: [String: ServiceMetrics] {
        guard mode == .collector || mode == .demo, localHealth == .ok else { return [:] }
        let snapshot = demo ? DemoData.localSnapshot() : localSnapshot
        return Dictionary((snapshot?.services ?? []).compactMap { item in item.metrics.map { (item.serviceID, $0) } }, uniquingKeysWith: { first, _ in first })
    }
    var localRows: [BoardRow] {
        let ref = localRef
        let metrics = localMetrics
        let current = localCurrent
        return services.map { service in
            let sample = metrics[service.id].flatMap { $0.pid == service.runtime?.pid.flatMap { Int32(exactly: $0) } ? $0 : nil }
            return BoardRow(id: rowID(ref.serverID, service.id), server: ref, service: service, provenance: provenance(service, on: ref), metrics: sample, observedAt: lastRefresh, current: current)
        }
    }
    func remoteRows(_ remote: RemoteServer) -> [BoardRow] {
        guard remote.health.showsRows, let snapshot = remote.snapshot, let serverID = remote.descriptor.pinnedServerID, snapshot.serverID == serverID else { return [] }
        let ref = ref(remote)
        let observed = remote.observedLocal
        return snapshot.services.map { item in
            let service = Service(snapshot: item)
            return BoardRow(id: item.key(on: serverID).id, server: ref, service: service, provenance: provenance(service, on: ref), metrics: item.metrics, observedAt: observed, current: remote.health == .ok)
        }
    }
    var rows: [BoardRow] { localRows + remotes.flatMap(remoteRows) }
    var scopedRows: [BoardRow] {
        switch scope {
        case .all: rows
        case let .server(id): id == Self.localDescriptorID ? localRows : remote(id).map(remoteRows) ?? []
        }
    }
    /// Both server entry points (the sidebar's server rows and the toolbar's scope button) change the scope and keep the category and the
    /// search, so the same list can be compared across Macs (persona round 1, item 1; D-0028). The one filter that has no meaning on another
    /// scope — a server group of a different server — goes back to "내 서비스", and `scopeReturnNotice` says so until the person picks a list.
    /// The inspector goes back to showing a service: only the sidebar's server rows and ⌘I put a server there (`inspectServer`).
    func selectServer(_ next: ServerScope) {
        selection = nil
        inspectedServer = nil
        scope = next
        settleFilter(for: next)
    }
    /// After the scope became `next`: a filter that has no meaning there goes back to "내 서비스" with the notice; any other scope change clears
    /// the notice. Shared by `selectServer` and by the scope reset when a remote server leaves the list (`applyRemotes`).
    private func settleFilter(for next: ServerScope) {
        if filter.hasPrefix("server-group:"), !Self.serverGroupFilterApplies(filter, to: next) {
            filter = Self.defaultFilter
            scopeReturnNotice = Self.scopeReturnMessage
        } else {
            scopeReturnNotice = nil
        }
    }
    /// A server-group filter belongs to the scope of its own server only; "전체 서버" has no server-group section. Read from the filter string
    /// (`server-group:<descriptor>:<server ID>:<group>`), not from the group feed, so a feed that is reloading does not drop the filter.
    static func serverGroupFilterApplies(_ filter: String, to scope: ServerScope) -> Bool {
        guard case let .server(id) = scope else { return false }
        let parts = filter.split(separator: ":")
        guard parts.count == 4, parts[0] == "server-group", let descriptorID = UUID(uuidString: String(parts[1])) else { return false }
        return descriptorID == id
    }
    static let scopeReturnMessage = "서버를 바꿔 ‘내 서비스’로 돌아왔습니다. 서버 그룹은 그 서버의 범위에서만 볼 수 있습니다."
    func rowID(_ serverID: ServerID?, _ serviceID: String) -> String {
        guard let serverID else { return "local|" + serviceID }
        return ServiceKey(serverID: serverID, serviceID: serviceID)?.id ?? serverID.description + "|" + serviceID
    }
    /// The one selected row's ID; nil unless exactly one row is selected. Setting it selects that row and nothing else.
    var selection: String? {
        get { selectedIDs.count == 1 ? selectedIDs.first : nil }
        set { selectedIDs = newValue.map { [$0] } ?? [] }
    }
    /// The row the inspector shows: the one selected row.
    var selectedRow: BoardRow? { selection.flatMap { id in rows.first { $0.id == id } } }
    /// Every selected row that is still in the list, in list order.
    var selectedRows: [BoardRow] { rows.filter { selectedIDs.contains($0.id) } }
    /// A selection made by the person (a click in a list): it also takes the inspector off a server it was showing.
    func userSelect(_ ids: Set<String>) {
        selectedIDs = ids
        if !ids.isEmpty { inspectedServer = nil }
    }
    func inspectServer(_ id: UUID?) { inspectedServer = id }
    /// The server the inspector shows, if it is one of the board's servers.
    var inspectedServerRef: ServerRef? { inspectedServer.flatMap { id in serverRefs.first { $0.descriptorID == id } } }
    /// Rows that left the list or the filter drop out of the selection; with nothing left the first visible row is selected, as the
    /// inspector is never empty while the list is not.
    func keepSelection(visible shown: [BoardRow]? = nil) {
        let candidates = shown ?? visible
        let kept = selectedIDs.intersection(candidates.map(\.id))
        if kept.isEmpty { selection = candidates.first?.id } else if kept != selectedIDs { selectedIDs = kept }
    }
    /// The periodic refresh selects a row only when none of the selected ones is in the list any more; it never replaces a selection of several.
    func ensureSelection() {
        if !rows.contains(where: { selectedIDs.contains($0.id) }) { selection = visible.first?.id }
    }
    /// First observation of the local list has not finished; counts would read as a real zero.
    var firstLoad: Bool { localLoading && (scope == .all || scope == .server(Self.localDescriptorID)) }
    /// How many services of the current server scope each source category has: the numbers on the empty "내 서비스" buttons.
    var categoryCounts: [ServiceSourceKind: Int] { Dictionary(grouping: scopedRows, by: { $0.provenance.kind }).mapValues(\.count) }
    func showCategory(_ kind: ServiceSourceKind) { filter = kind.title }
    /// "내 서비스" is empty for this scope: the board shows the empty state, not the other categories' lists and not a search's result.
    var showsMyServicesEmptyState: Bool { filter == "내 서비스" && query.isEmpty && !firstLoad && visible.isEmpty }
    /// Local service behind the selection, for controls, logs and session events. nil for remote rows.
    var selected: Service? { selectedRow.flatMap { $0.server.isLocal ? $0.service : nil } }

    func matches(_ row: BoardRow) -> Bool {
        query.isEmpty || row.name.localizedCaseInsensitiveContains(query) || row.service.label.localizedCaseInsensitiveContains(query)
            || (!row.server.isLocal && row.server.name.localizedCaseInsensitiveContains(query))
            || (row.service.tcpListeners?.contains { $0.display.localizedCaseInsensitiveContains(query) } ?? false)
            || (row.provenance.appName?.localizedCaseInsensitiveContains(query) ?? false)
    }
    func inFilter(_ row: BoardRow, _ filter: String) -> Bool {
        if filter.hasPrefix("server-group:") {
            guard let remoteGroup = remoteGroup(filter) else { return false }
            return row.server.descriptorID == remoteGroup.descriptorID && remoteGroup.group.serviceIDs.contains(row.service.id)
        }
        if filter.hasPrefix("group:") { return collections.groups.first { $0.filter == filter }.map { inGroup(row, $0) } ?? false }
        if let kind = Self.originFilter(filter) { return row.provenance.kind == kind }
        switch filter {
        case "내 서비스": return isMine(row)
        case "즐겨찾기": return isFavorite(row)
        case "주의 필요": return row.needsAttention
        case "예약 작업": return row.service.scheduled
        // Remote snapshots do not carry definition paths, so only local rows can be placed under ~/Library/LaunchAgents.
        case "내 LaunchAgents": return row.server.isLocal && ServiceScope.isUserAgent(row.service, home: FileManager.default.homeDirectoryForCurrentUser, demo: demo)
        case "시스템 도메인", "시스템 정의": return row.service.domain == "system"
        default: return true
        }
    }
    var visible: [BoardRow] { scopedRows.filter { matches($0) && inFilter($0, filter) } }
    /// Services counted under "주의 필요" (the four groups of `AttentionSelector`, on fresh feeds) plus servers that need attention.
    var attention: Int { rows.filter(\.needsAttention).count + attentionServers }
    /// This Mac's definition-file problems when the server scope includes this Mac, as the banner above the list does; nil for a remote server.
    var scopedDefinitionIssues: [DefinitionIssue]? {
        switch scope {
        case .all: issues
        case let .server(id): id == Self.localDescriptorID ? issues : nil
        }
    }
    var scopedDefinitionIssueCounts: DefinitionIssueCounts? { scopedDefinitionIssues.map(DefinitionIssueCounts.init) }
    var attentionServers: Int { remotes.filter { $0.health.needsAttention }.count + (localHealth.needsAttention ? 1 : 0) }

    // MARK: Source

    /// Sidebar filters, one per source category, in sidebar order.
    static let originFilters = ServiceSourceKind.allCases.map(\.title)
    /// Where the board opens: the person's own services, never a remembered filter (D-0024). When that list is empty the board says so
    /// instead of showing the macOS services in its place. A server selection keeps the list that is open (D-0028).
    static let defaultFilter = "내 서비스"
    static func originFilter(_ filter: String) -> ServiceSourceKind? { ServiceSourceKind.allCases.first { $0.title == filter } }
    var overrides: ProvenanceOverrides { demo ? demoOverrides : storedOverrides }
    func provenance(_ service: Service, on server: ServerRef) -> ServiceProvenance {
        overrides.apply(service.provenance, key: ServiceCollections.key(server: server, serviceID: service.id))
    }
    /// A menu item for `kind` was toggled. Checking it pins that category (also when it equals the automatic one).
    /// Unchecking the shown category undoes a manual choice; an automatic category cannot be "unchecked", so that is a no-op.
    func toggleOrigin(_ row: BoardRow, _ kind: ServiceSourceKind, checked: Bool) {
        if checked { if !(row.provenance.manual && row.provenance.kind == kind) { setOrigin(row, kind) } }
        else if row.provenance.manual && row.provenance.kind == kind { setOrigin(row, nil) }
    }
    /// nil returns the row to the automatic classification. Saved per server and service ID on this Mac only.
    func setOrigin(_ row: BoardRow, _ kind: ServiceSourceKind?) {
        let key = ServiceCollections.key(row)
        if demo { demoOverrides.set(kind, for: key); return }
        storedOverrides.set(kind, for: key)
        storedOverrides.save(to: preferences)
    }

    // MARK: Favorites

    func isFavorite(_ row: BoardRow) -> Bool { favorites.contains(serviceID: row.service.id, serverID: row.server.serverID) }
    func toggleFavorite(_ row: BoardRow) { setFavorite([row], !isFavorite(row)) }
    func allFavorite(_ rows: [BoardRow]) -> Bool { !rows.isEmpty && rows.allSatisfy(isFavorite) }
    /// Marks or unmarks every given row (a parent row's command acts on all of its children), saved once.
    func setFavorite(_ rows: [BoardRow], _ favorite: Bool) {
        for row in rows where isFavorite(row) != favorite {
            if demo { demoFavorites.toggle(serviceID: row.service.id, serverID: row.server.serverID) }
            else { storedFavorites.toggle(serviceID: row.service.id, serverID: row.server.serverID) }
        }
        if !demo { storedFavorites.save(to: preferences) }
    }
    /// "즐겨찾기에 추가" or "즐겨찾기에서 제거", removing only when every row is already marked; more than one row says how many.
    func favoriteMenuTitle(for rows: [BoardRow]) -> String {
        let title = allFavorite(rows) ? "즐겨찾기에서 제거" : "즐겨찾기에 추가"
        return rows.count > 1 ? "\(title) (\(rows.count)개)" : title
    }

    // MARK: Local observation

    func resetLog() { logRequest = UUID(); logBusy = false; logPath = ""; log = "로그 파일을 선택하고 ‘읽기’를 누르세요. 로그는 외부로 전송되지 않습니다." }
    /// Reads the local list with this app's own launchctl call. Only in local-only mode (no collector configured) and demo;
    /// in collector mode the collector snapshot is the only periodic source.
    func refresh() {
        guard !inFlight, !busy else { return }
        if demo {
            services = DemoData.localServices; issues = DemoData.localIssues; lastRefresh = Date(); error = nil; warning = DefinitionIssue.summary(issues)
            if !rows.contains(where: { selectedIDs.contains($0.id) }) { selection = rows.first?.id }
            return
        }
        guard mode == .localOnly else { return }
        inFlight = true
        Task {
            do {
                let snapshot = try await Task.detached { try ServiceLoader.load() }.value
                if mode == .localOnly { applyLocal(services: snapshot.services, issues: snapshot.issues, date: snapshot.date) }
                ensureSelection()
            } catch {
                if self.error == nil { addEvent("상태 조회 실패 · \(error.localizedDescription)", outcome: .observationFailed, serverID: Self.localDescriptorID) }
                self.error = error.localizedDescription; services = services.map { var s = $0; s.observed = false; return s }
            }
            inFlight = false
        }
    }
    /// Refreshes everything now: the local feed and every server feed, skipping feeds that are already polling.
    func refreshAll() {
        nextAttempt = [:]
        hydratedSequence = nil
        tick()
    }
    /// Internal (not private) so logic tests can feed an observation; the app calls it from the collector feed and the local-only refresh.
    func applyLocal(services new: [Service], issues: [DefinitionIssue], date: Date, excluding target: String? = nil) {
        if let observedServices {
            for event in ObservationDiff.events(previous: observedServices, current: new, date: date).reversed() where event.serviceID != target {
                history.record(event.tagged(server: Self.localDescriptorID), in: source)
            }
        }
        observedServices = new
        services = new; self.issues = issues; lastRefresh = date; warning = DefinitionIssue.summary(issues); error = nil
    }

    func canControl(_ row: BoardRow) -> Bool { controlBlockReason(row) == nil }
    /// Why `row` cannot be controlled right now, or nil when it can. Remote rows are refused before any local policy or file read.
    func controlBlockReason(_ row: BoardRow) -> String? {
        if !row.server.isLocal { return "원격 Mac(\(row.server.name)) 서비스는 읽기 전용입니다. 원격 제어는 이후 단계에서 제공합니다." }
        if demo { return "데모 데이터에서는 서비스를 제어할 수 없습니다." }
        if testCollectorRoot != nil { return "테스트 수집기 모드에서는 서비스를 제어하지 않습니다." }
        if busy { return "다른 제어 명령을 처리하는 중입니다." }
        if inFlight { return "상태를 확인하는 중입니다. 잠시 후 다시 시도하세요." }
        if error != nil { return "최신 상태를 확인하지 못해 제어를 막았습니다. 새로고침이 성공한 뒤 다시 시도하세요." }
        if !localCurrent { return "이 Mac의 최신 관측이 없어 제어를 막았습니다. 수집기 연결이 회복된 뒤 다시 시도하세요." }
        let item = row.service
        if let cached = denials[item.id] { return cached?.message }
        let denial = ControlPolicy.denial(item, home: FileManager.default.homeDirectoryForCurrentUser, uid: getuid(), issues: issues)
        denials[item.id] = .some(denial)
        return denial?.message
    }
    func perform(_ action: ServiceAction, _ row: BoardRow) {
        guard canControl(row), row.server.isLocal else { return }
        let item = row.service
        busy = true; notice = nil; noticeTarget = row.id
        Task {
            do { try await Task.detached { try ServiceLoader.control(action, service: item) }.value }
            catch {
                notice = error.localizedDescription
                addEvent("\(item.name): \(action.rawValue) 명령 실패 — \(error.localizedDescription)", serviceID: item.id, outcome: .commandFailed, serverID: Self.localDescriptorID)
                busy = false; refreshAll(); return
            }
            addEvent("\(item.name): \(action.rawValue) 명령 전달", serviceID: item.id, outcome: .commandSent, serverID: Self.localDescriptorID)
            do {
                // One explicit check of the command's own target; the periodic list keeps coming from its usual source.
                try await Task.sleep(for: .seconds(ServiceControlFlow.settleDelay))
                let snapshot = try await Task.detached { try ServiceLoader.load() }.value
                if mode == .localOnly { applyLocal(services: snapshot.services, issues: snapshot.issues, date: snapshot.date, excluding: item.id) }
                let current = snapshot.services.first { $0.id == item.id }
                let achieved = ServiceControlFlow.achieved(action, current: current)
                notice = achieved ? "\(action.rawValue) 후 실행 상태를 확인했습니다. 서비스 건강 상태는 별도 확인이 필요합니다." : "명령은 전달됐지만 목표 실행 상태를 확인하지 못했습니다. 현재 상태와 로그를 확인하세요."
                addEvent("\(item.name): \(action.rawValue) 후 \(current?.stateSummary ?? "목록에 없음")", serviceID: item.id, outcome: achieved ? .confirmed : .unconfirmed, serverID: Self.localDescriptorID)
            } catch {
                notice = "명령은 전달됐지만 이후 상태를 조회하지 못했습니다. \(error.localizedDescription)"
                addEvent("\(item.name): \(action.rawValue) 후 상태 조회 실패", serviceID: item.id, outcome: .unconfirmed, serverID: Self.localDescriptorID)
            }
            busy = false; refreshAll()
        }
    }
    func readLog() {
        guard !logPath.isEmpty, !logBusy, selectedRow?.server.isLocal == true else { return }
        let path = logPath; let request = UUID(); logRequest = request; logBusy = true
        Task {
            do { let text = try await Task.detached { try ServiceLoader.logTail(path) }.value; if logRequest == request && logPath == path { log = text.isEmpty ? "로그가 비어 있습니다." : text } }
            catch { if logRequest == request && logPath == path { log = error.localizedDescription } }
            if logRequest == request { logBusy = false }
        }
    }
    /// `serverID`: the board's server the event is about (descriptor ID), nil for a board-wide line. Session memory only (persona round 1, item 5).
    func addEvent(_ text: String, serviceID: String? = nil, outcome: EventOutcome = .observed, serverID: UUID? = nil) {
        history.record(BoardEvent(text: text, serviceID: serviceID, outcome: outcome, serverID: serverID), in: source)
    }
    /// The recent events of the current scope: all of them for ‘전체 서버’; for one server, that server's and the board-wide ones.
    var scopedEvents: [BoardEvent] {
        switch scope {
        case .all: return events
        case let .server(id): return events.filter { $0.serverID == nil || $0.serverID == id }
        }
    }
    /// The event's line: in ‘전체 서버’ the server's name comes first ("이 Mac · …", "Studio · …"), inside one server's scope the text alone.
    func eventText(_ event: BoardEvent) -> String {
        guard scope == .all, let id = event.serverID, let server = serverRefs.first(where: { $0.descriptorID == id }) else { return event.text }
        return "\(server.name) · \(event.text)"
    }
    /// Session events for a local service ID (domain/label); remote rows have none.
    func events(for row: BoardRow) -> [BoardEvent] { row.server.isLocal ? history.events(for: source, serviceID: row.service.id) : [] }
    /// Definition issues attributed to this local service, for warning details next to the item.
    func issues(for row: BoardRow) -> [DefinitionIssue] { row.server.isLocal ? issues.filter { $0.serviceID == row.service.id } : [] }

    // MARK: Metric history

    /// Loads the selected row's history from that row's own server, with the window in that server's clock.
    /// A newer request replaces an older one; requests never overlap on a connection.
    func loadHistory(force: Bool = false) {
        guard let row = selectedRow else { chart = HistoryState(range: chart.range); return }
        if !force, chart.rowID == row.id, case .loaded = chart.phase { return }
        // One request per selected row at a time; periodic refreshes skip while the previous one is still running.
        if historyInFlight && chart.rowID == row.id && chart.range == historyRange { return }
        let range = chart.range
        if chart.rowID != row.id { chart.phase = .idle }
        chart.rowID = row.id
        if demo {
            guard let serverID = row.server.serverID else { return }
            let until = Date()
            chart.phase = .loaded(DemoData.history(serverID: serverID, domain: row.service.domain, label: row.service.label, since: until.addingTimeInterval(-range.seconds), until: until), clockOffset: 0)
            return
        }
        let channel: ServerChannel?
        let clock: FeedClock?
        if row.server.isLocal {
            guard mode == .collector else { chart.phase = .unavailable("수집기를 사용하지 않아 부하 이력이 없습니다. 설정 > 모니터링에서 백그라운드 수집기를 등록하면 기록합니다."); return }
            channel = localChannel; clock = localClock
        } else {
            guard let remote = remote(row.server.descriptorID), remote.health.isFreshnessState else {
                chart.phase = .unavailable("\(row.server.name)에 연결되어 있지 않아 이력을 불러올 수 없습니다."); return
            }
            channel = channels[row.server.descriptorID]; clock = remote.clock
        }
        guard let channel, let clock else { chart.phase = .unavailable("이 서버의 수집기 응답이 아직 없습니다."); return }
        let until = clock.serverNow()
        let query = HistoryQuery(domain: row.service.domain, label: row.service.label, since: until.addingTimeInterval(-range.seconds), until: until)
        let offset = clock.clockOffset
        let request = UUID(); historyRequest = request; historyInFlight = true; historyRange = range
        if case .loaded = chart.phase {} else { chart.phase = .loading }
        Task {
            let result: HistoryState.Phase
            do { result = .loaded(try await channel.history(query), clockOffset: offset) }
            catch { result = .failed(ServerHealth(error: error).detail ?? error.localizedDescription) }
            guard historyRequest == request else { return }
            historyInFlight = false
            if chart.rowID == row.id && chart.range == range { chart.phase = result }
        }
    }

    /// The collector's sample interval for the row's server; 10 s when no hello has been seen.
    func sampleInterval(for row: BoardRow) -> TimeInterval {
        if demo { return DemoData.sampleInterval }
        let hello = row.server.isLocal ? localHello : remote(row.server.descriptorID)?.hello
        return hello?.collector.sampleIntervalSeconds ?? 10
    }

    // MARK: Status text

    var lifecycle: LifecycleText { LifecycleText(mode: mode) }
    /// One line for the local collector, used by the menu and settings. Ages come from the feed clock.
    var collectorStatusText: String {
        switch mode {
        case nil: return "수집기 확인 중…"
        case .demo: return "합성 데모 · 실제 수집기 연결 없음"
        case .localOnly: return "수집기 사용 안 함 · 이 앱이 실행 중일 때만 관측"
        case .collector:
            var parts = [localHealth.title]
            if let observed = localClock?.observedLocal() { parts.append("마지막 수집 \(observed.formatted(date: .omitted, time: .standard)) (\(MetricFormat.age(observed)))") }
            if let hello = localHello { parts.append("세션 시작 \(hello.collector.startedAt.formatted(date: .abbreviated, time: .shortened))") }
            if testCollectorRoot != nil { parts.append("테스트 수집기") }
            return parts.joined(separator: " · ")
        }
    }
}

/// Wording that depends on how this Mac is observed, so Quit and the menu never promise more than is true.
struct LifecycleText {
    let mode: BoardModel.Mode?
    var collector: Bool { mode == .collector }
    var modeTitle: String {
        switch mode {
        case nil: "확인 중…"
        case .demo: "합성 데모"
        case .collector: "백그라운드 수집기"
        case .localOnly: "로컬 단독 (수집기 없음)"
        }
    }
    var quitTitle: String { collector ? "Launch Board 종료 (수집기는 계속 실행)" : "Launch Board 종료 (관측도 중지)" }
    var quitExplanation: String {
        collector
            ? "⌘Q는 보드 창과 메뉴 막대 아이콘만 종료합니다. 백그라운드 수집기는 계속 이 Mac을 기록하고 원격 조회에 응답합니다. 수집을 멈추려면 설정 > 모니터링에서 수집기 등록을 해제하세요."
            : "수집기를 사용하지 않는 동안에는 ⌘Q로 앱을 종료하면 관측도 멈춥니다. 관리 대상 서비스는 그대로 유지됩니다."
    }
    var modeExplanation: String {
        switch mode {
        case .collector: "이 Mac의 상태와 부하 이력은 백그라운드 수집기가 기록합니다. 창을 다시 열면 같은 수집 세션에 연결합니다."
        case .localOnly: "수집기가 등록되지 않아 이 앱이 직접 관측합니다. 창을 닫아도 앱이 실행 중이면 계속 관측하지만, 종료하면 멈추고 부하 이력은 남지 않습니다. CPU는 ps 감쇠 평균이라 구간 CPU로 표시하지 않습니다."
        case .demo: "합성 데모 데이터입니다. 실제 수집기·원격 연결·서비스 제어를 사용하지 않습니다."
        case nil: "수집기 연결을 확인하는 중입니다."
        }
    }
    var menuBarFooter: String {
        collector
            ? "메뉴 막대 아이콘을 가려도 수집기는 계속 실행되며 Dock 아이콘으로 창을 다시 열 수 있습니다. 수집 상태는 설정 > 모니터링에서도 확인할 수 있습니다."
            : "메뉴 막대 아이콘을 가려도 창을 닫은 뒤 관측은 계속되며 Dock 아이콘으로 창을 다시 열 수 있습니다. 앱을 종료하면 관측을 멈추며 관리 대상 서비스는 그대로 유지됩니다."
    }
}
