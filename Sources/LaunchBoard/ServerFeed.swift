import Foundation
import LaunchBoardCore

/// What the board knows about one server's feed. Each server keeps its own state, so one slow or failing Mac never marks
/// another as stale, and the last overall refresh is never used as a remote server's freshness.
enum ServerHealth: Equatable {
    /// First connection or snapshot still in progress.
    case connecting
    /// Snapshot is fresh according to the collector's own sample interval.
    case ok
    /// Connected, but the collector reports a failed collection or its last observation is old.
    case stale(String)
    /// Could not connect or the connection dropped. The last observation, if any, is kept and labelled as such.
    case unreachable(String)
    /// First contact succeeded; the person must confirm this server identity before any snapshot is used.
    case needsTrust(MonitorHello, [TrustConcern])
    /// The collector answered with a different server ID than the one pinned for this entry.
    case identityMismatch(expected: ServerID, actual: ServerID)
    case versionMismatch(server: Int, client: Int)
    case configuration(String)
    /// Local server without a collector: observed by this app only while it runs.
    case localOnly

    var title: String {
        switch self {
        case .connecting: "연결 중…"
        case .ok: "연결됨"
        case .stale: "관측 오래됨"
        case .unreachable: "연결할 수 없음"
        case .needsTrust: "신뢰 확인 필요"
        case .identityMismatch: "서버 신원 불일치"
        case .versionMismatch: "프로토콜 버전 불일치"
        case .configuration: "설정 오류"
        case .localOnly: "로컬 단독 관측"
        }
    }
    var detail: String? {
        switch self {
        case let .stale(text), let .unreachable(text), let .configuration(text): text
        case .needsTrust: "처음 연결한 서버입니다. 신원을 확인하고 신뢰해야 서비스 목록을 표시합니다."
        case let .identityMismatch(expected, actual): "고정한 서버 ID \(expected.description.prefix(8))…와 응답한 ID \(actual.description.prefix(8))…가 다릅니다. 재설치했거나 다른 Mac일 수 있어 자동으로 받아들이지 않습니다."
        case let .versionMismatch(server, client): "서버 프로토콜 \(server), 이 앱 \(client). 양쪽 Launch Board 버전을 맞추세요."
        case .localOnly: "수집기를 사용하지 않습니다. 앱이 실행 중일 때만 이 Mac을 관측하며 부하 이력은 없습니다."
        case .connecting, .ok: nil
        }
    }
    var symbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .connecting: "ellipsis.circle"
        case .stale: "clock.badge.exclamationmark"
        case .unreachable: "bolt.horizontal.circle"
        case .needsTrust: "lock.shield"
        case .identityMismatch, .versionMismatch, .configuration: "exclamationmark.octagon.fill"
        case .localOnly: "desktopcomputer"
        }
    }
    /// Problems the menu bar counts as needing attention.
    var needsAttention: Bool {
        switch self {
        case .ok, .connecting, .localOnly: false
        default: true
        }
    }
    /// Whether rows from the last snapshot may be shown (with their observation time). Never before trust.
    var showsRows: Bool {
        switch self {
        case .needsTrust, .identityMismatch, .versionMismatch, .configuration: false
        default: true
        }
    }
}

/// Freshness of one feed, measured on this Mac's continuous clock (keeps counting through sleep) plus the server's own
/// observedAt → generatedAt age. Neither side's wall clock is compared with the other's, so a clock offset between Macs
/// never makes data look fresh or stale, and the age keeps growing even when no new response arrives.
struct FeedClock: Equatable {
    let received: ContinuousClock.Instant
    /// This Mac's wall clock at receipt; display only.
    let receivedAt: Date
    let serverGeneratedAt: Date
    /// Server-measured age of the last observation when the response was generated; nil before the first observation.
    let ageAtReceipt: TimeInterval?

