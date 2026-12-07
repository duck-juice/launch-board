import Foundation

/// Launch Board's MCP tools. Reads go through the collector protocol (local socket or pinned SSH), exactly like the CLI;
/// definition details, logs and control are local-only and use the app's own reader, policy and control flow.
public final class LaunchBoardTools: MCPToolProvider, @unchecked Sendable {
    public static let localName = "local"
    public static let defaultLimit = 200
    public static let maxLimit = 500
    public static let defaultLogBytes = 16_384
    /// Attention lists show this many example IDs per group; counts are always complete.
    static let exampleLimit = 20
    /// Repeated-restart check: services whose current process started within this window get one history query each, at most `restartCandidates`.
    static let restartWindow: TimeInterval = 3_600
    static let restartCandidates = 20
    /// A service counts as repeatedly restarting with at least this many distinct PIDs within `restartWindow`.
    static let restartPIDThreshold = 3
    /// Evidence wording the classifier uses for an invalid signature (`ServiceProvenanceClassifier`); guarded by a test.
    static let invalidSignatureMarker = "서명이 유효하지"
    static let recordRefusal = "MCP 기록을 남길 수 없어 명령을 보내지 않았습니다."

    /// One read tool call (all servers, every collector request) ends within this many seconds; each request gets only what is left.
    public static let defaultCallBudget: TimeInterval = 30
    /// Upper bound for one collector request, further cut to the call's remaining budget.
    static let requestTimeout: TimeInterval = 10

    let environment: MCPEnvironment
    /// Client name from `initialize`, kept in the audit record.
    public var clientName: () -> String? = { nil }
    public var callBudget: TimeInterval = LaunchBoardTools.defaultCallBudget
    /// Budget of the read tool call in progress (calls are handled one at a time).
    var budget: CallBudget?

    public init(environment: MCPEnvironment) { self.environment = environment }

    // MARK: Definitions

    public var definitions: [MCPToolDefinition] { Self.toolDefinitions }

