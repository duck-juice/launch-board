import Foundation
import Darwin
import LaunchBoardCore

// launchboard: read-only CLI over the same collector protocol as the GUI.
// It never runs launchctl discovery itself; local data comes from the collector socket, remote data from a configured SSH server.
// Exception: `mcp` may control the user's own LaunchAgents and read their logs, only when the app's MCP settings allow it.

signal(SIGPIPE, SIG_IGN)

let usage = """
usage:
  launchboard --version
  launchboard list [--server NAME] [--sort cpu|cpu1m|rss|label] [--asc] [--json]
  launchboard inspect SERVICE [--server NAME] [--json]          SERVICE = domain/label or a unique label
  launchboard metrics SERVICE [--since 1h] [--resolution auto|raw|minute] [--max N] [--server NAME] [--json]
  launchboard doctor [--server NAME] [--json]
  launchboard collector status|paths [--json]
  launchboard servers list | add NAME --host HOST [--user U] [--port P] [--remote-command PATH] | pin NAME [--yes] | remove NAME
  launchboard bridge                                            stdio protocol for SSH (stdout carries protocol JSON only)
  launchboard mcp [--collector-only]                            stdio MCP server for AI agents (stdout carries MCP JSON-RPC only)
common: --root DIR (collector data root; default ~/Library/Application Support/LaunchBoard)
"""

struct Failure: Error { let message: String; let code: Int32 }
func fail(_ message: String, code: Int32 = 1) -> Failure { Failure(message: message, code: code) }
func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? String(describing: error) }

struct Options {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var switches: Set<String> = []
    static let valued: Set<String> = ["--server", "--sort", "--since", "--resolution", "--max", "--root", "--host", "--user", "--port", "--remote-command"]
    init(_ arguments: ArraySlice<String>) throws {
        var rest = arguments
        while let argument = rest.popFirst() {
            if Self.valued.contains(argument) {
                guard let value = rest.popFirst() else { throw fail("\(argument)에 값이 필요합니다.", code: 2) }
                flags[argument] = value
            } else if argument.hasPrefix("--") { switches.insert(argument) } else { positional.append(argument) }
        }
    }
    var json: Bool { switches.contains("--json") }
}

func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = MonitorJSON.encoder()
    encoder.outputFormatting.insert(.prettyPrinted)
    FileHandle.standardOutput.write(try encoder.encode(value)); print()
}

func collectorPaths(_ options: Options) throws -> CollectorPaths {
    if let root = options.flags["--root"] {
        guard root.hasPrefix("/") else { throw fail("--root에는 절대 경로가 필요합니다.", code: 2) }
        return CollectorPaths(root: URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL)
    }
    return try CollectorPaths.standard()
}

func descriptor(_ options: Options, paths: CollectorPaths) throws -> ServerDescriptor {
    guard let name = options.flags["--server"] else { return .local() }
    let servers = try ServerConfigStore(url: paths.serversFile).load()
    guard let found = servers.first(where: { $0.name == name }) else { throw fail("설정된 서버 '\(name)'이(가) 없습니다. 'launchboard servers list'로 확인하세요.", code: 2) }
    // An SSH server must be pinned first; without a pin a changed host could answer as this server.
    if case .ssh = found.transport, !found.isPinned { throw fail("'\(name)' 서버 신원이 고정되지 않았습니다. 'launchboard servers pin \(name)'으로 확인 후 고정하세요.", code: 2) }
    return found
}

func connect(_ options: Options) throws -> MonitorConnection {
    let paths = try collectorPaths(options)
    do { return try MonitorConnection.open(try descriptor(options, paths: paths), paths: paths) }
    catch let error as Failure { throw error }
    catch { throw fail(describe(error), code: 3) }
}

func format(_ value: Double?, digits: Int = 1) -> String { value.map { String(format: "%.\(digits)f", $0) } ?? "—" }
func megabytes(_ bytes: UInt64?) -> String { bytes.map { String(format: "%.1f", Double($0) / 1_048_576) } ?? "—" }
func pad(_ text: String, _ width: Int) -> String { text.count >= width ? text : text + String(repeating: " ", count: width - text.count) }