    init(snapshot: MonitorSnapshot, received: ContinuousClock.Instant = .now, receivedAt: Date = Date()) {
        self.received = received; self.receivedAt = receivedAt; serverGeneratedAt = snapshot.generatedAt
        ageAtReceipt = snapshot.observedAt.map { Self.clampSeconds(snapshot.generatedAt.timeIntervalSince($0)) }
    }
    func elapsed(_ now: ContinuousClock.Instant = .now) -> TimeInterval {
        let duration = now - received
        return Self.clampSeconds(Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }
    /// Seconds since the last successful observation, or nil when there has been none.
    func age(_ now: ContinuousClock.Instant = .now) -> TimeInterval? { ageAtReceipt.map { $0 + elapsed(now) } }
    /// The last observation expressed on this Mac's wall clock.
    func observedLocal(_ now: ContinuousClock.Instant = .now, wallNow: Date = Date()) -> Date? { age(now).map { wallNow.addingTimeInterval(-$0) } }
    /// The server's current time estimated from its last response, for history windows in the server's own clock.
    func serverNow(_ now: ContinuousClock.Instant = .now) -> Date { serverGeneratedAt.addingTimeInterval(elapsed(now)) }
    /// Server clock minus this Mac's clock at receipt (includes transfer delay).
    var clockOffset: TimeInterval { Self.clampSeconds(serverGeneratedAt.timeIntervalSince(receivedAt), allowNegative: true) }
    /// Stale when the collector says collection is not ok or the observation is older than three sample intervals.
    func isFresh(_ snapshot: MonitorSnapshot, sampleInterval: TimeInterval, now: ContinuousClock.Instant = .now) -> Bool {
        guard snapshot.collection.state == .ok, let age = age(now) else { return false }
        return age <= 3 * sampleInterval
    }
    /// Bounds untrusted or extreme durations to ±10 years so later arithmetic and formatting never trap.
    static func clampSeconds(_ value: TimeInterval, allowNegative: Bool = false) -> TimeInterval {
        guard value.isFinite else { return 0 }
        return min(max(value, allowNegative ? -315_360_000 : 0), 315_360_000)
    }
}

/// Reasons a first-contact identity deserves a closer look. Shown in the trust sheet; any concern keeps the default button on Cancel.
enum TrustConcern: Equatable, Hashable {
    case userMismatch(expected: String, actual: String)
    case domainMismatch(String)
    case sameAsLocal
    case duplicate(String)
    case notGUISession(String?)

    var message: String {
        switch self {
        case let .userMismatch(expected, actual): "설정한 사용자 \(expected)와 응답한 계정 \(actual)이 다릅니다."
        case let .domainMismatch(domain): "응답한 도메인 \(domain)이 이 계정의 GUI 도메인과 맞지 않습니다."
        case .sameAsLocal: "이 Mac 자신의 서버 ID입니다. 같은 Mac을 원격으로 다시 등록한 것일 수 있습니다."
        case let .duplicate(name): "이미 ‘\(name)’ 항목에 고정된 서버 ID입니다."
        case let .notGUISession(session): "수집기가 GUI 로그인 세션에서 실행 중이 아닙니다 (\(session ?? "알 수 없음"))."
        }
    }
    /// Concerns that make trusting impossible: the same server would appear twice and rows and actions would be ambiguous.
    var blocksTrust: Bool {
        switch self {
        case .sameAsLocal, .duplicate: true
        default: false
        }
    }
}

enum TrustCheck {
    /// Compares a first-contact hello with what the person configured. Never decides trust on its own.
    static func concerns(_ hello: MonitorHello, descriptor: ServerDescriptor, localServerID: ServerID?, others: [ServerDescriptor]) -> [TrustConcern] {
        var result: [TrustConcern] = []
        let server = hello.server
        if case let .ssh(config) = descriptor.transport, let user = config.user, !user.isEmpty, user != server.userName {
            result.append(.userMismatch(expected: user, actual: server.userName))
        }
        if server.domain != "gui/\(server.uid)" { result.append(.domainMismatch(server.domain)) }
        if let localServerID, server.serverID == localServerID { result.append(.sameAsLocal) }
        if let other = others.first(where: { $0.id != descriptor.id && $0.pinnedServerID == server.serverID }) { result.append(.duplicate(other.name)) }
        if server.launchdSession != "Aqua" { result.append(.notGUISession(server.launchdSession)) }
        return result
    }
}

/// Retry delay after consecutive failures: 10 s, 20 s, 40 s … capped at 2 minutes, so an offline Mac is not hammered.
enum Backoff {
    static func delay(failures: Int, base: TimeInterval = 10, cap: TimeInterval = 120) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(cap, base * pow(2, Double(min(failures - 1, 10))))
    }
}

/// Owns one server's connection on a private serial queue. Snapshot and history calls never overlap on a connection,
/// and blocking SSH or socket I/O never runs on the main actor or the shared concurrency pool.
final class ServerChannel: @unchecked Sendable {
    let descriptor: ServerDescriptor
    /// Remote servers need a confirmed pin before snapshots are fetched. The local collector is reached through this user's own socket.
    let requiresPin: Bool
    private let paths: CollectorPaths
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var connection: MonitorConnection?
    private var closed = false