    static let serverProperty: JSONValue = ["type": "string", "description": "Server name from list_servers. \"local\" is this Mac."]
    static let serviceIDProperty: JSONValue = ["type": "string", "minLength": 3, "maxLength": 2_100,
                                               "description": "Service ID as domain/label, e.g. gui/501/com.example.agent or system/com.example.daemon."]
    static func schema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var value: [String: JSONValue] = ["type": "object", "properties": .object(properties), "additionalProperties": false]
        if !required.isEmpty { value["required"] = .array(required.map(JSONValue.string)) }
        return .object(value)
    }
    static let controlNote = "Acts only on this Mac, only on the current user's own LaunchAgent whose plist is a regular file in ~/Library/LaunchAgents with a matching Label (no system services, symlinks, duplicate definitions or remote Macs). Requires the person to have turned on 'Allow MCP control' in Launch Board settings; otherwise it fails with a settings error. There is no per-request confirmation, so call it only when the person asked for this change. Each launchctl call is limited to 30 seconds. The result states the command sent and the run state observed afterwards; it does not judge service health. Every request, refusal and result is recorded in Launch Board's event history with source MCP; if the record cannot be written, nothing is changed."

    static let toolDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(name: "list_servers", title: "List servers",
                          description: "Each read tool call finishes within 30 seconds; servers that do not answer in time are reported as timed out. Lists this Mac (\"local\") and the remote Macs configured in Launch Board, with connection state, last observation time (server clock), staleness and collector version. Remote Macs are reached read-only over SSH and only when their identity was pinned in Launch Board. A failed or stale connection is reported as such.",
                          inputSchema: schema([:]), readOnly: true, openWorld: true),
        MCPToolDefinition(name: "list_services", title: "List services",
                          description: "Lists launchd services from the collector of one server or, without server, of every reachable server. Each row has the service ID (domain/label), server, source category (origin: launched = started by the person, appInstalled = installed by an app, macOS = part of macOS, unclassified) with app name and Homebrew flag, run state, PID, CPU % (1 core = 100, main PID only) and RSS, and TCP LISTEN ports (null = unknown). health is always \"unknown\": Launch Board does not judge service health yet. Sorted by server then service ID; results are paged (default 200, max 500 per page) with nextCursor.",
                          inputSchema: schema(["server": serverProperty,
                                               "origin": ["type": "string", "enum": ["launched", "appInstalled", "macOS", "unclassified"]],
                                               "state": ["type": "string", "enum": ["running", "waiting", "scheduled", "notLoaded", "failed", "unknown"]],
                                               "query": ["type": "string", "maxLength": 200, "description": "Case-insensitive substring of the label or app name."],
                                               "limit": ["type": "integer", "minimum": 1, "maximum": .int(Int64(maxLimit))],
                                               "cursor": ["type": "string", "description": "nextCursor from the previous page with the same filters."]]),
                          readOnly: true, openWorld: true),
        MCPToolDefinition(name: "get_service", title: "Get service details",
                          description: "Details of one service: run state, last exit code or signal, source with evidence, CPU/RSS now and over the last 1 h and 24 h, process (PID) changes seen in history, TCP LISTEN ports. For this Mac it also summarizes the definition (executable with the home folder shown as ~, argument count, RunAtLoad/KeepAlive/schedule keys, whether stdout/stderr logs are set), the executable's code signature (Apple, team ID, ad-hoc, unsigned, invalid), whether Launch Board's control policy allows control, and recent MCP actions. Environment variables, raw launchctl output and log contents are never returned. Health is not judged.",
                          inputSchema: schema(["server": serverProperty, "service_id": serviceIDProperty], required: ["service_id"]), readOnly: true, openWorld: true),
        MCPToolDefinition(name: "summarize", title: "Summarize attention",
                          description: "Per server: service counts by source category and run state, and groups that need attention with counts and example IDs: failed (last exit non-zero or signal), repeated restarts (3 or more PIDs within an hour; checked for at most 20 recently started services), recently started processes, unclassified source, invalid code signature, unknown state. Also reports stale or failed collection. It does not judge service health.",
                          inputSchema: schema(["server": serverProperty]), readOnly: true, openWorld: true),
        MCPToolDefinition(name: "read_log", title: "Read service log",
                          description: "Returns the last max_bytes (default 16384, at most 65536) of the stdout or stderr log file named in the service's definition on this Mac. Only files named by StandardOutPath/StandardErrorPath are read; a symlink as the file or as any parent folder is refused (macOS's own /tmp, /var and /etc aliases are allowed). Remote logs are never read. Requires the person to have turned on 'Allow MCP log reading' in Launch Board settings; otherwise it fails with a settings error. Logs can contain private data: quote only what the person needs.",
                          inputSchema: schema(["server": serverProperty, "service_id": serviceIDProperty,
                                               "stream": ["type": "string", "enum": ["stdout", "stderr"]],
                                               "max_bytes": ["type": "integer", "minimum": 1, "maximum": .int(Int64(ServiceLoader.logTailLimit))]],
                                              required: ["service_id", "stream"]), readOnly: true),
        MCPToolDefinition(name: "start_service", title: "Start service",
                          description: "Starts one of the current user's own LaunchAgents (bootstrap from its plist if it is not loaded, then kickstart). " + controlNote,
                          inputSchema: schema(["server": serverProperty, "service_id": serviceIDProperty], required: ["service_id"]), readOnly: false, destructive: false, idempotent: true),
        MCPToolDefinition(name: "restart_service", title: "Restart service",
                          description: "Restarts one of the current user's own LaunchAgents (launchctl kickstart -k: the running process is killed and started again). " + controlNote,
                          inputSchema: schema(["server": serverProperty, "service_id": serviceIDProperty], required: ["service_id"]), readOnly: false, destructive: true, idempotent: false),
        MCPToolDefinition(name: "stop_service", title: "Stop service",
                          description: "Stops one of the current user's own LaunchAgents (launchctl bootout: unloads it until it is started again or the person logs in again; the plist is not deleted or disabled). " + controlNote,
                          inputSchema: schema(["server": serverProperty, "service_id": serviceIDProperty], required: ["service_id"]), readOnly: false, destructive: true, idempotent: true),
    ] + myServicesDefinitions

    public func call(_ name: String, arguments: [String: JSONValue]) -> MCPToolResult? {
        guard let definition = definitions.first(where: { $0.name == name }) else { return nil }
        do {
            let allowed = Self.allowedArguments(definition)
            // Control and log tools record the request first, so even a refused or malformed request leaves a trace.
            switch name {
            case "read_log": return readLog(arguments)
            case "start_service": return control(.start, arguments)
            case "restart_service": return control(.restart, arguments)
            case "stop_service": return control(.stop, arguments)
            case "add_my_service": return addMyService(arguments)
            case "remove_my_service": return removeMyService(arguments)
            default: break
            }
            if let unknown = arguments.keys.sorted().first(where: { !allowed.contains($0) }) { throw ArgumentError("알 수 없는 인자입니다: \(String(unknown.prefix(64)))") }
            let budget = CallBudget(seconds: callBudget)
            self.budget = budget
            defer { budget.finish(); self.budget = nil }
            switch name {
            case "list_servers": return listServers()
            case "list_services": return try listServices(arguments)
            case "get_service": return try getService(arguments)
            case "summarize": return try summarize(arguments)
            case "list_my_services": return listMyServices()
            default: return nil
            }
        } catch let error as ArgumentError {
            return .failure(error.message, code: "invalid_argument")
        } catch {
            return .failure((error as? LocalizedError)?.errorDescription ?? "도구 실행 중 오류가 발생했습니다.", code: "internal")
        }
    }

    /// Control and log tool calls that the protocol layer refused (arguments not an object, or sent before initialize) are recorded too,
    /// so every call naming one of these tools leaves a trace. Nothing was done, so a failed record changes nothing.
    public func rejected(_ name: String, reason: String) {
        let what: String
        switch name {
        case "read_log": what = "로그 읽기"
        case "start_service": what = ServiceAction.start.rawValue
        case "restart_service": what = ServiceAction.restart.rawValue
        case "stop_service": what = ServiceAction.stop.rawValue
        case "add_my_service": what = "내 서비스 추가"
        case "remove_my_service": what = "내 서비스 제거"
        default: return
        }
        let client = clientName()
        try? environment.record(MCPAuditEntry(tool: name, serviceID: nil, outcome: .requested, text: "\(what) 요청 · 형식 오류로 도구에 전달되지 않음", client: client))
        try? environment.record(MCPAuditEntry(tool: name, serviceID: nil, outcome: .denied, text: "거부 · \(reason)", client: client))
    }

    // MARK: Arguments

    static func allowedArguments(_ definition: MCPToolDefinition) -> Set<String> { Set(definition.inputSchema["properties"]?.object?.keys.map { $0 } ?? []) }
    static func unknownArgument(_ name: String, _ arguments: [String: JSONValue]) throws {
        guard let definition = toolDefinitions.first(where: { $0.name == name }) else { return }
        let allowed = allowedArguments(definition)
        if let unknown = arguments.keys.sorted().first(where: { !allowed.contains($0) }) { throw ArgumentError("알 수 없는 인자입니다: \(String(unknown.prefix(64)))") }
    }

    struct ArgumentError: Error { let message: String; init(_ message: String) { self.message = message } }

    static func string(_ arguments: [String: JSONValue], _ key: String, maxLength: Int) throws -> String? {
        guard let value = arguments[key], value != .null else { return nil }
        guard let text = value.string else { throw ArgumentError("\(key)는 문자열이어야 합니다.") }
        guard text.utf8.count <= maxLength else { throw ArgumentError("\(key)가 너무 깁니다(최대 \(maxLength)바이트).") }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw ArgumentError("\(key)에 제어 문자가 있습니다.") }
        return text
    }
    static func integer(_ arguments: [String: JSONValue], _ key: String, range: ClosedRange<Int>) throws -> Int? {
        guard let value = arguments[key], value != .null else { return nil }
        guard let number = value.integer, number >= Int64(range.lowerBound), number <= Int64(range.upperBound) else { throw ArgumentError("\(key)는 \(range.lowerBound)–\(range.upperBound) 범위의 정수여야 합니다.") }
        return Int(number)
    }
    /// domain/label with a known domain form and bounded parts.
    static func serviceID(_ arguments: [String: JSONValue]) throws -> (domain: String, label: String) {
        guard let text = try string(arguments, "service_id", maxLength: 2_100) else { throw ArgumentError("service_id가 필요합니다(domain/label).") }
        guard let key = ServiceKey(serverID: ServerID(UUID()), serviceID: text), key.domain.utf8.count <= MonitorProtocol.maxFieldLength, key.label.utf8.count <= MonitorProtocol.maxFieldLength else {
            throw ArgumentError("service_id 형식이 올바르지 않습니다. 예: gui/501/com.example.agent 또는 system/com.example.daemon")
        }
        return (key.domain, key.label)
    }

    // MARK: Servers

    struct Target {
        let key: String
        let descriptor: ServerDescriptor
        var isLocal: Bool { if case .local = descriptor.transport { return true }; return false }
    }
    struct Observation {
        let target: Target
        let connection: MonitorConnection
        let snapshot: MonitorSnapshot
        var hello: MonitorHello { connection.hello }
        var stale: Bool { snapshot.isStale(sampleInterval: hello.collector.sampleIntervalSeconds) }
    }
    struct ObservationFailure: Error { let kind: String; let message: String }

    func targets() -> (targets: [Target], problem: String?) {
        let local = Target(key: Self.localName, descriptor: .local())
        do { return ([local] + (try environment.remoteServers()).filter { $0.name != Self.localName }.map { Target(key: $0.name, descriptor: $0) }, nil) }
        catch { return ([local], (error as? LocalizedError)?.errorDescription ?? "서버 설정을 읽지 못했습니다.") }
    }
    func target(named name: String?) throws -> Target {
        let all = targets()
        let wanted = name ?? Self.localName
        guard let found = all.targets.first(where: { $0.key == wanted }) else {
            throw ArgumentError("서버 '\(String(wanted.prefix(64)))'이(가) 없습니다. 사용 가능: \(all.targets.map(\.key).joined(separator: ", "))" + (all.problem.map { " · \($0)" } ?? ""))
        }
        return found
    }
    func observe(_ target: Target) -> Result<Observation, ObservationFailure> {
        if case .ssh = target.descriptor.transport, !target.descriptor.isPinned {
            return .failure(ObservationFailure(kind: "notPinned", message: "서버 신원이 고정되지 않아 연결하지 않았습니다. Launch Board 설정의 서버 탭에서 신원을 확인하세요."))
        }
        let budget = self.budget
        guard let timeout = requestTimeout(budget) else { return .failure(budgetFailure()) }
        let connection: MonitorConnection
        do { connection = try connectWithin(budget, target.descriptor, timeout) } catch { return .failure(failure(error)) }
        // The budget closes the connection when the call's time is up, which ends any request still waiting.
        budget?.watch(connection)
        do { return .success(Observation(target: target, connection: connection, snapshot: try connection.snapshot())) }
        catch { connection.close(); return .failure(failure(error)) }
    }
    /// Opens a connection, waiting at most for what is left of the budget. Creating a connection (socket connect, ssh start, hello)
    /// runs on its own thread, so a transport that blocks there cannot hold the call past its deadline; a connection that
    /// arrives after the call gave up is closed at once.
    func connectWithin(_ budget: CallBudget?, _ descriptor: ServerDescriptor, _ timeout: TimeInterval) throws -> MonitorConnection {
        guard let budget else { return try environment.connect(descriptor, timeout) }
        final class Pending: @unchecked Sendable {
            let lock = NSLock(); let done = DispatchSemaphore(value: 0)
            var result: Result<MonitorConnection, Error>?; var abandoned = false
        }
        let pending = Pending()
        let environment = self.environment
        Thread.detachNewThread {
            let result = Result { try environment.connect(descriptor, timeout) }
            pending.lock.lock()
            guard !pending.abandoned else { pending.lock.unlock(); if case let .success(late) = result { late.close() }; return }
            pending.result = result; pending.lock.unlock(); pending.done.signal()
        }
        _ = pending.done.wait(timeout: .now() + max(0, budget.remaining))
        pending.lock.lock(); defer { pending.lock.unlock() }
        guard let result = pending.result else { pending.abandoned = true; budget.expire(); throw MonitorClientError.timeout }
        return try result.get()
    }
    /// Time for the next collector request: at most `requestTimeout`, never past the call's budget; nil when the budget is spent.
    func requestTimeout(_ budget: CallBudget?) -> TimeInterval? {
        guard let budget else { return Self.requestTimeout }
        let remaining = budget.remaining
        return remaining > 0.05 ? min(Self.requestTimeout, remaining) : nil
    }
    var budgetExhausted: Bool { budget.map { requestTimeout($0) == nil } ?? false }
    func budgetFailure() -> ObservationFailure {
        ObservationFailure(kind: "timeout", message: "도구 호출 전체 시간 상한(\(Int(callBudget))초) 안에 응답을 받지 못했습니다. 최신 상태가 아닐 수 있습니다.")
    }
    func failure(_ error: Error) -> ObservationFailure {
        if budget?.expired == true { return budgetFailure() }
        return ObservationFailure(kind: (error as? MonitorClientError)?.kind.rawValue ?? "unavailable", message: (error as? LocalizedError)?.errorDescription ?? "연결하지 못했습니다.")
    }
    /// Observes several servers at once; SSH round trips dominate, so they run in parallel.
    func observeAll(_ targets: [Target]) -> [Result<Observation, ObservationFailure>] {
        final class Box: @unchecked Sendable { var values: [Result<Observation, ObservationFailure>?]; let lock = NSLock(); init(_ count: Int) { values = Array(repeating: nil, count: count) } }
        let box = Box(targets.count)
        DispatchQueue.concurrentPerform(iterations: targets.count) { index in
            let result = observe(targets[index])
            box.lock.lock(); box.values[index] = result; box.lock.unlock()
        }
        return box.values.map { $0 ?? .failure(ObservationFailure(kind: "unavailable", message: "조회하지 못했습니다.")) }
    }

    func serverStatus(_ target: Target, _ result: Result<Observation, ObservationFailure>) -> JSONValue {
        var value: [String: JSONValue] = ["server": .string(target.key), "displayName": .string(target.isLocal ? "이 Mac" : target.descriptor.name),
                                          "transport": .string(target.isLocal ? "local" : "ssh"), "controllable": .bool(target.isLocal && environment.local != nil)]
        if case let .ssh(config) = target.descriptor.transport { value["host"] = .string(config.host); value["pinned"] = .bool(target.descriptor.isPinned) }
        switch result {
        case let .success(observation):
            let snapshot = observation.snapshot, hello = observation.hello
            value["connection"] = "ok"
            value["serverID"] = .string(snapshot.serverID.description)
            value["hostName"] = .string(hello.server.hostName)
            value["collectorVersion"] = .string(hello.collector.version)
            value["observedAt"] = .date(snapshot.observedAt)
            value["observationAgeSeconds"] = .number(snapshot.observationAge, digits: 0)
            value["collection"] = .string(snapshot.collection.state.rawValue)
            value["collectionError"] = .optional(snapshot.collection.lastError)
            value["stale"] = .bool(observation.stale)
            value["services"] = .int(Int64(snapshot.services.count))
        case let .failure(failure):
            value["connection"] = failure.kind == "notPinned" ? "notPinned" : "failed"
            value["error"] = ["kind": .string(failure.kind), "message": .string(failure.message)]
        }
        return .object(value)
    }
    static func statusLine(_ target: Target, _ result: Result<Observation, ObservationFailure>) -> String {
        switch result {
        case let .success(observation):
            let age = observation.snapshot.observationAge.map { String(format: "%.0f초 전", $0) } ?? "관측 없음"
            return "\(target.key): 연결됨 · 서비스 \(observation.snapshot.services.count)개 · 마지막 관측 \(age)(서버 시계)\(observation.stale ? " · 주의: 최신 관측 아님(\(observation.snapshot.collection.state.rawValue))" : "") · 수집기 \(observation.hello.collector.version)"
        case let .failure(failure):
            return "\(target.key): \(failure.kind == "notPinned" ? "신원 미고정" : "연결 실패") · \(failure.message)"
        }
    }

    func listServers() -> MCPToolResult {
        let all = targets()
        let results = observeAll(all.targets)
        defer { for case let .success(observation) in results { observation.connection.close() } }
        var lines = ["서버 \(all.targets.count)대 (원격은 SSH 읽기 전용 · 제어는 이 Mac만)"]
        lines += zip(all.targets, results).map { Self.statusLine($0, $1) }
        if let problem = all.problem { lines.append("서버 설정 문제: \(problem)") }
        var data: [String: JSONValue] = ["servers": .array(zip(all.targets, results).map { serverStatus($0, $1) })]
        if let problem = all.problem { data["configurationError"] = .string(problem) }
        return MCPToolResult(summary: lines.joined(separator: "\n"), data: .object(data))
    }

    // MARK: Rows

    static func provenance(_ service: ServiceSnapshot) -> ServiceProvenance { service.provenance?.displayable ?? .legacy(service.origin) }
    static func originJSON(_ provenance: ServiceProvenance, evidence: Bool) -> JSONValue {
        var value: [String: JSONValue] = ["kind": .string(provenance.kind.rawValue), "title": .string(provenance.kind.title), "homebrew": .bool(provenance.homebrew),
                                          "appName": .optional(provenance.appName)]
        if provenance.legacyCollector { value["legacyCollector"] = true }
        if evidence { value["evidence"] = .string(provenance.evidence) }
        return .object(value)
    }
    static func termination(_ service: ServiceSnapshot) -> String? {
        guard let exit = service.lastExitStatus, exit != 0 else { return nil }
        return RuntimeEntry(pid: nil, exit: exit).termination.summary
    }
    static func ports(_ service: ServiceSnapshot) -> JSONValue {
        guard let listeners = service.tcpListeners else { return .null }
        return .array(Set(listeners.map(\.port)).sorted().map { .int(Int64($0)) })
    }
    static func row(_ service: ServiceSnapshot, server: String, stale: Bool) -> JSONValue {
        var value: [String: JSONValue] = [
            "server": .string(server), "serviceID": .string(service.serviceID), "label": .string(service.label),
            "state": .string(service.state.rawValue), "health": "unknown",
            "origin": originJSON(provenance(service), evidence: false), "pid": .optional(service.pid), "lastExitStatus": .optional(service.lastExitStatus),
            "cpuPercent": .number(service.metrics?.cpuPercent), "cpuAverage1m": .number(service.metrics?.cpuAverage1m),
            "rssMB": .number(service.metrics?.rssBytes.map { Double($0) / 1_048_576 }), "tcpListenPorts": ports(service), "scheduled": .bool(service.scheduled),
        ]
        if let termination = termination(service) { value["termination"] = .string(termination) }
        if stale { value["observationStale"] = true }
        return .object(value)
    }
    static func rowLine(_ service: ServiceSnapshot, server: String) -> String {
        let provenance = provenance(service)
        var parts = ["[\(server)] \(service.serviceID)", service.state.runState.rawValue, provenance.shortTitle + (provenance.homebrew ? " · Homebrew" : "")]
        if let pid = service.pid { parts.append("PID \(pid)") }
        if let cpu = service.metrics?.cpuPercent { parts.append(String(format: "CPU %.1f%%", cpu)) }
        if let rss = service.metrics?.rssBytes { parts.append(String(format: "RSS %.1fMB", Double(rss) / 1_048_576)) }
        if let ports = service.tcpListeners, !ports.isEmpty { parts.append("포트 " + Set(ports.map(\.port)).sorted().map(String.init).joined(separator: ",")) }
        if let termination = termination(service) { parts.append(termination) }
        return parts.joined(separator: " · ")
    }

    // MARK: list_services

    func listServices(_ arguments: [String: JSONValue]) throws -> MCPToolResult {
        let serverName = try Self.string(arguments, "server", maxLength: 256)
        let origin = try Self.string(arguments, "origin", maxLength: 32).map { value -> ServiceSourceKind in
            guard let kind = ServiceSourceKind(rawValue: value) else { throw ArgumentError("origin은 launched, appInstalled, macOS, unclassified 중 하나입니다.") }
            return kind
        }
        let state = try Self.string(arguments, "state", maxLength: 32).map { value -> MonitorRunState in
            guard let state = MonitorRunState(rawValue: value) else { throw ArgumentError("state는 running, waiting, scheduled, notLoaded, failed, unknown 중 하나입니다.") }
            return state
        }
        let query = try Self.string(arguments, "query", maxLength: 200)?.trimmingCharacters(in: .whitespaces)
        let limit = try Self.integer(arguments, "limit", range: 1...Self.maxLimit) ?? Self.defaultLimit
        let filterKey = CollectorPaths.stableHash([serverName ?? "*", origin?.rawValue ?? "*", state?.rawValue ?? "*", query ?? ""].joined(separator: "\u{1F}"))
        let offset = try Self.string(arguments, "cursor", maxLength: 512).map { try Self.decodeCursor($0, filterKey: filterKey) } ?? 0

        let chosen: [Target] = try serverName.map { [try target(named: $0)] } ?? targets().targets
        let results = observeAll(chosen)
        defer { for case let .success(observation) in results { observation.connection.close() } }
        var matches: [(server: String, service: ServiceSnapshot, stale: Bool)] = []
        for case let .success(observation) in results {
            let services = observation.snapshot.services.filter { service in
                if let origin, Self.provenance(service).kind != origin { return false }
                if let state, service.state != state { return false }
                if let query, !query.isEmpty {
                    let app = Self.provenance(service).appName ?? ""
                    if service.label.range(of: query, options: .caseInsensitive) == nil && app.range(of: query, options: .caseInsensitive) == nil { return false }
                }
                return true
            }.sorted { $0.serviceID < $1.serviceID }
            matches += services.map { (observation.target.key, $0, observation.stale) }
        }
        let page = matches.dropFirst(offset).prefix(limit)
        let next = offset + page.count < matches.count ? Self.encodeCursor(offset: offset + page.count, filterKey: filterKey) : nil
        var lines = zip(chosen, results).map { Self.statusLine($0, $1) }
        lines.append("조건 일치 \(matches.count)개 중 \(page.isEmpty ? 0 : offset + 1)–\(offset + page.count) 표시\(next != nil ? " · 다음 페이지는 nextCursor 사용" : "") · 건강 상태는 판정하지 않음")
        lines += page.prefix(50).map { Self.rowLine($0.service, server: $0.server) }
        if page.count > 50 { lines.append("… 나머지 \(page.count - 50)개는 JSON 참조") }
        let data: JSONValue = ["servers": .array(zip(chosen, results).map { serverStatus($0, $1) }), "total": .int(Int64(matches.count)), "offset": .int(Int64(offset)),
                               "services": .array(page.map { Self.row($0.service, server: $0.server, stale: $0.stale) }), "nextCursor": .optional(next)]
        let anyFailed = results.contains { if case .failure = $0 { return true }; return false }
        // A single named server that cannot be reached is a failure; with several servers the others still answer.
        let isError = serverName != nil && anyFailed
        return MCPToolResult(summary: lines.joined(separator: "\n"), data: data, isError: isError)
    }
    static func encodeCursor(offset: Int, filterKey: String) -> String { Data("v1|\(offset)|\(filterKey)".utf8).base64EncodedString() }
    static func decodeCursor(_ text: String, filterKey: String) throws -> Int {
        guard let data = Data(base64Encoded: text) else { throw ArgumentError("cursor가 올바르지 않습니다.") }
        let parts = String(decoding: data, as: UTF8.self).split(separator: "|").map(String.init)
        guard parts.count == 3, parts[0] == "v1", let offset = Int(parts[1]), offset >= 0, offset <= 1_000_000 else { throw ArgumentError("cursor가 올바르지 않습니다.") }
        guard parts[2] == filterKey else { throw ArgumentError("cursor가 다른 조건으로 만들어졌습니다. 같은 server/origin/state/query로 다시 요청하세요.") }
        return offset
    }

    // MARK: get_service

    func getService(_ arguments: [String: JSONValue]) throws -> MCPToolResult {
        let target = try target(named: try Self.string(arguments, "server", maxLength: 256))
        let id = try Self.serviceID(arguments)
        let serviceID = id.domain + "/" + id.label
        let observation: Observation
        switch observe(target) {
        case let .success(value): observation = value
        case let .failure(failure): return .failure("\(target.key) 서버를 조회하지 못했습니다: \(failure.message)", code: failure.kind, extra: ["server": .string(target.key)])
        }
        defer { observation.connection.close() }
        guard let service = observation.snapshot.services.first(where: { $0.serviceID == serviceID }) else {
            return .failure("\(target.key) 서버에서 \(serviceID)을(를) 찾지 못했습니다(관측 목록에 없음).", code: "not_found", extra: ["server": .string(target.key)])
        }
        var data = Self.row(service, server: target.key, stale: observation.stale).object ?? [:]
        let provenance = Self.provenance(service)
        data["origin"] = Self.originJSON(provenance, evidence: true)
        data["observedAt"] = .date(observation.snapshot.observedAt)
        data["observationStale"] = .bool(observation.stale)
        if let metrics = service.metrics {
            data["metrics"] = ["sampledAt": .date(metrics.sampledAt), "cpuPercent": .number(metrics.cpuPercent), "cpuQuality": .string(metrics.cpuQuality.rawValue),
                               "cpuAverage1m": .number(metrics.cpuAverage1m), "cpuMax1m": .number(metrics.cpuMax1m), "rssMB": .number(metrics.rssBytes.map { Double($0) / 1_048_576 }),
                               "processStartedAt": .date(metrics.processStart.map { Date(timeIntervalSince1970: TimeInterval($0.seconds)) })]
        }
        data["tcpListeners"] = service.tcpListeners.map { .array($0.map { ["address": .string($0.address), "port": .int(Int64($0.port))] }) } ?? .null
        var lines = ["\(target.key) · \(serviceID)", "상태 \(service.state.runState.rawValue)\(Self.termination(service).map { " · \($0)" } ?? "") · 건강 상태는 판정하지 않음",
                     "출처 \(provenance.kind.title)\(provenance.appName.map { " · \($0)" } ?? "")\(provenance.homebrew ? " · Homebrew" : "") — \(provenance.evidence)"]
        if observation.stale { lines.append("주의: 최신 관측이 아닙니다(수집 상태 \(observation.snapshot.collection.state.rawValue)).") }

        // History is anchored on the server clock so client/server clock skew cannot shift the window.
        let until = observation.snapshot.generatedAt
        do {
            guard !budgetExhausted else { throw MonitorClientError.timeout }
            let history = try observation.connection.history(HistoryQuery(domain: id.domain, label: id.label, since: until.addingTimeInterval(-86_400), until: until, resolution: .auto, maxPoints: 1_500))
            let summary = Self.historySummary(history.points, until: until)
            data["history"] = .object(summary.json.merging(["resolution": .string(history.resolution.rawValue), "truncated": .bool(history.truncated)], uniquingKeysWith: { $1 }))
            lines.append(summary.line)
        } catch {
            data["history"] = ["available": false, "error": .string(failure(error).message)]
            lines.append("이력: 조회 실패")
        }

        if target.isLocal, let local = environment.local {
            let detail = localDetail(local, domain: id.domain, label: id.label, observed: service.observed)
            data["definition"] = detail.definition
            data["controlPolicy"] = detail.policy
            lines += detail.lines
            let settings = environment.settings()
            data["mcpPermissions"] = ["control": .bool(settings.settings.allowControl), "logs": .bool(settings.settings.allowLogs), "problem": .optional(settings.problem)]
            let recent = environment.records().filter { $0.serviceID == serviceID }.suffix(10)
            data["recentMCPEvents"] = .array(recent.reversed().map { ["date": .date($0.date), "tool": .string($0.tool), "outcome": .string($0.outcome.rawValue), "text": .string($0.text)] })
        } else {
            data["definition"] = ["available": false, "reason": .string(target.isLocal ? "합성 수집기 모드라 정의 파일을 읽지 않습니다." : "원격 Mac의 정의 파일은 MCP로 읽지 않습니다(읽기 전용 관측만).")]
            data["controlPolicy"] = ["allowed": false, "reason": .string(target.isLocal ? "합성 수집기 모드에서는 제어하지 않습니다." : "원격 Mac 서비스는 제어할 수 없습니다.")]
        }
        return MCPToolResult(summary: lines.joined(separator: "\n"), data: .object(data))
    }

    static func historySummary(_ points: [MetricPoint], until: Date) -> (json: [String: JSONValue], line: String) {
        let sorted = points.sorted { $0.start < $1.start }
        func window(_ seconds: TimeInterval) -> JSONValue {
            let slice = sorted.filter { $0.end > until.addingTimeInterval(-seconds) }
            let maxCPU = slice.compactMap { $0.cpuMaxPercent ?? $0.cpuPercent }.max()
            let maxRSS = slice.compactMap { $0.rssMaxBytes ?? $0.rssBytes }.max()
            let latestRSS = slice.last(where: { $0.rssBytes != nil })?.rssBytes
            return ["points": .int(Int64(slice.count)), "samples": .int(Int64(slice.reduce(0) { $0 + $1.samples })),
                    "cpuAverage": .number(MetricMath.weightedCPUAverage(slice)), "cpuMax": .number(maxCPU),
                    "rssLatestMB": .number(latestRSS.map { Double($0) / 1_048_576 }), "rssMaxMB": .number(maxRSS.map { Double($0) / 1_048_576 })]
        }
        var changes: [(Date, Int32, Int32)] = []
        var previous: Int32?
        for point in sorted {
            guard let pid = point.pid else { continue }
            if let previous, previous != pid { changes.append((point.start, previous, pid)) }
            previous = pid
        }
        let json: [String: JSONValue] = [
            "available": true, "window1h": window(3_600), "window24h": window(86_400),
            "processChanges": .array(changes.suffix(20).map { ["at": .date($0.0), "fromPID": .int(Int64($0.1)), "toPID": .int(Int64($0.2))] }),
            "processChangeCount": .int(Int64(changes.count)),
            "note": "processChanges are PID changes seen between stored samples (a lower bound for restarts; minute aggregates can hide several). Stopped periods appear as gaps, not zero.",
        ]
        let line = "이력(서버 시계 기준 24시간): 점 \(sorted.count)개 · 관측된 PID 변경 \(changes.count)회" + (MetricMath.weightedCPUAverage(sorted).map { String(format: " · 평균 CPU %.1f%%", $0) } ?? "")
        return (json, line)
    }

    /// The home folder as `~`. Both sides are standardized, so /private/var and /var spellings of one folder agree.
    func tilde(_ path: String, home: URL) -> String {
        let root = home.standardizedFileURL.path
        let value = path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : path
        if value == root { return "~" }
        return value.hasPrefix(root + "/") ? "~" + value.dropFirst(root.count) : value
    }

    func localDetail(_ local: MCPLocalHost, domain: String, label: String, observed: Bool) -> (definition: JSONValue, policy: JSONValue, lines: [String]) {
        let lookup = local.definition(domain: domain, label: label)
        var service = Service(label: label, domain: domain, observed: observed)
        var issues: [DefinitionIssue] = []
        var definition: [String: JSONValue]
        var lines: [String] = []
        switch lookup {
        case .missing:
            definition = ["available": false, "reason": "표준 정의 폴더에서 이 Label의 정의 파일을 찾지 못했습니다(SMAppService 등록 등)."]
            lines.append("정의 파일: 없음")
        case .duplicate:
            definition = ["available": false, "reason": "같은 Label의 정의 파일이 여러 개라 어느 것도 사용하지 않습니다."]
            issues = [DefinitionIssue(kind: .duplicateLabel, path: "", serviceID: domain + "/" + label)]
            lines.append("정의 파일: 같은 Label 중복")
        case let .found(path, plist):
            service.path = path
            let arguments = (plist["ProgramArguments"] as? [Any])?.compactMap { $0 as? String } ?? []
            let executable = (plist["Program"] as? String) ?? arguments.first
            let keepAlive: JSONValue
            switch plist["KeepAlive"] {
            case let value as Bool: keepAlive = .string(value ? "always" : "never")
            case is [String: Any]: keepAlive = "conditional"
            default: keepAlive = .null
            }
            let triggers = ["WatchPaths", "QueueDirectories", "StartOnMount", "Sockets", "MachServices"].filter { plist[$0] != nil }
            var signature: JSONValue = .null
            if let executable, executable.hasPrefix("/") {
                switch local.signature(executable) {
                case .apple: signature = ["kind": "apple"]
                case let .team(team): signature = ["kind": "team", "teamID": .string(ServiceProvenance.displayName(team) ?? "확인 불가")]
                case .adHoc: signature = ["kind": "adHoc"]
                case .unsigned: signature = ["kind": "unsigned"]
                case .invalid: signature = ["kind": "invalid"]
                case .missing: signature = ["kind": "missing"]
                case .denied: signature = ["kind": "denied"]
                case .unknown: signature = ["kind": "unknown"]
                }
            }
            definition = [
                "available": true, "path": .string(tilde(path, home: local.home)),
                "executable": .optional(executable.map { tilde($0, home: local.home) }), "argumentCount": .int(Int64(arguments.count)),
                "runAtLoad": .optional(plist["RunAtLoad"] as? Bool), "keepAlive": keepAlive,
                "startInterval": .optional(plist["StartInterval"] as? Int), "startCalendarInterval": .bool(plist["StartCalendarInterval"] != nil),
                "disabledKey": .optional(plist["Disabled"] as? Bool), "otherTriggers": .array(triggers.map(JSONValue.string)),
                "stdoutLogConfigured": .bool((plist["StandardOutPath"] as? String)?.hasPrefix("/") == true),
                "stderrLogConfigured": .bool((plist["StandardErrorPath"] as? String)?.hasPrefix("/") == true),
                "executableSignature": signature,
            ]
            lines.append("정의 \(tilde(path, home: local.home)) · 실행 \(executable.map { tilde($0, home: local.home) } ?? "없음") · 인자 \(arguments.count)개")
        }
        let denial = ControlPolicy.denial(service, home: local.home, uid: local.uid, issues: issues)
        lines.append("제어 정책: " + (denial?.message ?? "이 Mac의 내 LaunchAgent로 제어 가능(설정의 MCP 제어 허용 필요)"))
        return (.object(definition), ["allowed": .bool(denial == nil), "reason": .optional(denial?.message)], lines)
    }

    // MARK: summarize

    func summarize(_ arguments: [String: JSONValue]) throws -> MCPToolResult {
        let serverName = try Self.string(arguments, "server", maxLength: 256)
        let chosen: [Target] = try serverName.map { [try target(named: $0)] } ?? targets().targets
        let results = observeAll(chosen)
        defer { for case let .success(observation) in results { observation.connection.close() } }
        var lines: [String] = []
        var servers: [JSONValue] = []
        for (target, result) in zip(chosen, results) {
            lines.append(Self.statusLine(target, result))
            guard case let .success(observation) = result else { servers.append(serverStatus(target, result)); continue }
            let summary = attention(observation)
            var status = serverStatus(target, result).object ?? [:]
            status.merge(summary.json) { $1 }
            servers.append(.object(status))
            lines += summary.lines.map { "  " + $0 }
        }
        lines.append("건강 상태(응답·기능 확인)는 판정하지 않습니다.")
        let failed = results.contains { if case .failure = $0 { return true }; return false }
        return MCPToolResult(summary: lines.joined(separator: "\n"), data: ["servers": .array(servers)], isError: serverName != nil && failed)
    }

    func attention(_ observation: Observation) -> (json: [String: JSONValue], lines: [String]) {
        let services = observation.snapshot.services.sorted { $0.serviceID < $1.serviceID }
        let now = observation.snapshot.generatedAt
        var byOrigin: [String: Int64] = Dictionary(uniqueKeysWithValues: ServiceSourceKind.allCases.map { ($0.rawValue, 0) })
        var byState: [String: Int64] = Dictionary(uniqueKeysWithValues: MonitorRunState.allCases.map { ($0.rawValue, 0) })
        for service in services { byOrigin[Self.provenance(service).kind.rawValue, default: 0] += 1; byState[service.state.rawValue, default: 0] += 1 }
        func started(_ service: ServiceSnapshot) -> TimeInterval? {
            guard service.state == .running, let start = service.metrics?.processStart else { return nil }
            return now.timeIntervalSince1970 - TimeInterval(start.seconds)
        }
        let recent = services.filter { (started($0) ?? .infinity) < Self.restartWindow }.sorted { (started($0) ?? 0) < (started($1) ?? 0) }
        var repeated: [ServiceSnapshot] = []
        var checked = 0
        var outOfTime = false
        for service in recent.prefix(Self.restartCandidates) {
            if budgetExhausted { outOfTime = true; break }
            guard let history = try? observation.connection.history(HistoryQuery(domain: service.domain, label: service.label, since: now.addingTimeInterval(-Self.restartWindow), until: now, resolution: .auto, maxPoints: 720)) else { continue }
            checked += 1
            if Set(history.points.compactMap(\.pid)).count >= Self.restartPIDThreshold { repeated.append(service) }
        }
        let groups: [(key: String, title: String, items: [ServiceSnapshot], note: String?)] = [
            ("failed", "실패(마지막 종료 코드 0이 아니거나 시그널)", services.filter { $0.state == .failed }, nil),
            ("repeatedRestarts", "반복 재시작(1시간 내 PID \(Self.restartPIDThreshold)개 이상)", repeated,
             "최근 시작된 \(recent.count)개 중 \(checked)개의 이력을 확인했습니다(최대 \(Self.restartCandidates)개)." + (outOfTime ? " 도구 호출 시간 상한에 걸려 나머지는 확인하지 않았습니다." : "")),
            ("recentlyStarted", "최근 1시간 안에 시작된 프로세스", recent, nil),
            ("unclassified", "출처 미분류", services.filter { Self.provenance($0).kind == .unclassified }, nil),
            ("invalidSignature", "실행 파일 서명 무효", services.filter { Self.provenance($0).evidence.contains(Self.invalidSignatureMarker) }, nil),
            ("unknownState", "상태 미확인(관측 안 됨)", services.filter { $0.state == .unknown }, nil),
        ]
        var json: [String: JSONValue] = [
            "byOrigin": .object(byOrigin.mapValues(JSONValue.int)), "byState": .object(byState.mapValues(JSONValue.int)),
            "definitionWarnings": .int(Int64(observation.snapshot.definitionWarnings)), "emptyDefinitions": .int(Int64(observation.snapshot.emptyDefinitions)),
        ]
        json["attention"] = .array(groups.map { group in
            var value: [String: JSONValue] = ["key": .string(group.key), "title": .string(group.title), "count": .int(Int64(group.items.count)),
                                              "examples": .array(group.items.prefix(Self.exampleLimit).map { .string($0.serviceID) })]
            if let note = group.note { value["note"] = .string(note) }
            return .object(value)
        })
        var lines = ["출처: " + ServiceSourceKind.allCases.map { "\($0.title) \(byOrigin[$0.rawValue] ?? 0)" }.joined(separator: " · ")]
        for group in groups where !group.items.isEmpty {
            lines.append("\(group.title) \(group.items.count)개: " + group.items.prefix(5).map(\.serviceID).joined(separator: ", ") + (group.items.count > 5 ? " …" : ""))
        }
        if observation.snapshot.definitionWarnings > 0 { lines.append("정의 확인 필요 \(observation.snapshot.definitionWarnings)개") }
        return (json, lines)
    }

    // MARK: Local-only tools

    func localTarget(_ arguments: [String: JSONValue], purpose: String) throws -> MCPLocalHost {
        if let name = try Self.string(arguments, "server", maxLength: 256), name != Self.localName {
            _ = try target(named: name)
            throw ArgumentError("원격 Mac(\(String(name.prefix(64))))에서는 \(purpose)을(를) 할 수 없습니다. 원격 서버는 읽기 전용 관측만 제공합니다.")
        }
        guard let local = environment.local else { throw ArgumentError("합성 수집기 모드(--collector-only)에서는 \(purpose)을(를) 하지 않습니다.") }
        return local
    }

    /// The service_id as given, cleaned for a record (no control characters, bounded); nil when absent or not text.
    static func requestedID(_ arguments: [String: JSONValue]) -> String? {
        guard let text = arguments["service_id"]?.string else { return nil }
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        return cleaned.count > 200 ? String(cleaned.prefix(200)) + "…" : cleaned
    }
    /// Records the request before anything else. nil when it was recorded; otherwise the refusal to return (nothing was done).
    func recordRequest(tool: String, what: String, arguments: [String: JSONValue], client: String?) -> MCPToolResult? {
        let raw = Self.requestedID(arguments)
        let parsed = (try? Self.serviceID(arguments)).map { $0.domain + "/" + $0.label }
        do {
            try environment.record(MCPAuditEntry(tool: tool, serviceID: parsed, outcome: .requested,
                                                 text: "\(what) 요청" + (parsed == nil ? " · 대상 \(raw.map { "‘\($0)’" } ?? "없음")" : ""), client: client))
            return nil
        } catch {
            return .failure("MCP 기록을 남길 수 없어 \(what) 요청을 거부했습니다. 아무것도 하지 않았습니다. \((error as? LocalizedError)?.errorDescription ?? "")",
                            code: "record_unavailable", extra: ["changed": false])
        }
    }
    /// Records a refusal; a failed record is mentioned in the result instead of hiding the refusal.
    func refuse(tool: String, serviceID: String?, message: String, code: String, client: String?, extra: [String: JSONValue] = [:]) -> MCPToolResult {
        var result = MCPToolResult.failure(message, code: code, extra: extra)
        do { try environment.record(MCPAuditEntry(tool: tool, serviceID: serviceID, outcome: .denied, text: "거부 · \(message)", client: client)) }
        catch { result.summary += " (거부 기록을 남기지 못했습니다)" }
        return result
    }

    func readLog(_ arguments: [String: JSONValue]) -> MCPToolResult {
        let client = clientName()
        if let refused = recordRequest(tool: "read_log", what: "로그 읽기", arguments: arguments, client: client) { return refused }
        let local: MCPLocalHost, id: (domain: String, label: String), stream: String, maxBytes: Int
        do {
            try Self.unknownArgument("read_log", arguments)
            local = try localTarget(arguments, purpose: "로그 읽기")
            id = try Self.serviceID(arguments)
            guard let value = try Self.string(arguments, "stream", maxLength: 16), value == "stdout" || value == "stderr" else { throw ArgumentError("stream은 stdout 또는 stderr입니다.") }
            stream = value
            maxBytes = try Self.integer(arguments, "max_bytes", range: 1...ServiceLoader.logTailLimit) ?? Self.defaultLogBytes
        } catch {
            let message = (error as? ArgumentError)?.message ?? error.localizedDescription
            return refuse(tool: "read_log", serviceID: nil, message: message, code: "invalid_argument", client: client)
        }
        let serviceID = id.domain + "/" + id.label
        let settings = environment.settings()
        guard settings.settings.allowLogs else {
            return refuse(tool: "read_log", serviceID: serviceID, message: "Launch Board 설정 > MCP에서 ‘MCP 로그 읽기 허용’을 켜야 로그를 읽을 수 있습니다." + (settings.problem.map { " (\($0))" } ?? ""),
                          code: "permission_required", client: client)
        }
        let path: String
        switch local.definition(domain: id.domain, label: id.label) {
        case .missing: return refuse(tool: "read_log", serviceID: serviceID, message: "이 Mac에서 \(serviceID)의 정의 파일을 찾지 못해 로그 위치를 알 수 없습니다.", code: "not_found", client: client)
        case .duplicate: return refuse(tool: "read_log", serviceID: serviceID, message: "같은 Label의 정의 파일이 여러 개라 로그 위치를 확정할 수 없습니다.", code: "duplicate_definition", client: client)
        case let .found(_, plist):
            guard let named = plist[stream == "stdout" ? "StandardOutPath" : "StandardErrorPath"] as? String, named.hasPrefix("/") else {
                return refuse(tool: "read_log", serviceID: serviceID, message: "정의에 \(stream) 로그 파일이 지정되어 있지 않습니다.", code: "no_log", client: client)
            }
            path = named
        }
        let text: String
        do { text = try local.logTail(path, maxBytes: maxBytes) }
        catch { return refuse(tool: "read_log", serviceID: serviceID, message: (error as? LocalizedError)?.errorDescription ?? "로그를 읽지 못했습니다.", code: "log_unreadable", client: client) }
        var summary = "\(serviceID) \(stream) 로그 마지막 \(text.utf8.count)바이트(요청 최대 \(maxBytes)):\n" + (text.isEmpty ? "(비어 있음)" : text)
        do { try environment.record(MCPAuditEntry(tool: "read_log", serviceID: serviceID, outcome: .logRead, text: "\(stream) 로그 마지막 \(text.utf8.count)바이트를 읽음", client: client)) }
        catch { summary = "(읽기 결과 기록을 남기지 못했습니다)\n" + summary }
        return MCPToolResult(summary: summary, data: ["serviceID": .string(serviceID), "stream": .string(stream), "bytes": .int(Int64(text.utf8.count)),
                                                       "maxBytes": .int(Int64(maxBytes)), "text": .string(text)])
    }

    func control(_ action: ServiceAction, _ arguments: [String: JSONValue]) -> MCPToolResult {
        let tool = "\(Self.actionName(action))_service"
        let client = clientName()
        // 1. The request is recorded before anything else; without a record nothing runs.
        if let refused = recordRequest(tool: tool, what: action.rawValue, arguments: arguments, client: client) { return refused }
        let local: MCPLocalHost, id: (domain: String, label: String)
        do {
            try Self.unknownArgument(tool, arguments)
            local = try localTarget(arguments, purpose: "서비스 제어")
            id = try Self.serviceID(arguments)
        } catch {
            let message = (error as? ArgumentError)?.message ?? error.localizedDescription
            return refuse(tool: tool, serviceID: nil, message: "\(action.rawValue) 요청을 거부했습니다. 아무것도 바꾸지 않았습니다. \(message)", code: "invalid_argument", client: client,
                          extra: ["changed": false])
        }
        let serviceID = id.domain + "/" + id.label
        let settings = environment.settings()
        guard settings.settings.allowControl else {
            return refuse(tool: tool, serviceID: serviceID, message: "Launch Board 설정 > MCP에서 ‘MCP 제어 허용’을 켜야 서비스를 제어할 수 있습니다. 아무것도 바꾸지 않았습니다." + (settings.problem.map { " (\($0))" } ?? ""),
                          code: "permission_required", client: client, extra: ["serviceID": .string(serviceID), "changed": false])
        }
        func shown(_ commands: [[String]]) -> String { commands.map { (["launchctl"] + $0).map { tilde($0, home: local.home) }.joined(separator: " ") }.joined(separator: "; ") }
        // 2. Immediately before the first launchctl call the command is recorded; if that write fails the command is not sent.
        let report = ServiceControlFlow.run(action, serviceID: serviceID, home: local.home, uid: local.uid,
                                            load: { try local.load() }, control: { try local.control($0, $1) }, pause: { local.pause($0) },
                                            beforeCommand: { [environment] _, commands in
            do { try environment.record(MCPAuditEntry(tool: tool, serviceID: serviceID, outcome: .commandSent, text: "\(action.rawValue) 명령 전달 · \(shown(commands))", client: client)) }
            catch { throw BoardError.message(Self.recordRefusal + " \((error as? LocalizedError)?.errorDescription ?? "")") }
        })
        let commands: JSONValue = .array(report.commands.map { .array((["launchctl"] + $0).map { .string(tilde($0, home: local.home)) }) })
        func state(_ service: Service?) -> JSONValue {
            guard let service else { return ["present": false] }
            return ["present": true, "state": .string(MonitorRunState(service.state).rawValue), "stateSummary": .string(service.stateSummary), "pid": .optional(service.runtime?.pid)]
        }
        var data: [String: JSONValue] = ["action": .string(Self.actionName(action)), "serviceID": .string(serviceID), "before": state(report.before), "health": "unknown"]
        if let denial = report.denial {
            data["changed"] = false
            return refuse(tool: tool, serviceID: serviceID, message: "\(action.rawValue) 요청을 거부했습니다. 아무것도 바꾸지 않았습니다. \(denial)",
                          code: denial.hasPrefix(Self.recordRefusal) ? "record_unavailable" : "denied", client: client, extra: data)
        }
        data["commands"] = commands
        // 3. Results: the change already happened, so a failed result record is reported, not hidden.
        var recordProblem: String?
        func recordResult(_ outcome: MCPAuditEntry.Outcome, _ text: String) {
            do { try environment.record(MCPAuditEntry(tool: tool, serviceID: serviceID, outcome: outcome, text: text, client: client)) }
            catch { recordProblem = "결과 기록을 남기지 못했습니다: \((error as? LocalizedError)?.errorDescription ?? "")"; data["recordError"] = .string(recordProblem!) }
        }
        if let error = report.commandError {
            recordResult(.commandFailed, "\(action.rawValue) 명령 실패 — \(error)")
            data["changed"] = "unknown"
            var result = MCPToolResult.failure("\(action.rawValue) 명령이 실패했습니다. \(error) 일부 명령이 이미 적용됐을 수 있으니 get_service로 현재 상태를 확인하세요.", code: "command_failed", extra: data)
            if let recordProblem { result.summary += "\n주의: \(recordProblem)" }
            return result
        }
        data["changed"] = true
        data["after"] = state(report.after)
        data["confirmed"] = .bool(report.confirmed)
        let resultText: String
        if let error = report.followUpError {
            data["followUpError"] = .string(error)
            resultText = "\(action.rawValue) 명령은 전달됐지만 이후 상태를 조회하지 못했습니다. \(error)"
            recordResult(.unconfirmed, "\(action.rawValue) 후 상태 조회 실패")
        } else {
            let after = report.after?.stateSummary ?? "목록에 없음"
            resultText = report.confirmed ? "\(action.rawValue) 후 목표 실행 상태를 확인했습니다(현재 \(after)). 서비스 건강 상태는 별도 확인이 필요합니다."
                : "\(action.rawValue) 명령은 전달됐지만 목표 실행 상태를 확인하지 못했습니다(현재 \(after)). 상태와 로그를 확인하세요."
            recordResult(report.confirmed ? .confirmed : .unconfirmed, "\(action.rawValue) 후 \(after)")
        }
        return MCPToolResult(summary: "\(serviceID): \(resultText)\n전달한 명령: \(shown(report.commands))" + (recordProblem.map { "\n주의: \($0)" } ?? ""), data: .object(data))
    }
    static func actionName(_ action: ServiceAction) -> String {
        switch action { case .start: "start"; case .restart: "restart"; case .stop: "stop" }
    }
}

/// The shared deadline of one read tool call. Connections registered with `watch` are closed when it passes, which wakes
/// any request still waiting on them; later requests see no time left and are not sent.
final class CallBudget: @unchecked Sendable {
    let end: Date
    private let lock = NSLock()
    private var isExpired = false
    private var watched: [MonitorConnection] = []
    init(seconds: TimeInterval) {
        end = Date().addingTimeInterval(seconds)
        DispatchQueue.global().asyncAfter(deadline: .now() + max(seconds, 0)) { [weak self] in self?.expire() }
    }
    var remaining: TimeInterval { end.timeIntervalSinceNow }
    var expired: Bool { lock.lock(); defer { lock.unlock() }; return isExpired || remaining <= 0 }
    func watch(_ connection: MonitorConnection) {
        lock.lock()
        if isExpired { lock.unlock(); connection.close(); return }
        watched.append(connection); lock.unlock()
    }
    func expire() {
        lock.lock(); isExpired = true; let list = watched; watched = []; lock.unlock()
        for connection in list { connection.close() }
    }
    /// The call returned; its connections are already closed by the tool.
    func finish() { lock.lock(); watched = []; lock.unlock() }
}