func resolve(_ name: String, in snapshot: MonitorSnapshot) throws -> ServiceSnapshot {
    if let exact = snapshot.services.first(where: { $0.serviceID == name }) { return exact }
    let matches = snapshot.services.filter { $0.label == name }
    guard matches.count == 1 else { throw fail(matches.isEmpty ? "서비스 '\(name)'을(를) 찾지 못했습니다." : "같은 Label이 여러 도메인에 있습니다. domain/label로 지정하세요.", code: 2) }
    return matches[0]
}

func duration(_ text: String) throws -> TimeInterval {
    let units: [Character: TimeInterval] = ["s": 1, "m": 60, "h": 3_600, "d": 86_400]
    guard let unit = text.last, let scale = units[unit], let number = Double(text.dropLast()), number.isFinite, number > 0 else { throw fail("--since 형식 예: 30m, 6h, 7d", code: 2) }
    return number * scale
}

/// Judged on the server clock (generatedAt vs observedAt); the local clock is never compared with remote timestamps.
func staleness(_ snapshot: MonitorSnapshot, interval: TimeInterval) -> String {
    if snapshot.isStale(sampleInterval: interval) {
        return "주의: 최신 관측이 아닙니다(상태 \(snapshot.collection.state.rawValue)\(snapshot.collection.lastError.map { " · " + $0 } ?? ""))."
    }
    return ""
}

func list(_ options: Options) throws {
    let connection = try connect(options); defer { connection.close() }
    let snapshot = try connection.snapshot()
    let ascending = options.switches.contains("--asc")
    let key = options.flags["--sort"] ?? "cpu1m"
    let rows: [ServiceSnapshot]
    switch key {
    case "cpu": rows = MetricMath.sorted(snapshot.services, ascending: ascending, value: { $0.metrics?.cpuPercent }, tieBreak: \.serviceID)
    case "cpu1m": rows = MetricMath.sorted(snapshot.services, ascending: ascending, value: { $0.metrics?.cpuAverage1m }, tieBreak: \.serviceID)
    case "rss": rows = MetricMath.sorted(snapshot.services, ascending: ascending, value: { $0.metrics?.rssBytes.map { Double($0) } }, tieBreak: \.serviceID)
    case "label": rows = snapshot.services.sorted { $0.serviceID < $1.serviceID }
    default: throw fail("--sort 값은 cpu, cpu1m, rss, label 중 하나입니다.", code: 2)
    }
    if options.json { return try printJSON(snapshot) }
    print("서버 \(connection.descriptor.name) · \(connection.hello.server.hostName) · \(snapshot.serverID) · 관측 \(snapshot.observationAge.map { String(format: "%.1f초 전(서버 시계)", $0) } ?? "없음")")
    let warning = staleness(snapshot, interval: connection.hello.collector.sampleIntervalSeconds); if !warning.isEmpty { print(warning) }
    print("CPU: 1코어=100%, 대표 PID만(자식 미포함) · —=미확인")
    print(pad("STATE", 10) + pad("CPU%", 8) + pad("CPU1m%", 8) + pad("RSS MB", 9) + pad("PID", 8) + pad("TCP LISTEN", 16) + "SERVICE")
    for row in rows {
        print(pad(row.state.rawValue, 10) + pad(format(row.metrics?.cpuPercent), 8) + pad(format(row.metrics?.cpuAverage1m), 8)
              + pad(megabytes(row.metrics?.rssBytes), 9) + pad(row.pid.map(String.init) ?? "—", 8)
              + pad(row.tcpListeners.map { Set($0.map(\.port)).sorted().map(String.init).joined(separator: ",") }.map { $0.isEmpty ? "none observed" : $0 } ?? "—", 16) + row.serviceID)
    }
}

