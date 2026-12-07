import XCTest
import Darwin
@testable import LaunchBoardCore

/// Collector stand-in: fixed hello/snapshot and per-service histories. Never opens a socket or SSH.
final class FakeMonitorClient: MonitorClient, @unchecked Sendable {
    let helloValue: MonitorHello
    let snapshotValue: MonitorSnapshot
    var histories: [String: [MetricPoint]] = [:]
    private(set) var historyQueries: [HistoryQuery] = []
    /// A hung collector: snapshot waits until the connection is closed.
    var hangSnapshot = false
    var historyDelay: TimeInterval = 0
    private let closed = DispatchSemaphore(value: 0)
    private(set) var closeCount = 0
    init(hello: MonitorHello, snapshot: MonitorSnapshot) { helloValue = hello; snapshotValue = snapshot }
    func hello() throws -> MonitorHello { helloValue }
    func snapshot() throws -> MonitorSnapshot {
        if hangSnapshot { _ = closed.wait(timeout: .now() + 20); throw MonitorClientError.transport("수집기 연결이 끊어졌습니다.") }
        return snapshotValue
    }
    func history(_ query: HistoryQuery) throws -> MetricHistory {
        if historyDelay > 0 { Thread.sleep(forTimeInterval: historyDelay) }
        historyQueries.append(query)
        return MetricHistory(serverID: helloValue.server.serverID, domain: query.domain, label: query.label, resolution: .raw, since: query.since, until: query.until ?? snapshotValue.generatedAt,
                             points: histories[query.domain + "/" + query.label] ?? [], truncated: false, rawRetentionSeconds: 86_400, aggregateRetentionSeconds: 604_800)
    }
    func close() { closeCount += 1; closed.signal() }
}

/// This Mac stand-in: a private temporary home with real plist files (the control policy reads them), fake launchctl and logs.
final class FakeLocalHost: MCPLocalHost, @unchecked Sendable {
    let home: URL
    let uid: UInt32 = getuid()
    var services: [Service] = []
    var logs: [String: String] = [:]
    var controls: [(ServiceAction, String)] = []
    var failFollowUp = false
    var loads = 0
    init(home: URL) { self.home = home }
    var agents: URL { home.appendingPathComponent("Library/LaunchAgents") }
    var domain: String { "gui/\(uid)" }
    /// Writes a definition into the fake home and returns its path.
    @discardableResult
    func addAgent(_ label: String, plist extra: [String: Any] = [:], pid: Int? = nil) throws -> String {
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let url = agents.appendingPathComponent(label + ".plist")
        var plist: [String: Any] = ["Label": label, "ProgramArguments": ["/usr/bin/true", "--flag"]]
        plist.merge(extra) { $1 }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
        services.append(Service(label: label, domain: domain, path: url.path, runtime: pid.map { RuntimeEntry(pid: $0, exit: 0) }))
        return url.path
    }
    func definition(domain: String, label: String) -> LocalDefinitionLookup {
        LocalDefinitions.find(domain: domain, label: label, roots: [DefinitionRoot(url: agents, domain: self.domain, observed: true)])
    }
    func load() throws -> Snapshot {
        loads += 1
        if failFollowUp && loads > 1 { throw BoardError.message("조회 실패(테스트)") }
        return Snapshot(services: services, date: Date(), warning: nil)
    }
    func control(_ action: ServiceAction, _ service: Service) throws {
        controls.append((action, service.id))
        guard let index = services.firstIndex(where: { $0.id == service.id }) else { return }
        services[index].runtime = action == .stop ? nil : RuntimeEntry(pid: 4_242, exit: 0)
    }
    func logTail(_ path: String, maxBytes: Int) throws -> String {
        guard let text = logs[path] else { throw BoardError.message("로그를 열 수 없습니다.") }
        return String(decoding: Data(text.utf8).suffix(maxBytes), as: UTF8.self)
    }
    func signature(_ path: String) -> CodeSignature { path == "/usr/bin/true" ? .team("TEAM123456") : .unsigned }
    func pause(_ seconds: TimeInterval) {}
}

