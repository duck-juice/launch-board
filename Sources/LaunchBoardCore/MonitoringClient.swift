import Foundation

public enum MonitorClientError: LocalizedError, Equatable {
    case collectorUnavailable(String)
    case identityMismatch(expected: ServerID, actual: ServerID)
    case versionMismatch(server: Int, client: Int)
    case remote(MonitorErrorCode, String)
    case transport(String)
    case timeout
    case protocolViolation(String)
    case configuration(String)
    case sessionChanged(expected: CollectorSessionID, actual: CollectorSessionID)
    case missingCapability(String)
    public var kind: MonitorFailureKind {
        switch self {
        case .collectorUnavailable, .transport: return .unavailable
        case .identityMismatch: return .identityMismatch
        case .versionMismatch, .missingCapability: return .versionMismatch
        case .sessionChanged: return .sessionChanged
        case .timeout: return .timeout
        case .protocolViolation: return .protocolError
        case .configuration: return .configuration
        case let .remote(code, _):
            switch code {
            case .versionMismatch: return .versionMismatch
            case .collectorUnavailable: return .unavailable
            case .timeout: return .timeout
            default: return .remote
            }
        }
    }
    public var errorDescription: String? {
        switch self {
        case let .collectorUnavailable(text): return text
        case let .identityMismatch(expected, actual): return "서버 신원이 고정값과 다릅니다(기대 \(expected), 응답 \(actual)). 서버 재설치나 다른 호스트 연결일 수 있어 연결을 거부했습니다."
        case let .versionMismatch(server, client): return "프로토콜 버전이 맞지 않습니다(서버 \(server), 클라이언트 \(client))."
        case let .remote(code, text):
            if code == .collectorUnavailable { return "원격 수집기에 연결할 수 없습니다. 대상 Mac에서 로그인과 수집기 실행 상태를 확인하세요. \(text)" }
            return "\(text) [\(code.rawValue)]"
        case let .transport(text): return text
        case .timeout: return "응답 시간이 초과되었습니다. 마지막 관측은 최신 상태가 아닐 수 있습니다."
        case let .protocolViolation(text): return "프로토콜 오류: \(text)"
        case let .configuration(text): return "연결 설정 오류: \(text)"
        case .sessionChanged: return "수집기가 다시 시작되었습니다. 다시 연결해 신원을 확인하세요."
        case let .missingCapability(name): return "서버가 필요한 기능(\(name))을 제공하지 않거나 읽기 전용이 아닙니다."
        }
    }
}

/// Coarse failure class for per-server status in UI/CLI.
public enum MonitorFailureKind: String, Sendable { case unavailable, identityMismatch, versionMismatch, sessionChanged, timeout, protocolError, configuration, remote }

/// Blocking client for read-only service observation and optional group edits. Call off the main actor.
public protocol MonitorClient: AnyObject, Sendable {
    func hello() throws -> MonitorHello
    func snapshot() throws -> MonitorSnapshot
    func history(_ query: HistoryQuery) throws -> MetricHistory
    func groups() throws -> GroupSnapshot
    func editGroups(_ mutation: GroupMutation) throws -> GroupSnapshot
    func close()
}
public extension MonitorClient {
    func groups() throws -> GroupSnapshot { throw MonitorClientError.missingCapability("groups.read") }
    func editGroups(_ mutation: GroupMutation) throws -> GroupSnapshot { throw MonitorClientError.missingCapability("groups.edit") }
}

public enum ServerTransport: Codable, Sendable, Hashable {
    case local
    case ssh(SSHTransportConfig)
}