func inspect(_ options: Options) throws {
    guard let name = options.positional.first else { throw fail("서비스를 지정하세요.", code: 2) }
    let connection = try connect(options); defer { connection.close() }
    let snapshot = try connection.snapshot()
    let service = try resolve(name, in: snapshot)
    if options.json { return try printJSON(service) }
    print("서비스 \(service.serviceID) · 서버 \(connection.descriptor.name)")
    print("상태 \(service.state.rawValue) · 관측 \(service.observed ? "예" : "아니오") · PID \(service.pid.map(String.init) ?? "—") · 마지막 종료 \(service.lastExitStatus.map(String.init) ?? "—")")
    print("예약 \(service.scheduled ? "예" : "아니오") · 정의 파일 \(service.hasDefinition ? "있음" : "없음")")
    print("TCP LISTEN (대표 PID): " + (service.tcpListeners.map { $0.isEmpty ? "현재 권한으로 관측 없음" : $0.map(\.display).joined(separator: ", ") } ?? "미확인"))
    if let metrics = service.metrics {
        print("CPU \(format(metrics.cpuPercent))% (\(metrics.cpuQuality.rawValue), 구간 \(format(metrics.intervalSeconds))s) · 1분 평균 \(format(metrics.cpuAverage1m))% · 1분 최대 \(format(metrics.cpuMax1m))% · 측정 \(format(metrics.cpuCoverage1mSeconds, digits: 0))s")
        print("RSS \(megabytes(metrics.rssBytes)) MB · 프로세스 시작 \(metrics.processStart?.description ?? "—")")
    } else { print("지표 없음(실행 중이 아니거나 측정 전)") }
    let warning = staleness(snapshot, interval: connection.hello.collector.sampleIntervalSeconds); if !warning.isEmpty { print(warning) }
}

func metrics(_ options: Options) throws {
    guard let name = options.positional.first else { throw fail("서비스를 지정하세요.", code: 2) }
    let span = try duration(options.flags["--since"] ?? "1h")
    guard let resolution = HistoryResolution(rawValue: options.flags["--resolution"] ?? "auto") else { throw fail("--resolution 값은 auto, raw, minute 중 하나입니다.", code: 2) }
    let maxPoints = try options.flags["--max"].map { value -> Int in guard let number = Int(value), number > 0 else { throw fail("--max는 양의 정수입니다.", code: 2) }; return number }
    let connection = try connect(options); defer { connection.close() }
    let snapshot = try connection.snapshot()
    let service = try resolve(name, in: snapshot)
    // The window is anchored on the server clock (generatedAt), so client/server clock skew does not shift or empty it.
    let serverNow = snapshot.generatedAt
    let history = try connection.history(HistoryQuery(domain: service.domain, label: service.label, since: serverNow.addingTimeInterval(-span), until: serverNow,
                                                      resolution: resolution, maxPoints: maxPoints))
    if options.json { return try printJSON(history) }
    print("\(service.serviceID) · \(history.resolution.rawValue) · 점 \(history.points.count)\(history.truncated ? " (최근 것만, 잘림)" : "") · 가중 평균 CPU \(format(MetricMath.weightedCPUAverage(history.points)))%")
    for point in history.points {
        print(pad(point.end.formatted(date: .numeric, time: .standard), 24) + pad(format(point.cpuPercent), 8) + pad(format(point.cpuMaxPercent), 8) + pad(megabytes(point.rssBytes), 9)
              + (point.quality.map { $0 == .valid ? "" : $0.rawValue } ?? "표본 \(point.validCPUSamples)/\(point.samples)"))
    }
}

struct Check: Encodable { let name: String; let ok: Bool; let detail: String }