final class MCPToolsTests: XCTestCase {
    var root: URL!
    var local: FakeLocalHost!
    var settings = MCPSettings.off
    var records: [MCPAuditEntry] = []
    var connected: [String] = []
    var timeouts: [TimeInterval] = []
    /// Records fail once this many have been written (nil: never).
    var recordsBeforeFailure: Int?
    /// Connection creation blocks this long (a collector that hangs while connecting).
    var connectDelay: TimeInterval = 0
    var remotes: [ServerDescriptor] = []
    var clients: [String: FakeMonitorClient] = [:]
    /// The ‘내 서비스’ file of this test's private root (D-0036).
    var collections: ServiceCollectionStore!
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = try makePrivateRoot()
        local = FakeLocalHost(home: root.appendingPathComponent("home"))
        settings = .off; records = []; connected = []; remotes = []; clients = [:]; timeouts = []; recordsBeforeFailure = nil
        collections = ServiceCollectionStore(url: ServiceCollectionStore.url(root: root.appendingPathComponent("data")))
    }
    override func tearDown() { cleanup(root) }

    func client(serverID: ServerID = ServerID(UUID()), services: [ServiceSnapshot], collection: CollectionState = .ok, observedAge: TimeInterval = 5) -> FakeMonitorClient {
        let identity = ServerIdentity(serverID: serverID, hostName: "fixture-host", userName: "fixture", uid: 501, domain: "gui/501", launchdSession: "Aqua", osVersion: "test")
        let hello = MonitorHello(server: identity, collector: CollectorSessionInfo(sessionID: CollectorSessionID(), startedAt: now, version: "0.4.0", pid: 1, sampleIntervalSeconds: 10))
        let snapshot = MonitorSnapshot(serverID: serverID, collectorSessionID: hello.collector.sessionID, sequence: 1, observedAt: now.addingTimeInterval(-observedAge), generatedAt: now,
                                       collection: CollectionStatus(state: collection, lastAttemptAt: now, lastSuccessAt: now, consecutiveFailures: collection == .ok ? 0 : 3, lastError: collection == .ok ? nil : "launchctl 실패"),
                                       store: StoreStatus(available: true, lastError: nil, lastWriteAt: now, rawRetentionSeconds: 86_400, aggregateRetentionSeconds: 604_800, maxRawRows: 1, maxAggregateRows: 1),
                                       services: services, definitionWarnings: 0, emptyDefinitions: 0)
        return FakeMonitorClient(hello: hello, snapshot: snapshot)
    }
    func tools(localHost: Bool = true) -> LaunchBoardTools {
        let environment = MCPEnvironment(
            remoteServers: { [unowned self] in remotes },
            connect: { [unowned self] descriptor, timeout in
                connected.append(descriptor.name); timeouts.append(timeout)
                if connectDelay > 0 { Thread.sleep(forTimeInterval: connectDelay) }
                guard let client = clients[descriptor.name] else { throw MonitorClientError.collectorUnavailable("수집기에 연결할 수 없습니다.") }
                return try MonitorConnection(descriptor: descriptor, client: client)
            },
            local: localHost ? local : nil,
            settings: { [unowned self] in (settings, nil) },
            record: { [unowned self] entry in
                if let limit = recordsBeforeFailure, records.count >= limit { throw MonitorClientError.configuration("기록 디스크 가득 참(테스트)") }
                records.append(entry)
            },
            records: { [unowned self] in records },
            collections: collections)
        return LaunchBoardTools(environment: environment)
    }
    func row(_ label: String, domain: String = "gui/501", state: MonitorRunState = .running, pid: Int? = 100, exit: Int? = 0, kind: ServiceSourceKind = .launched,
             evidence: String = "근거", app: String? = nil, cpu: Double? = 1.5, ports: [TCPListener]? = [], start: Int64? = nil) -> ServiceSnapshot {
        let metrics = pid.map { ServiceMetrics(pid: Int32($0), processStart: start.map { ProcessStartID(seconds: $0, microseconds: 0) }, sampledAt: now, cpuPercent: cpu, cpuQuality: cpu == nil ? .first : .valid,
                                               intervalSeconds: cpu == nil ? nil : 10, rssBytes: 32 << 20, cpuAverage1m: cpu, cpuMax1m: cpu, cpuCoverage1mSeconds: 60) }
        return ServiceSnapshot(domain: domain, label: label, state: state, observed: true, pid: pid, lastExitStatus: exit, scheduled: false, hasDefinition: true, metrics: metrics,
                               tcpListeners: pid == nil ? nil : ports, origin: .added, provenance: ServiceProvenance(kind: kind, evidence: evidence, appName: app))
    }
    func call(_ tools: LaunchBoardTools, _ name: String, _ arguments: [String: JSONValue] = [:]) throws -> MCPToolResult { try XCTUnwrap(tools.call(name, arguments: arguments)) }

    func testDefinitionsDescribeScopeAndAreValidSchemas() {
        let names = LaunchBoardTools.toolDefinitions.map(\.name)
        XCTAssertEqual(names, ["list_servers", "list_services", "get_service", "summarize", "read_log", "start_service", "restart_service", "stop_service",
                               "list_my_services", "add_my_service", "remove_my_service"])
        for definition in LaunchBoardTools.toolDefinitions {
            XCTAssertEqual(definition.inputSchema["type"], "object", definition.name)
            XCTAssertEqual(definition.inputSchema["additionalProperties"], false, definition.name)
        }
        for name in ["start_service", "restart_service", "stop_service"] {
            let definition = LaunchBoardTools.toolDefinitions.first { $0.name == name }!
            XCTAssertFalse(definition.readOnly)
            XCTAssertTrue(definition.description.contains("remote Macs"))
            XCTAssertTrue(definition.description.contains("Allow MCP control"))
        }
        XCTAssertTrue(LaunchBoardTools.toolDefinitions.first { $0.name == "list_services" }!.description.contains("does not judge service health"))
        XCTAssertNil(tools().call("nope", arguments: [:]))
    }

    func testListServersReportsLocalRemoteAndUnpinned() throws {
        clients["이 Mac"] = client(services: [row("a")])
        let pinnedID = ServerID(UUID())
        remotes = [ServerDescriptor(name: "mini", transport: .ssh(SSHTransportConfig(host: "mini", user: nil, port: nil, remoteCommand: CollectorPaths.defaultRemoteCommand))),
                   ServerDescriptor(name: "studio", transport: .ssh(SSHTransportConfig(host: "studio", user: nil, port: nil, remoteCommand: CollectorPaths.defaultRemoteCommand)), pinnedServerID: pinnedID)]
        let result = try call(tools(), "list_servers")
        XCTAssertFalse(result.isError)
        let servers = try XCTUnwrap(result.data["servers"]?.array)
        XCTAssertEqual(servers.map { $0["server"] }, ["local", "mini", "studio"])
        XCTAssertEqual(servers[0]["connection"], "ok")
        XCTAssertEqual(servers[0]["collectorVersion"], "0.4.0")
        XCTAssertEqual(servers[0]["stale"], false)
        XCTAssertEqual(servers[1]["connection"], "notPinned")
        XCTAssertEqual(servers[2]["connection"], "failed")
        XCTAssertEqual(servers[2]["controllable"], false)
        XCTAssertFalse(connected.contains("mini"), "an unpinned SSH server is never contacted")
        XCTAssertTrue(result.summary.contains("신원 미고정"))
    }

    func testListServicesFiltersAndPages() throws {
        clients["이 Mac"] = client(services: [row("com.example.a", kind: .launched), row("com.example.b", state: .failed, pid: nil, exit: 78, kind: .appInstalled, app: "Example"),
                                            row("org.other.c", kind: .macOS), row("com.example.d", kind: .launched, ports: [TCPListener(address: "127.0.0.1", port: 8080)])])
        let tools = tools()
        var result = try call(tools, "list_services", ["origin": "launched"])
        XCTAssertEqual(result.data["services"]?.array?.map { $0["label"] }, ["com.example.a", "com.example.d"])
        XCTAssertEqual(result.data["services"]?.array?[1]["tcpListenPorts"], [8080])
        XCTAssertEqual(result.data["services"]?.array?[0]["health"], "unknown")
        result = try call(tools, "list_services", ["state": "failed"])
        let failed = try XCTUnwrap(result.data["services"]?.array?.first)
        XCTAssertEqual(failed["termination"], "종료 코드 78")
        XCTAssertEqual(failed["tcpListenPorts"], .null, "unknown ports stay null")
        XCTAssertEqual(failed["cpuPercent"], .null)
        XCTAssertEqual(try call(tools, "list_services", ["query": "EXAMPLE"]).data["total"], 3, "matches label or app name, case-insensitive")

        let first = try call(tools, "list_services", ["limit": 3])
        XCTAssertEqual(first.data["services"]?.array?.count, 3)
        let cursor = try XCTUnwrap(first.data["nextCursor"]?.string)
        let second = try call(tools, "list_services", ["limit": 3, "cursor": .string(cursor)])
        XCTAssertEqual(second.data["services"]?.array?.map { $0["label"] }, ["org.other.c"])
        XCTAssertEqual(second.data["nextCursor"], .null)
        XCTAssertTrue(try call(tools, "list_services", ["cursor": .string(cursor), "origin": "macOS"]).isError, "cursor tied to its filters")

        for bad: [String: JSONValue] in [["limit": 0], ["limit": 501], ["limit": "10"], ["origin": "other"], ["state": "up"], ["server": "missing"], ["unknown": 1], ["cursor": "!!"],
                                         ["query": .string(String(repeating: "q", count: 201))], ["query": "a\u{0}b"]] {
            let result = try call(tools, "list_services", bad)
            XCTAssertTrue(result.isError, "\(bad)")
            XCTAssertEqual(result.data["error"]?["code"], "invalid_argument", "\(bad)")
        }
    }

    func testListServicesFlagsStaleAndKeepsOtherServers() throws {
        clients["이 Mac"] = client(services: [row("a")], collection: .failed)
        remotes = [ServerDescriptor(name: "studio", transport: .ssh(SSHTransportConfig(host: "studio", user: nil, port: nil, remoteCommand: CollectorPaths.defaultRemoteCommand)), pinnedServerID: ServerID(UUID()))]
        let all = try call(tools(), "list_services")
        XCTAssertFalse(all.isError, "one unreachable server does not fail a multi-server listing")
        XCTAssertEqual(all.data["services"]?.array?.first?["observationStale"], true)
        XCTAssertEqual(all.data["servers"]?.array?.map { $0["connection"] }, ["ok", "failed"])
        XCTAssertTrue(all.summary.contains("최신 관측 아님"))
        XCTAssertTrue(try call(tools(), "list_services", ["server": "studio"]).isError)
    }

    func testGetServiceLocalDefinitionWithoutSecretsOrHome() throws {
        let label = "dev.example.agent"
        try local.addAgent(label, plist: ["RunAtLoad": true, "KeepAlive": ["SuccessfulExit": false], "StartInterval": 300, "StandardErrorPath": local.home.path + "/Library/Logs/agent.err",
                                          "EnvironmentVariables": ["API_TOKEN": "secret-value-123"], "WatchPaths": ["/tmp/x"]], pid: 100)
        let mock = client(services: [row(label, domain: local.domain, evidence: "실행 파일이 서드파티 개발자 서명(팀 ID TEAM123456)입니다.", start: 1_799_999_000)])
        mock.histories[local.domain + "/" + label] = [
            MetricPoint(start: now.addingTimeInterval(-7_200), end: now.addingTimeInterval(-7_140), cpuPercent: 2, cpuMaxPercent: 4, rssBytes: 10 << 20, rssMaxBytes: 12 << 20, samples: 6, validCPUSamples: 6, pid: 90, quality: nil),
            MetricPoint(start: now.addingTimeInterval(-1_200), end: now.addingTimeInterval(-1_140), cpuPercent: 6, cpuMaxPercent: 9, rssBytes: 20 << 20, rssMaxBytes: 24 << 20, samples: 6, validCPUSamples: 6, pid: 100, quality: nil),
        ]
        clients["이 Mac"] = mock
        records = [MCPAuditEntry(date: now, tool: "restart_service", serviceID: local.domain + "/" + label, outcome: .confirmed, text: "재시작 후 실행 중")]
        let result = try call(tools(), "get_service", ["service_id": .string(local.domain + "/" + label)])
        XCTAssertFalse(result.isError, result.summary)
        let definition = try XCTUnwrap(result.data["definition"])
        XCTAssertEqual(definition["path"], .string("~/Library/LaunchAgents/\(label).plist"))
        XCTAssertEqual(definition["executable"], "/usr/bin/true")
        XCTAssertEqual(definition["argumentCount"], 2)
        XCTAssertEqual(definition["runAtLoad"], true)
        XCTAssertEqual(definition["keepAlive"], "conditional")
        XCTAssertEqual(definition["startInterval"], 300)
        XCTAssertEqual(definition["stderrLogConfigured"], true)
        XCTAssertEqual(definition["stdoutLogConfigured"], false)
        XCTAssertEqual(definition["otherTriggers"], ["WatchPaths"])
        XCTAssertEqual(definition["executableSignature"], ["kind": "team", "teamID": "TEAM123456"])
        XCTAssertEqual(result.data["controlPolicy"]?["allowed"], true)
        XCTAssertEqual(result.data["history"]?["processChangeCount"], 1)
        XCTAssertEqual(result.data["history"]?["window1h"]?["cpuMax"], .double(9))
        XCTAssertEqual(result.data["history"]?["window24h"]?["rssMaxMB"], .double(24))
        XCTAssertEqual(result.data["recentMCPEvents"]?.array?.count, 1)
        XCTAssertEqual(result.data["origin"]?["evidence"], "실행 파일이 서드파티 개발자 서명(팀 ID TEAM123456)입니다.")
        let everything = result.summary + result.data.prettyText()
        XCTAssertFalse(everything.contains("secret-value-123"), "environment values are never exported")
        XCTAssertFalse(everything.contains("API_TOKEN"))
        XCTAssertFalse(everything.contains(local.home.path), "the home folder is shown as ~")
        XCTAssertEqual(mock.historyQueries.first?.until, now, "history window anchored on the server clock")
    }

    func testGetServiceRemoteIsReadOnlyAndValidatesID() throws {
        let id = ServerID(UUID())
        remotes = [ServerDescriptor(name: "studio", transport: .ssh(SSHTransportConfig(host: "studio", user: nil, port: nil, remoteCommand: CollectorPaths.defaultRemoteCommand)), pinnedServerID: id)]
        clients["studio"] = client(serverID: id, services: [row("dev.remote.job")])
        let tools = tools()
        let result = try call(tools, "get_service", ["server": "studio", "service_id": "gui/501/dev.remote.job"])
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.data["controlPolicy"]?["allowed"], false)
        XCTAssertEqual(result.data["definition"]?["available"], false)
        XCTAssertEqual(try call(tools, "get_service", ["server": "studio", "service_id": "gui/501/dev.none"]).data["error"]?["code"], "not_found")
        for bad: JSONValue in ["nolabel", "gui/501/", "bogus/501/x", "gui//x", 5, .string("gui/501/" + String(repeating: "x", count: 1_100))] {
            XCTAssertEqual(try call(tools, "get_service", ["service_id": bad]).data["error"]?["code"], "invalid_argument", "\(bad)")
        }
        XCTAssertEqual(try call(tools, "get_service", [:]).data["error"]?["code"], "invalid_argument")
    }

    func testSummarizeGroupsAttention() throws {
        let start = Int64(now.timeIntervalSince1970) - 120
        let mock = client(services: [row("ok.job"), row("crash.job", state: .failed, pid: nil, exit: -9), row("loop.job", start: start), row("new.job", start: start + 60),
                                     row("odd.job", kind: .unclassified, evidence: "실행 파일 서명이 유효하지 않아 판단하지 않았습니다."),
                                     ServiceSnapshot(domain: "gui/501", label: "ghost.job", state: .unknown, observed: false, pid: nil, lastExitStatus: nil, scheduled: false, hasDefinition: true, metrics: nil)])
        mock.histories["gui/501/loop.job"] = [10, 11, 12].enumerated().map { index, pid in
            MetricPoint(start: now.addingTimeInterval(TimeInterval(-600 + index * 100)), end: now.addingTimeInterval(TimeInterval(-590 + index * 100)), cpuPercent: 1, cpuMaxPercent: 1,
                        rssBytes: 1, rssMaxBytes: 1, samples: 1, validCPUSamples: 1, pid: Int32(pid), quality: .valid)
        }
        clients["이 Mac"] = mock
        let result = try call(tools(), "summarize", ["server": "local"])
        XCTAssertFalse(result.isError)
        let server = try XCTUnwrap(result.data["servers"]?.array?.first)
        let groups = Dictionary(uniqueKeysWithValues: try XCTUnwrap(server["attention"]?.array).map { ($0["key"]!.string!, $0) })
        XCTAssertEqual(groups["failed"]?["examples"], ["gui/501/crash.job"])
        XCTAssertEqual(groups["repeatedRestarts"]?["examples"], ["gui/501/loop.job"])
        XCTAssertEqual(groups["recentlyStarted"]?["count"], 2)
        XCTAssertEqual(groups["invalidSignature"]?["examples"], ["gui/501/odd.job"])
        XCTAssertEqual(groups["unclassified"]?["count"], 2, "an older collector's row without provenance is unclassified")
        XCTAssertEqual(groups["unknownState"]?["examples"], ["gui/501/ghost.job"])
        XCTAssertEqual(server["byOrigin"]?["launched"], 4)
        XCTAssertEqual(server["byState"]?["failed"], 1)
        XCTAssertEqual(mock.historyQueries.count, 2, "history is read only for recently started services")
    }

    /// The summary's invalid-signature group depends on the classifier's wording; this keeps the two in step.
    func testInvalidSignatureMarkerMatchesClassifier() {
        struct Inspector: ProvenanceInspecting {
            let home = "/Users/tester"
            func resolvingSymlinks(_ path: String) -> String { path }
            func exists(_ path: String) -> Bool { true }
            func fileStatus(_ path: String) -> FileStatus { .present }
            func modificationDate(_ path: String) -> Date? { nil }
            func signature(_ path: String) -> CodeSignature { .invalid }
            func bundle(at path: String) -> AppBundleInfo? { nil }
            func appName(bundleIdentifier: String) -> String? { nil }
            func appBundlePath(bundleIdentifier: String) -> String? { nil }
        }
        let provenance = ServiceProvenanceClassifier.classify(DefinitionFacts(label: "dev.example.tool", path: "/Library/LaunchAgents/dev.example.tool.plist", program: "/Library/Vendor/bin/tool"),
                                                              environment: Inspector())
        XCTAssertEqual(provenance.kind, .unclassified)
        XCTAssertTrue(provenance.evidence.contains(LaunchBoardTools.invalidSignatureMarker), provenance.evidence)
    }

    func testReadLogNeedsSettingAndOnlyDefinitionFiles() throws {
        let label = "dev.example.logs"
        let errPath = local.home.path + "/Library/Logs/x.err"
        try local.addAgent(label, plist: ["StandardErrorPath": errPath])
        local.logs[errPath] = String(repeating: "x", count: 100) + "TAIL"
        let tools = tools()
        let id: JSONValue = .string(local.domain + "/" + label)
        var result = try call(tools, "read_log", ["service_id": id, "stream": "stderr"])
        XCTAssertEqual(result.data["error"]?["code"], "permission_required")
        XCTAssertEqual(records.map(\.outcome), [.requested, .denied], "a refused log read is recorded too")
        settings.allowLogs = true
        result = try call(tools, "read_log", ["service_id": id, "stream": "stderr", "max_bytes": 4])
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.data["text"], "TAIL")
        XCTAssertEqual(records.last?.outcome, .logRead)
        XCTAssertFalse(result.data.prettyText().contains(errPath), "the log path is not returned")
        XCTAssertEqual(try call(tools, "read_log", ["service_id": id, "stream": "stdout"]).data["error"]?["code"], "no_log")
        XCTAssertEqual(try call(tools, "read_log", ["service_id": id, "stream": "stderr", "max_bytes": 65_537]).data["error"]?["code"], "invalid_argument")
        XCTAssertEqual(try call(tools, "read_log", ["service_id": id, "stream": "both"]).data["error"]?["code"], "invalid_argument")
        XCTAssertEqual(try call(tools, "read_log", ["service_id": .string(local.domain + "/dev.none"), "stream": "stderr"]).data["error"]?["code"], "not_found")
        remotes = [ServerDescriptor(name: "studio", transport: .ssh(SSHTransportConfig(host: "studio", user: nil, port: nil, remoteCommand: CollectorPaths.defaultRemoteCommand)), pinnedServerID: ServerID(UUID()))]
        XCTAssertTrue(try call(tools, "read_log", ["server": "studio", "service_id": id, "stream": "stderr"]).summary.contains("원격"))
        XCTAssertTrue(try call(self.tools(localHost: false), "read_log", ["service_id": id, "stream": "stderr"]).isError)
    }

    func testControlNeedsSettingAndRecordsEveryRequest() throws {
        let label = "dev.example.ctl"
        try local.addAgent(label, pid: 100)
        let id: JSONValue = .string(local.domain + "/" + label)
        let tools = tools()
        var result = try call(tools, "restart_service", ["service_id": id])
        XCTAssertEqual(result.data["error"]?["code"], "permission_required")
        XCTAssertEqual(result.data["changed"], false)
        XCTAssertTrue(local.controls.isEmpty, "nothing runs while the setting is off")
        XCTAssertEqual(records.map(\.outcome), [.requested, .denied])

        settings.allowControl = true
        result = try call(tools, "stop_service", ["service_id": id])
        XCTAssertFalse(result.isError, result.summary)
        XCTAssertEqual(local.controls.map(\.0), [.stop])
        XCTAssertEqual(result.data["confirmed"], true)
        XCTAssertEqual(result.data["commands"], [["launchctl", "bootout", .string(local.domain + "/" + label)]])
        XCTAssertEqual(result.data["before"]?["state"], "running")
        XCTAssertEqual(result.data["after"]?["state"], "notLoaded")
        XCTAssertEqual(records.suffix(3).map(\.outcome), [.requested, .commandSent, .confirmed], "the command is recorded before it is sent")
        XCTAssertTrue(records.suffix(2).first?.text.contains("launchctl bootout") == true)
        XCTAssertTrue(records.allSatisfy { $0.serviceID == local.domain + "/" + label })

        result = try call(tools, "start_service", ["service_id": id])
        XCTAssertEqual(result.data["commands"], [["launchctl", "bootstrap", .string(local.domain), .string("~/Library/LaunchAgents/\(label).plist")], ["launchctl", "kickstart", .string(local.domain + "/" + label)]],
                       "a path in a command is shown with ~")
        XCTAssertEqual(result.data["after"]?["pid"], 4_242)

        local.failFollowUp = true; local.loads = 0
        result = try call(tools, "restart_service", ["service_id": id])
        XCTAssertEqual(result.data["confirmed"], false)
        XCTAssertNotNil(result.data["followUpError"]?.string)
        XCTAssertEqual(records.last?.outcome, .unconfirmed)
    }

    func testControlRefusesOutsidePolicyRemoteAndCollectorOnly() throws {
        settings.allowControl = true
        local.services.append(Service(label: "com.example.daemon", domain: "system", path: "/Library/LaunchDaemons/com.example.daemon.plist", runtime: RuntimeEntry(pid: 5, exit: 0), observed: false))
        let tools = tools()
        var result = try call(tools, "stop_service", ["service_id": "system/com.example.daemon"])
        XCTAssertEqual(result.data["error"]?["code"], "denied")
        XCTAssertTrue(result.summary.contains("시스템 도메인"))
        result = try call(tools, "stop_service", ["service_id": .string(local.domain + "/dev.missing")])
        XCTAssertEqual(result.data["error"]?["code"], "denied")
        // A symlinked definition is refused by the shared policy.
        try FileManager.default.createDirectory(at: local.agents, withIntermediateDirectories: true)
        let real = root.appendingPathComponent("real.plist")
        try PropertyListSerialization.data(fromPropertyList: ["Label": "dev.link"], format: .xml, options: 0).write(to: real)
        let link = local.agents.appendingPathComponent("dev.link.plist")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        local.services.append(Service(label: "dev.link", domain: local.domain, path: link.path, runtime: RuntimeEntry(pid: 6, exit: 0)))
        XCTAssertEqual(try call(tools, "restart_service", ["service_id": .string(local.domain + "/dev.link")]).data["error"]?["code"], "denied")
        XCTAssertTrue(local.controls.isEmpty)
        XCTAssertEqual(records.map(\.outcome), [.requested, .denied, .requested, .denied, .requested, .denied])

        remotes = [ServerDescriptor(name: "studio", transport: .ssh(SSHTransportConfig(host: "studio", user: nil, port: nil, remoteCommand: CollectorPaths.defaultRemoteCommand)), pinnedServerID: ServerID(UUID()))]
        result = try call(tools, "restart_service", ["server": "studio", "service_id": "gui/501/x"])
        XCTAssertTrue(result.isError); XCTAssertTrue(result.summary.contains("원격"))
        XCTAssertTrue(try call(self.tools(localHost: false), "restart_service", ["service_id": "gui/501/x"]).isError)
        XCTAssertTrue(local.controls.isEmpty)
        XCTAssertTrue(connected.isEmpty, "control never contacts a collector or SSH server")
        XCTAssertEqual(records.suffix(4).map(\.outcome), [.requested, .denied, .requested, .denied], "remote and collector-only refusals are recorded")
    }

    /// Codex review #1: no record, no command.
    func testControlRefusedWhenRecordCannotBeWritten() throws {
        settings.allowControl = true
        let label = "dev.example.audit"
        try local.addAgent(label, pid: 100)
        let id: JSONValue = .string(local.domain + "/" + label)
        recordsBeforeFailure = 0
        var result = try call(tools(), "restart_service", ["service_id": id])
        XCTAssertEqual(result.data["error"]?["code"], "record_unavailable")
        XCTAssertEqual(result.data["changed"], false)
        XCTAssertTrue(local.controls.isEmpty)
        XCTAssertEqual(local.loads, 0, "not even the scan runs without a record")
        // The request is recorded but the write right before the command fails: still nothing is sent.
        recordsBeforeFailure = 1; records = []
        result = try call(tools(), "restart_service", ["service_id": id])
        XCTAssertEqual(result.data["error"]?["code"], "record_unavailable")
        XCTAssertTrue(local.controls.isEmpty, "launchctl is never called when the command cannot be recorded")
        XCTAssertEqual(records.map(\.outcome), [.requested])
        // A result record that fails after the command ran is reported, not hidden.
        recordsBeforeFailure = 2; records = []
        result = try call(tools(), "restart_service", ["service_id": id])
        XCTAssertFalse(result.isError)
        XCTAssertEqual(local.controls.count, 1)
        XCTAssertNotNil(result.data["recordError"]?.string)
        XCTAssertTrue(result.summary.contains("결과 기록을 남기지 못했습니다"))
        // Log reads follow the same rule.
        settings.allowLogs = true; recordsBeforeFailure = 0
        XCTAssertEqual(try call(tools(), "read_log", ["service_id": id, "stream": "stdout"]).data["error"]?["code"], "record_unavailable")
    }

    /// Codex review #2: malformed and refused requests leave a record.
    func testMalformedControlRequestsAreRecorded() throws {
        settings.allowControl = true
        let tools = tools()
        XCTAssertEqual(try call(tools, "stop_service", ["service_id": "not-an-id\u{7}"]).data["error"]?["code"], "invalid_argument")
        XCTAssertEqual(try call(tools, "stop_service", [:]).data["error"]?["code"], "invalid_argument")
        XCTAssertEqual(try call(tools, "stop_service", ["service_id": "gui/501/x", "force": true]).data["error"]?["code"], "invalid_argument")
        XCTAssertEqual(records.map(\.outcome), [.requested, .denied, .requested, .denied, .requested, .denied])
        XCTAssertNil(records[0].serviceID)
        XCTAssertTrue(records[0].text.contains("‘not-an-id’"), "the given ID is kept without control characters: \(records[0].text)")
        XCTAssertTrue(records[2].text.contains("대상 없음"))
        XCTAssertEqual(records[4].serviceID, "gui/501/x")
        XCTAssertTrue(local.controls.isEmpty)
        XCTAssertEqual(Set(records.compactMap(\.id)).count, records.count, "every record has its own ID")
    }

    /// Codex review #3: one budget for the whole call; a hung server cannot hold the session.
    func testReadToolsFinishWithinCallBudget() throws {
        let hung = client(services: [row("a")])
        hung.hangSnapshot = true
        clients["이 Mac"] = hung
        let tools = tools()
        tools.callBudget = 0.6
        var started = Date()
        var result = try call(tools, "list_servers")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "a hung collector is cut off at the call budget")
        XCTAssertEqual(result.data["servers"]?.array?.first?["connection"], "failed")
        XCTAssertEqual(result.data["servers"]?.array?.first?["error"]?["kind"], "timeout")
        XCTAssertGreaterThanOrEqual(hung.closeCount, 1)
        XCTAssertTrue(timeouts.allSatisfy { $0 <= 0.6 }, "each request gets at most what is left: \(timeouts)")

        let start = Int64(now.timeIntervalSince1970) - 60
        let slow = client(services: (0..<20).map { row("job\($0)", start: start) })
        slow.historyDelay = 0.2
        clients["이 Mac"] = slow
        started = Date()
        result = try call(tools, "summarize", ["server": "local"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertLessThan(slow.historyQueries.count, 20, "history checks stop when the budget is spent")
        let note = result.data["servers"]?.array?.first?["attention"]?.array?.first { $0["key"] == "repeatedRestarts" }?["note"]?.string
        XCTAssertTrue(note?.contains("시간 상한") == true, note ?? "")
        XCTAssertEqual(LaunchBoardTools.defaultCallBudget, 30)
    }

    /// Codex review r2 #1: a collector that hangs while the connection is being created still cannot outlast the budget,
    /// and a connection that arrives after the call gave up is closed.
    func testConnectionCreationIsBoundedByCallBudget() throws {
        let late = client(services: [row("a")])
        clients["이 Mac"] = late
        connectDelay = 1.5
        let tools = tools()
        tools.callBudget = 0.4
        let started = Date()
        let result = try call(tools, "list_servers")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.2, "the call ends at its budget, not when connecting ends")
        XCTAssertEqual(result.data["servers"]?.array?.first?["connection"], "failed")
        XCTAssertEqual(result.data["servers"]?.array?.first?["error"]?["kind"], "timeout")
        let deadline = Date().addingTimeInterval(5)
        while late.closeCount == 0, Date() < deadline { usleep(50_000) }
        XCTAssertEqual(late.closeCount, 1, "the abandoned connection is closed when it finally opens")
    }

    /// Codex review r2 #2: control and log calls refused before reaching the tool are recorded; read tools are not.
    func testProtocolRejectedControlCallsAreRecorded() throws {
        let tools = tools()
        let server = MCPServer(tools: tools)
        _ = server.handle(Data(#"{"jsonrpc":"2.0","id":0,"method":"tools/call","params":{"name":"stop_service","arguments":{"service_id":"gui/501/x"}}}"#.utf8))
        XCTAssertEqual(records.map(\.outcome), [.requested, .denied], "a control call before initialize is recorded")
        _ = server.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8))
        records = []
        for name in ["start_service", "restart_service", "stop_service", "read_log"] {
            let response = try JSONDecoder().decode(JSONValue.self, from: try XCTUnwrap(server.handle(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"\#(name)","arguments":"gui/501/x"}}"#.utf8))))
            XCTAssertEqual(response["error"]?["code"], .int(-32602), name)
        }
        XCTAssertEqual(records.map(\.tool), ["start_service", "start_service", "restart_service", "restart_service", "stop_service", "stop_service", "read_log", "read_log"])
        XCTAssertEqual(records.map(\.outcome), [.requested, .denied, .requested, .denied, .requested, .denied, .requested, .denied])
        XCTAssertTrue(local.controls.isEmpty)
        records = []
        _ = server.handle(Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_services","arguments":[1]}}"#.utf8))
        XCTAssertTrue(records.isEmpty, "read tools leave no record")
        recordsBeforeFailure = 0
        XCTAssertNotNil(server.handle(Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"stop_service","arguments":5}}"#.utf8)), "a failed record never blocks the protocol answer")
    }

    func testControlFlowSharedRule() {
        let running = Service(label: "a", domain: "gui/501", runtime: RuntimeEntry(pid: 1, exit: 0))
        let stopped = Service(label: "a", domain: "gui/501")
        XCTAssertTrue(ServiceControlFlow.achieved(.stop, current: stopped))
        XCTAssertTrue(ServiceControlFlow.achieved(.stop, current: nil))
        XCTAssertFalse(ServiceControlFlow.achieved(.stop, current: running))
        XCTAssertTrue(ServiceControlFlow.achieved(.restart, current: running))
        XCTAssertFalse(ServiceControlFlow.achieved(.start, current: stopped))
        let report = ServiceControlFlow.run(.start, serviceID: "gui/501/a", home: URL(fileURLWithPath: "/nonexistent"), uid: 501,
                                            load: { throw BoardError.message("x") }, control: { _, _ in XCTFail("no command without a fresh observation") }, pause: { _ in })
        XCTAssertNotNil(report.denial)
        XCTAssertFalse(report.commandSent)
    }

    func testSettingsStoreFailsClosed() throws {
        let store = MCPSettingsStore(url: root.appendingPathComponent("data/mcp-settings.json"))
        XCTAssertEqual(try store.load(), .off)
        try store.save(MCPSettings(allowControl: true, allowLogs: false))
        XCTAssertEqual(try store.load(), MCPSettings(allowControl: true, allowLogs: false))
        var info = stat(); XCTAssertEqual(stat(store.url.path, &info), 0); XCTAssertEqual(info.st_mode & 0o777, 0o600)
        chmod(store.url.path, 0o622)
        XCTAssertEqual(store.effective().settings, .off, "a file others can write never grants control")
        XCTAssertNotNil(store.effective().problem)
        try Data("{broken".utf8).write(to: store.url); chmod(store.url.path, 0o600)
        XCTAssertEqual(store.effective().settings, .off)
        try FileManager.default.removeItem(at: store.url)
        let target = root.appendingPathComponent("elsewhere.json")
        try Data(#"{"allowControl":true,"allowLogs":true}"#.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: store.url, withDestinationURL: target)
        XCTAssertEqual(store.effective().settings, .off, "a symlink is refused")
        XCTAssertEqual(try JSONDecoder().decode(MCPSettings.self, from: Data("{}".utf8)), .off)
    }

    func testAuditLogAppendsAndStaysBounded() throws {
        let log = MCPAuditLog(url: root.appendingPathComponent("data/mcp-events.jsonl"))
        XCTAssertEqual(try log.entries(), [])
        try log.append(MCPAuditEntry(date: now, tool: "stop_service", serviceID: "gui/501/a", outcome: .confirmed, text: "중지 후 미등록"))
        XCTAssertEqual(try log.entries().first?.serviceID, "gui/501/a")
        XCTAssertEqual(try log.entries().first?.eventOutcome, .confirmed)
        let text = String(repeating: "가", count: 120)
        for index in 0..<1_200 { try log.append(MCPAuditEntry(date: now.addingTimeInterval(TimeInterval(index)), tool: "t", serviceID: "gui/501/\(index)", outcome: .commandSent, text: text)) }
        var info = stat(); XCTAssertEqual(stat(log.url.path, &info), 0)
        XCTAssertLessThanOrEqual(Int(info.st_size), MCPAuditLog.maxBytes)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        let entries = try log.entries()
        XCTAssertEqual(entries.last?.serviceID, "gui/501/1199", "the newest entries survive trimming")
        XCTAssertGreaterThan(entries.count, 100)
    }

    func testLogTailHonoursMaxBytesAndRefusesSymlinks() throws {
        let file = root.appendingPathComponent("out.log")
        try Data((String(repeating: "a", count: 70_000) + "END").utf8).write(to: file)
        XCTAssertEqual(try ServiceLoader.logTail(file.path, maxBytes: 3), "END")
        XCTAssertEqual(try ServiceLoader.logTail(file.path).utf8.count, 65_536)
        XCTAssertEqual(try ServiceLoader.logTail(file.path, maxBytes: 1_000_000).utf8.count, 65_536, "capped at 64 KB")
        let link = root.appendingPathComponent("link.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try ServiceLoader.logTail(link.path))
        // Codex review #4: a symlinked parent folder is refused too.
        let real = root.appendingPathComponent("real-logs")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("SECRET".utf8).write(to: real.appendingPathComponent("app.log"))
        let linkedFolder = root.appendingPathComponent("linked-logs")
        try FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: real)
        XCTAssertThrowsError(try ServiceLoader.logTail(linkedFolder.appendingPathComponent("app.log").path)) { error in
            XCTAssertTrue(error.localizedDescription.contains("상위 폴더"), error.localizedDescription)
        }
        // `deep-link/../app.log` reads elsewhere/app.log through the kernel but looks like root/app.log as written: refused.
        let deep = root.appendingPathComponent("elsewhere/deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("OTHER".utf8).write(to: root.appendingPathComponent("elsewhere/app.log"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("deep-link"), withDestinationURL: deep)
        XCTAssertThrowsError(try ServiceLoader.logTail(root.path + "/deep-link/../app.log"), "a .. through a symlinked folder is refused")
        XCTAssertEqual(try ServiceLoader.logTail(real.appendingPathComponent("app.log").path), "SECRET")
        // The temporary root sits under /var, macOS's own alias of /private/var: that is the same folder, not a symlink to elsewhere.
        XCTAssertTrue(root.path.hasPrefix("/var/") || root.path.hasPrefix("/private/var/"))
        let privateSpelling = "/private" + real.appendingPathComponent("app.log").path.replacingOccurrences(of: "/private", with: "")
        XCTAssertEqual(try ServiceLoader.logTail(privateSpelling), "SECRET")
        for bad in ["relative.log", root.path + "/", root.appendingPathComponent("..").path, root.path + "/real-logs/../real-logs/app.log"] { XCTAssertThrowsError(try ServiceLoader.logTail(bad), bad) }
        XCTAssertEqual(try ServiceLoader.logTail(root.path + "/./real-logs//app.log"), "SECRET", "harmless . and empty components are fine")
    }
}