/// A configured server. `id` is the local config entry; `pinnedServerID` is the collector identity accepted by the person.
public struct ServerDescriptor: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var transport: ServerTransport
    /// Accepted identity. Each non-nil pin must match the hello; nil means "not pinned yet".
    public var pinnedServerID: ServerID?
    public var pinnedUserName: String?
    public var pinnedUID: UInt32?
    public var pinnedDomain: String?
    public init(id: UUID = UUID(), name: String, transport: ServerTransport, pinnedServerID: ServerID? = nil, pinnedUserName: String? = nil, pinnedUID: UInt32? = nil, pinnedDomain: String? = nil) {
        self.id = id; self.name = name; self.transport = transport; self.pinnedServerID = pinnedServerID
        self.pinnedUserName = pinnedUserName; self.pinnedUID = pinnedUID; self.pinnedDomain = pinnedDomain
    }
    /// Copy pinned to the identity in `hello`. Call only after the person confirmed that identity.
    public func pinned(to hello: MonitorHello) -> ServerDescriptor {
        var copy = self
        copy.pinnedServerID = hello.server.serverID; copy.pinnedUserName = hello.server.userName
        copy.pinnedUID = hello.server.uid; copy.pinnedDomain = hello.server.domain
        return copy
    }
    public var isPinned: Bool { pinnedServerID != nil }
    public static func local(name: String = "이 Mac") -> ServerDescriptor { ServerDescriptor(name: name, transport: .local) }
}

/// The servers file as one reader saw it: the decoded list and the exact bytes it came from (nil when the file did not exist).
/// A writer passes the snapshot its edit is based on, so a change made in between by the app or the CLI is detected instead of overwritten.
public struct ServerConfigSnapshot: Sendable, Equatable {
    public let servers: [ServerDescriptor]
    public let contents: Data?
    public static let missing = ServerConfigSnapshot(servers: [], contents: nil)
}

public enum ServerConfigError: LocalizedError, Equatable {
    /// The file changed after the writer read it. Nothing was written.
    case conflict
    /// Another writer held the lock for longer than the timeout. Nothing was written.
    case busy
    public var errorDescription: String? {
        switch self {
        case .conflict: return "서버 설정이 다른 곳(앱 또는 다른 launchboard 명령)에서 바뀌어 저장하지 않았습니다. 최신 목록을 확인한 뒤 다시 시도하세요."
        case .busy: return "다른 곳에서 서버 설정을 저장하는 중이라 저장하지 않았습니다. 잠시 후 다시 시도하세요."
        }
    }
}