func doctor(_ options: Options) throws -> Int32 {
    let paths = try collectorPaths(options)
    var checks: [Check] = []
    let target = try descriptor(options, paths: paths)
    if case .local = target.transport {
        let socketState: String
        switch SafePath.inspectSocket(paths.socket) {
        case .missing: socketState = "없음"
        case .ownedSocket: socketState = "현재 사용자 소유 소켓"
        case let .other(reason): socketState = reason
        }
        checks.append(Check(name: "socket", ok: SafePath.inspectSocket(paths.socket) == .ownedSocket, detail: "\(paths.socket.path) · \(socketState)"))
        let idState: String
        do { idState = try ServerIDFile.load(paths.serverIDFile).map { "서버 ID \($0)" } ?? "아직 없음(수집기 첫 실행 전)" } catch { idState = describe(error) }
        checks.append(Check(name: "serverID", ok: !idState.hasPrefix("서버 ID 파일"), detail: idState))
    }
    do {
        let connection = try MonitorConnection.open(target, paths: paths)
        defer { connection.close() }
        let hello = connection.hello
        checks.append(Check(name: "collector", ok: true, detail: "세션 \(hello.collector.sessionID) · 버전 \(hello.collector.version) · 프로토콜 \(hello.protocolVersion) · 간격 \(hello.collector.sampleIntervalSeconds)s"))
        checks.append(Check(name: "launchdSession", ok: hello.server.launchdSession == "Aqua", detail: hello.server.launchdSession ?? "확인 불가"))
        let snapshot = try connection.snapshot()
        checks.append(Check(name: "collection", ok: !snapshot.isStale(sampleInterval: hello.collector.sampleIntervalSeconds),
                            detail: "\(snapshot.collection.state.rawValue) · 연속 실패 \(snapshot.collection.consecutiveFailures)\(snapshot.collection.lastError.map { " · " + $0 } ?? "")"))
        checks.append(Check(name: "store", ok: snapshot.store.available, detail: snapshot.store.lastError ?? "원본 \(Int(snapshot.store.rawRetentionSeconds / 3_600))시간 · 1분 집계 \(Int(snapshot.store.aggregateRetentionSeconds / 86_400))일"))
    } catch {
        checks.append(Check(name: "collector", ok: false, detail: describe(error)))
    }
    if options.json { try printJSON(checks) } else { for check in checks { print("\(check.ok ? "OK  " : "FAIL") \(check.name): \(check.detail)") } }
    return checks.allSatisfy(\.ok) ? 0 : 1
}

func collector(_ options: Options) throws -> Int32 {
    let paths = try collectorPaths(options)
    switch options.positional.first {
    case "paths":
        let values = ["root": paths.root.path, "socket": paths.socket.path, "lock": paths.lock.path, "database": paths.database.path, "serverID": paths.serverIDFile.path, "servers": paths.serversFile.path]
        if options.json { try printJSON(values) } else { for key in values.keys.sorted() { print("\(key): \(values[key]!)") } }
        return 0
    case "status", nil:
        switch CollectorProbe.probe(paths: paths) {
        case let .running(hello):
            if options.json { try printJSON(hello) } else { print("실행 중 · 서버 \(hello.server.serverID) · 세션 \(hello.collector.sessionID) · 시작 \(hello.collector.startedAt.formatted())") }
            return 0
        case let .unreachable(reason):
            if options.json { try printJSON(["state": "unreachable", "reason": reason]) } else { print("연결할 수 없음 · \(reason)") }
            return 3
        }
    default: throw fail("collector 하위 명령은 status, paths입니다.", code: 2)
    }
}