    init(descriptor: ServerDescriptor, paths: CollectorPaths, requiresPin: Bool) {
        self.descriptor = descriptor; self.paths = paths; self.requiresPin = requiresPin
        queue = DispatchQueue(label: "dev.launchboard.server.\(descriptor.id.uuidString)", qos: .utility)
    }

    /// Opens (or reuses) the connection and fetches a snapshot. With no pinned ID the snapshot is skipped and only the hello returns,
    /// so nothing from an unconfirmed server is shown.
    func poll() async throws -> (hello: MonitorHello, snapshot: MonitorSnapshot?) {
        try await run { connection in
            guard !self.requiresPin || self.descriptor.pinnedServerID != nil else { return (connection.hello, nil) }
            return (connection.hello, try connection.snapshot())
        }
    }
    func history(_ query: HistoryQuery) async throws -> MetricHistory {
        try await run { try $0.history(query) }
    }
    func groups() async throws -> GroupSnapshot { try await run { try $0.groups() } }
    func editGroups(_ mutation: GroupMutation) async throws -> GroupSnapshot { try await run { try $0.editGroups(mutation) } }
    /// Closes the connection; later calls fail. Returns at once: closing an SSH client can take up to a second,
    /// so it runs on a background queue and also unblocks a call that is waiting on this connection.
    func invalidate() {
        lock.lock(); closed = true; let current = connection; connection = nil; lock.unlock()
        guard let current else { return }
        DispatchQueue.global(qos: .utility).async { current.close() }
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable (MonitorConnection) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let connection = try self.currentConnection()
                    do { continuation.resume(returning: try body(connection)) }
                    catch { self.drop(connection); continuation.resume(throwing: error) }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    private func currentConnection() throws -> MonitorConnection {
        lock.lock(); let isClosed = closed; let existing = connection; lock.unlock()
        if isClosed { throw MonitorClientError.configuration("연결이 닫혔습니다.") }
        if let existing { return existing }
        let opened = try MonitorConnection.open(descriptor, paths: paths, timeout: 10)
        lock.lock(); defer { lock.unlock() }
        if closed { opened.close(); throw MonitorClientError.configuration("연결이 닫혔습니다.") }
        connection = opened
        return opened
    }
    /// A failed call may leave a half-read frame behind, so the next poll reconnects.
    private func drop(_ failed: MonitorConnection) {
        lock.lock(); if connection === failed { connection = nil }; lock.unlock()
        failed.close()
    }
}

extension ServerHealth {
    /// Maps a feed error to a per-server state. Messages stay short and never include raw command output.
    init(error: Error) {
        guard let error = error as? MonitorClientError else { self = .unreachable(error.localizedDescription); return }
        switch error {
        case let .identityMismatch(expected, actual): self = .identityMismatch(expected: expected, actual: actual)
        case let .versionMismatch(server, client): self = .versionMismatch(server: server, client: client)
        case let .configuration(text): self = .configuration(text)
        case .timeout: self = .unreachable("응답 시간이 초과됐습니다.")
        default: self = .unreachable(error.localizedDescription)
        }
    }
    /// Health for a received snapshot, judged with the feed clock against the collector's own sample interval.
    init(snapshot: MonitorSnapshot, hello: MonitorHello, clock: FeedClock, now: ContinuousClock.Instant = .now) {
        if clock.isFresh(snapshot, sampleInterval: hello.collector.sampleIntervalSeconds, now: now) { self = .ok; return }
        switch snapshot.collection.state {
        case .notGUISession: self = .stale("수집기가 GUI 로그인 세션 밖에서 실행 중이라 사용자 서비스를 관측하지 못합니다.")
        case .starting: self = .stale("수집기가 첫 관측을 준비하는 중입니다.")
        case .failed: self = .stale(snapshot.collection.lastError ?? "수집기가 최근 관측에 실패했습니다.")
        case .ok: self = .stale("마지막 관측이 수집 간격의 3배보다 오래됐습니다. 응답이 늦거나 연결이 멈췄을 수 있습니다.")
        }
    }
    /// Whether this health was derived from snapshot freshness and may be re-judged as time passes.
    var isFreshnessState: Bool {
        switch self {
        case .ok, .stale: true
        default: false
        }
    }
}