/// JSON list of configured servers (default `CollectorPaths.serversFile`). Contains host aliases only, never keys or passwords.
/// Shared by the app and the CLI: every write takes `lockURL` and is compared with the writer's snapshot first, so a stale writer fails with
/// `ServerConfigError.conflict` and the file stays as the other writer left it. A file that cannot be read is reported, never replaced.
public struct ServerConfigStore: Sendable {
    public static let maxBytes = 1_048_576
    public static let defaultLockTimeout: TimeInterval = 2
    public static let maxLockTimeout: TimeInterval = 10
    public let url: URL
    /// Upper bound on waiting for another writer, clamped to 0...`maxLockTimeout`; the lock is polled without blocking.
    public let lockTimeout: TimeInterval
    public init(url: URL, lockTimeout: TimeInterval = ServerConfigStore.defaultLockTimeout) {
        self.url = url
        self.lockTimeout = lockTimeout.isFinite ? min(max(lockTimeout, 0), Self.maxLockTimeout) : Self.defaultLockTimeout
    }
    public var lockURL: URL { url.appendingPathExtension("lock") }
    public func load() throws -> [ServerDescriptor] { try loadSnapshot().servers }
    public func loadSnapshot() throws -> ServerConfigSnapshot {
        // O_NONBLOCK: a FIFO planted at this path must not block before the type check. O_NOFOLLOW refuses a symlink.
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return .missing }
            throw MonitorClientError.configuration("서버 설정 파일을 열지 못했습니다(일반 파일이 아니거나 심볼릭 링크).")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw MonitorClientError.configuration("서버 설정 파일이 일반 파일이 아닙니다.") }
        guard info.st_size <= Self.maxBytes else { throw MonitorClientError.configuration("서버 설정 파일이 너무 큽니다.") }
        var contents = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; throw MonitorClientError.configuration("서버 설정 파일을 읽지 못했습니다.") }
            if count == 0 { break }
            contents.append(contentsOf: buffer[0..<count])
            guard contents.count <= Self.maxBytes else { throw MonitorClientError.configuration("서버 설정 파일이 너무 큽니다.") }
        }
        do { return ServerConfigSnapshot(servers: try JSONDecoder().decode([ServerDescriptor].self, from: contents), contents: contents) }
        catch { throw MonitorClientError.configuration("서버 설정 파일을 해석하지 못했습니다. 파일을 확인하세요(자동으로 덮어쓰지 않음).") }
    }
    /// Writes `servers` only if the file still matches `expected`; the default creates a new file and refuses to replace an existing one.
    /// Returns the snapshot of what was written, to use as the next baseline.
    @discardableResult
    public func save(_ servers: [ServerDescriptor], expected: ServerConfigSnapshot = .missing) throws -> ServerConfigSnapshot {
        let directory = url.deletingLastPathComponent()
        try SafePath.ensurePrivateDirectory(directory)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let contents = try encoder.encode(servers)
        guard contents.count <= Self.maxBytes else { throw MonitorClientError.configuration("서버 설정이 너무 커서 저장하지 않았습니다.") }
        return try withLock {
            // Re-read under the lock: an unreadable file throws here and is left untouched.
            guard try loadSnapshot().contents == expected.contents else { throw ServerConfigError.conflict }
            try replace(with: contents, in: directory)
            return ServerConfigSnapshot(servers: servers, contents: contents)
        }
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw MonitorClientError.configuration("서버 설정 잠금 파일을 열지 못했습니다(심볼릭 링크 거부).") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw MonitorClientError.configuration("서버 설정 잠금 파일이 일반 파일이 아니거나 소유자가 다릅니다.")
        }
        // Monotonic, so a wall-clock change cannot stretch or skip the wait.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(lockTimeout * 1_000)))
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw MonitorClientError.configuration("서버 설정 잠금을 얻지 못했습니다.") }
            guard ContinuousClock.now < deadline else { throw ServerConfigError.busy }
            usleep(10_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
    /// Fully written, fsynced 0600 temp file renamed over the target, so a reader never sees a partial list.
    private func replace(with contents: Data, in directory: URL) throws {
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(8)).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MonitorClientError.configuration("서버 설정 임시 파일을 만들지 못했습니다.") }
        var published = false
        defer { if !published { unlink(temp.path) } }
        let written = contents.withUnsafeBytes { bytes -> Bool in
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        let synced = fchmod(fd, 0o600) == 0 && fsync(fd) == 0
        close(fd)
        guard written, synced, rename(temp.path, url.path) == 0 else { throw MonitorClientError.configuration("서버 설정 파일을 쓰지 못했습니다.") }
        published = true
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dir >= 0 { _ = fsync(dir); close(dir) }
    }
}

/// An opened, verified connection: protocol range checked, server identity compared with the pin. SSH never falls back to local.
public final class MonitorConnection: @unchecked Sendable {
    public let descriptor: ServerDescriptor
    public let hello: MonitorHello
    private let client: MonitorClient