func servers(_ options: Options) throws -> Int32 {
    let paths = try collectorPaths(options)
    let store = ServerConfigStore(url: paths.serversFile)
    // Every mutation writes against this baseline; a change made meanwhile by the app or another command fails as a conflict, not a lost update.
    let baseline = try store.loadSnapshot()
    var list = baseline.servers
    let name = options.positional.dropFirst().first
    switch options.positional.first {
    case "list", nil:
        if options.json { try printJSON(list); return 0 }
        if list.isEmpty { print("설정된 원격 서버 없음(로컬은 기본)") }
        for server in list {
            if case let .ssh(config) = server.transport {
                print("\(server.name) · ssh \(config.user.map { $0 + "@" } ?? "")\(config.host)\(config.port.map { ":\($0)" } ?? "") · \(server.pinnedServerID.map { "고정 \($0)" } ?? "미고정")")
            }
        }
        return 0
    case "add":
        guard let name, let host = options.flags["--host"] else { throw fail("servers add NAME --host HOST", code: 2) }
        guard !list.contains(where: { $0.name == name }) else { throw fail("같은 이름의 서버가 있습니다.", code: 2) }
        let port = try options.flags["--port"].map { value -> Int in guard let number = Int(value) else { throw fail("--port는 정수입니다.", code: 2) }; return number }
        let command = options.flags["--remote-command"].map { [$0, "bridge"] } ?? CollectorPaths.defaultRemoteCommand
        let config = SSHTransportConfig(host: host, user: options.flags["--user"], port: port, remoteCommand: command)
        _ = try config.sshArguments()   // validate before saving
        list.append(ServerDescriptor(name: name, transport: .ssh(config)))
        try store.save(list, expected: baseline)
        print("추가됨: \(name). 'launchboard servers pin \(name)'으로 서버 신원을 확인·고정하세요.")
        return 0
    case "pin":
        guard let name, let index = list.firstIndex(where: { $0.name == name }) else { throw fail("서버 이름을 확인하세요.", code: 2) }
        var unpinned = list[index]
        unpinned.pinnedServerID = nil; unpinned.pinnedUserName = nil; unpinned.pinnedUID = nil; unpinned.pinnedDomain = nil
        let connection: MonitorConnection
        do { connection = try MonitorConnection.open(unpinned, paths: paths) } catch { throw fail(describe(error), code: 3) }
        let hello = connection.hello; connection.close()
        print("서버 ID \(hello.server.serverID) · 호스트 \(hello.server.hostName) · 계정 \(hello.server.userName)(\(hello.server.uid)) · \(hello.server.domain) · launchd \(hello.server.launchdSession ?? "확인 불가")")
        if let previous = list[index].pinnedServerID, previous != hello.server.serverID { print("주의: 기존 고정값 \(previous)과 다릅니다.") }
        guard options.switches.contains("--yes") else { print("이 신원이 맞으면 --yes를 붙여 다시 실행하세요. 저장하지 않았습니다."); return 1 }
        list[index] = list[index].pinned(to: hello)
        try store.save(list, expected: baseline)
        print("고정됨.")
        return 0
    case "remove":
        guard let name, list.contains(where: { $0.name == name }) else { throw fail("서버 이름을 확인하세요.", code: 2) }
        try store.save(list.filter { $0.name != name }, expected: baseline)
        print("제거됨: \(name) (원격 서버에는 아무 변경도 하지 않음)")
        return 0
    default: throw fail("servers 하위 명령은 list, add, pin, remove입니다.", code: 2)
    }
}

var arguments = CommandLine.arguments.dropFirst()
let command = arguments.popFirst()
do {
    let options = try Options(arguments)
    switch command {
    case "list": try list(options)
    case "inspect": try inspect(options)
    case "metrics": try metrics(options)
    case "doctor": exit(try doctor(options))
    case "collector": exit(try collector(options))
    case "servers": exit(try servers(options))
    case "bridge":
        // stdout is reserved for protocol frames; diagnostics only on stderr.
        exit(MonitorBridge.run(paths: try collectorPaths(options)))
    case "mcp":
        // stdout is reserved for MCP messages; diagnostics only on stderr. --collector-only reads collector data only
        // (no definition files, logs or control), for synthetic collector roots.
        let paths = try collectorPaths(options)
        let tools = LaunchBoardTools(environment: .live(paths: paths, collectorOnly: options.switches.contains("--collector-only")))
        let server = MCPServer(tools: tools)
        tools.clientName = { server.clientName }
        exit(MCPStdio.run(server: server))
    case "--version", "version": print("launchboard \(CollectorAgent.version)")
    case "--help", "-h", "help": print(usage)
    default: FileHandle.standardError.write(Data(usage.utf8)); exit(2)
    }
} catch let failure as Failure {
    FileHandle.standardError.write(Data(("launchboard: " + failure.message + "\n").utf8)); exit(failure.code)
} catch {
    FileHandle.standardError.write(Data(("launchboard: " + describe(error) + "\n").utf8)); exit(1)
}