    public static func open(_ descriptor: ServerDescriptor, paths: CollectorPaths, timeout: TimeInterval = 10) throws -> MonitorConnection {
        let client: MonitorClient
        switch descriptor.transport {
        case .local: client = try LocalCollectorClient(paths: paths, timeout: timeout)
        case let .ssh(config): client = try SSHCollectorClient(config: config, timeout: timeout)
        }
        return try MonitorConnection(descriptor: descriptor, client: client)
    }
    /// Verifies `client` (used by tests and by callers with their own transport).
    public init(descriptor: ServerDescriptor, client: MonitorClient) throws {
        let hello: MonitorHello
        do { hello = try client.hello() } catch { client.close(); throw error }
        do { try Self.verify(hello, descriptor: descriptor) } catch { client.close(); throw error }
        self.descriptor = descriptor; self.hello = hello; self.client = client
    }
    public static let requiredCapabilities = ["snapshot", "history"]
    public static func verify(_ hello: MonitorHello, descriptor: ServerDescriptor) throws {
        guard hello.protocolVersion >= MonitorProtocol.minimumVersion, hello.minimumProtocolVersion <= MonitorProtocol.version else {
            throw MonitorClientError.versionMismatch(server: hello.protocolVersion, client: MonitorProtocol.version)
        }
        guard hello.readOnly else { throw MonitorClientError.missingCapability("readOnly") }
        if let missing = requiredCapabilities.first(where: { !hello.capabilities.contains($0) }) { throw MonitorClientError.missingCapability(missing) }
        if let pinned = descriptor.pinnedServerID, pinned != hello.server.serverID { throw MonitorClientError.identityMismatch(expected: pinned, actual: hello.server.serverID) }
        let accountMismatch = (descriptor.pinnedUserName.map { $0 != hello.server.userName } ?? false) || (descriptor.pinnedUID.map { $0 != hello.server.uid } ?? false)
            || (descriptor.pinnedDomain.map { $0 != hello.server.domain } ?? false)
        if accountMismatch { throw MonitorClientError.identityMismatch(expected: descriptor.pinnedServerID ?? hello.server.serverID, actual: hello.server.serverID) }
        guard hello.collector.sampleIntervalSeconds.isFinite, hello.collector.sampleIntervalSeconds > 0, hello.collector.sampleIntervalSeconds <= 3_600 else {
            throw MonitorClientError.protocolViolation("수집 간격 값이 범위를 벗어났습니다.")
        }
    }
    public func snapshot() throws -> MonitorSnapshot {
        let snapshot = try client.snapshot()
        guard snapshot.serverID == hello.server.serverID else { throw MonitorClientError.identityMismatch(expected: hello.server.serverID, actual: snapshot.serverID) }
        guard snapshot.collectorSessionID == hello.collector.sessionID else { throw MonitorClientError.sessionChanged(expected: hello.collector.sessionID, actual: snapshot.collectorSessionID) }
        try MonitorValidation.check(snapshot)
        return snapshot
    }
    public func history(_ query: HistoryQuery) throws -> MetricHistory {
        let history = try client.history(query)
        guard history.serverID == hello.server.serverID else { throw MonitorClientError.identityMismatch(expected: hello.server.serverID, actual: history.serverID) }
        try MonitorValidation.check(history)
        return history
    }
    public func groups() throws -> GroupSnapshot {
        guard hello.capabilities.contains("groups.read") else { throw MonitorClientError.missingCapability("groups.read") }
        let result = try client.groups()
        try GroupValidation.check(result, serverID: hello.server.serverID, uid: hello.server.uid, sessionID: hello.collector.sessionID)
        return result
    }
    public func editGroups(_ mutation: GroupMutation) throws -> GroupSnapshot {
        guard hello.capabilities.contains("groups.edit") else { throw MonitorClientError.missingCapability("groups.edit") }
        guard let pinned = descriptor.pinnedServerID, pinned == hello.server.serverID,
              descriptor.pinnedUserName == hello.server.userName, descriptor.pinnedUID == hello.server.uid,
              descriptor.pinnedDomain == hello.server.domain, mutation.targetServerID == pinned,
              mutation.targetUserName == hello.server.userName, mutation.targetUID == hello.server.uid,
              mutation.targetDomain == hello.server.domain, mutation.collectorSessionID == hello.collector.sessionID else {
            throw MonitorClientError.configuration("서버 신원을 완전히 확인해야 그룹을 편집할 수 있습니다.")
        }
        let result = try client.editGroups(mutation)
        try GroupValidation.check(result, serverID: pinned, uid: hello.server.uid, sessionID: hello.collector.sessionID)
        return result
    }
    public func close() { client.close() }
}

/// Rejects wire values the UI could not display safely (non-finite, negative, absurd). Unknown stays nil and is allowed.
public enum MonitorValidation {
    /// 1 core = 100; a ceiling far above any real Mac core count.
    public static let maxCPUPercent = 100_000.0
    public static let maxRSSBytes: UInt64 = 1 << 50
    static let int32Range = Int(Int32.min)...Int(Int32.max)
    static func cpu(_ value: Double?) -> Bool { value.map { $0.isFinite && $0 >= 0 && $0 <= maxCPUPercent } ?? true }
    static func seconds(_ value: Double?, max limit: Double = 31_536_000) -> Bool { value.map { $0.isFinite && $0 >= 0 && $0 <= limit } ?? true }
    static func rss(_ value: UInt64?) -> Bool { value.map { $0 <= maxRSSBytes } ?? true }
    static func date(_ value: Date?) -> Bool { value.map { $0.timeIntervalSince1970.isFinite && abs($0.timeIntervalSince1970) < 1e11 } ?? true }
    public static func check(_ snapshot: MonitorSnapshot) throws {
        func bad(_ what: String) -> MonitorClientError { .protocolViolation("\(what) 값이 범위를 벗어났습니다.") }
        guard snapshot.services.count <= 100_000 else { throw MonitorClientError.protocolViolation("서비스 수가 상한을 넘었습니다.") }
        guard date(snapshot.generatedAt), date(snapshot.observedAt), date(snapshot.collection.lastAttemptAt), date(snapshot.collection.lastSuccessAt), date(snapshot.store.lastWriteAt) else { throw bad("시각") }
        guard snapshot.collection.consecutiveFailures >= 0, seconds(snapshot.store.rawRetentionSeconds, max: 1e9), seconds(snapshot.store.aggregateRetentionSeconds, max: 1e9),
              snapshot.store.maxRawRows >= 0, snapshot.store.maxAggregateRows >= 0, (snapshot.store.maxDatabaseBytes ?? 0) >= 0 else { throw bad("상태") }
        for service in snapshot.services {
            guard !service.domain.isEmpty, !service.label.isEmpty, service.domain.utf8.count <= MonitorProtocol.maxFieldLength, service.label.utf8.count <= MonitorProtocol.maxFieldLength else { throw bad("서비스 이름") }
            // Range comparison only: abs(Int.min) would trap.
            guard service.pid.map({ $0 > 0 && $0 <= Int(Int32.max) }) ?? true, service.lastExitStatus.map({ int32Range.contains($0) }) ?? true else { throw bad("PID 또는 종료 코드") }
            if let listeners = service.tcpListeners {
                guard service.observed, service.pid != nil, listeners.count <= 1_024,
                      listeners.allSatisfy({ !$0.address.isEmpty && $0.address.utf8.count <= 128 &&
                          !$0.address.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
                          (1...65_535).contains($0.port) }) else { throw bad("TCP 수신 포트") }
            }
            guard let metrics = service.metrics else { continue }
            guard metrics.pid > 0, date(metrics.sampledAt), cpu(metrics.cpuPercent), cpu(metrics.cpuAverage1m), cpu(metrics.cpuMax1m), seconds(metrics.intervalSeconds),
                  seconds(metrics.cpuCoverage1mSeconds, max: 3_600), rss(metrics.rssBytes), metrics.processStart.map({ $0.microseconds >= 0 && $0.microseconds < 1_000_000 && $0.seconds >= 0 }) ?? true,
                  metrics.cpuQuality == .valid ? (metrics.cpuPercent != nil && (metrics.intervalSeconds ?? 0) > 0) : metrics.cpuPercent == nil else { throw bad("지표") }
        }
    }
    public static func check(_ history: MetricHistory) throws {
        guard history.points.count <= HistoryQuery.maxPointsLimit else { throw MonitorClientError.protocolViolation("이력 점 수가 상한을 넘었습니다.") }
        guard date(history.since), date(history.until), seconds(history.rawRetentionSeconds, max: 1e9), seconds(history.aggregateRetentionSeconds, max: 1e9) else {
            throw MonitorClientError.protocolViolation("이력 범위 값이 올바르지 않습니다.")
        }
        for point in history.points {
            guard date(point.start), date(point.end), point.end >= point.start, cpu(point.cpuPercent), cpu(point.cpuMaxPercent), rss(point.rssBytes), rss(point.rssMaxBytes),
                  point.samples >= 0, point.validCPUSamples >= 0, point.validCPUSamples <= point.samples, point.pid.map({ $0 > 0 }) ?? true else {
                throw MonitorClientError.protocolViolation("이력 값이 범위를 벗어났습니다.")
            }
        }
    }
}
