import Foundation
import Darwin

public struct ObservedServices: Sendable {
    public let services: [Service]
    public let definitionWarnings: Int
    public let emptyDefinitions: Int
    public init(services: [Service], definitionWarnings: Int = 0, emptyDefinitions: Int = 0) {
        self.services = services; self.definitionWarnings = definitionWarnings; self.emptyDefinitions = emptyDefinitions
    }
}

public enum ObservationError: LocalizedError, Equatable {
    case notGUISession(String?), launchctl
    public var errorDescription: String? {
        switch self {
        case let .notGUISession(name): return "GUI 로그인 세션(Aqua)이 아닌 곳(\(name ?? "확인 불가"))에서는 launchd 서비스를 관측하지 않습니다."
        case .launchctl: return "launchd 상태를 읽지 못했습니다."
        }
    }
}

public protocol ServiceObserving: Sendable {
    func observe() throws -> ObservedServices
}

/// Real observation for the collector: `launchctl list` of the GUI domain plus definition scan. Refuses outside an Aqua session,
/// so an SSH session can never produce a different, partial service list.
public struct LaunchctlObserver: ServiceObserving {
    public let session: String?
    public let uid: uid_t
    public let home: URL
    public init(session: String? = LaunchctlObserver.managerName(), uid: uid_t = getuid(), home: URL) {
        self.session = session; self.uid = uid; self.home = home
    }
    public static func managerName() -> String? {
        guard let result = try? Shell.run("/bin/launchctl", ["managername"], timeout: 5), result.code == 0 else { return nil }
        let name = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.count > 64 ? nil : name
    }
    public func observe() throws -> ObservedServices {
        guard session == "Aqua" else { throw ObservationError.notGUISession(session) }
        let output = try Shell.run("/bin/launchctl", ["list"], timeout: 10)
        guard output.code == 0, let runtime = LaunchParser.parse(output.output) else { throw ObservationError.launchctl }
        let domain = "gui/\(uid)"
        let scanned = ServiceLoader.scan(runtime: runtime, domain: domain, roots: ServiceLoader.standardRoots(domain: domain, home: home), provenance: .live)
        let warnings = scanned.issues.filter(\.isWarning).count
        return ObservedServices(services: ListeningPorts.attaching(ListeningPorts.observe(), to: scanned.services), definitionWarnings: warnings, emptyDefinitions: scanned.issues.count - warnings)
    }
}

/// One sample loop and the only store writer. Serves snapshots and history to every client from the same state.
public final class CollectorEngine: @unchecked Sendable {
    public let identity: ServerIdentity
    public let session: CollectorSessionInfo
    public let interval: TimeInterval
    /// Ticks between retention passes (and store reopen attempts).
    public var pruneEvery = 60
    private let observer: ServiceObserving
    private let sampler: ProcessSampling
    private let monotonic: @Sendable () -> UInt64
    private let wallClock: @Sendable () -> Date
    private let storeOpener: (@Sendable () throws -> MetricStore)?
    private let limits: StoreLimits
    private let groupStore: ServiceCollectionStore?
    /// Short lock for published state only; snapshot/hello/history never wait for a slow observation or store write.
    private let lock = NSLock()
    /// Serializes ticks. Owns tracker, window, tick counter and store (re)opening.
    private let tickLock = NSLock()
    private var store: MetricStore?
    private var storeError: String?
    private var lastWrite: Date?
    private var tracker: CPUDeltaTracker
    private var window = CPUWindow()
    private var services: [ServiceSnapshot] = []
    private var counts = (warnings: 0, empty: 0)
    private var sequence: UInt64 = 0
    private var state = CollectionState.starting
    private var lastAttempt: Date?
    private var lastSuccess: Date?
    private var failures = 0
    private var lastError: String?
    private var ticks = 0
    private var thread: Thread?
    private let wake = DispatchSemaphore(value: 0)
    private var stopping = false

    public init(identity: ServerIdentity, session: CollectorSessionInfo, observer: ServiceObserving, sampler: ProcessSampling, limits: StoreLimits = .standard,
                storeOpener: (@Sendable () throws -> MetricStore)?, groupStore: ServiceCollectionStore? = nil, monotonic: @escaping @Sendable () -> UInt64 = MonotonicClock.now,
                wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.identity = identity; self.session = session; self.interval = session.sampleIntervalSeconds; self.observer = observer; self.sampler = sampler
        self.limits = limits; self.storeOpener = storeOpener; self.groupStore = groupStore; self.monotonic = monotonic; self.wallClock = wallClock
        // 2.5 intervals: one late tick is still measured, a missed tick or a sleep is a gap.
        tracker = CPUDeltaTracker(maxGap: session.sampleIntervalSeconds * 2.5)
        tickLock.lock(); openStore(); tickLock.unlock()
    }

    /// Caller holds `tickLock`. Opening and pruning happen outside the state lock.
    private func openStore() {
        guard let storeOpener else { publishStore(nil, error: "이력 저장소가 설정되지 않았습니다."); return }
        do {
            let opened = try storeOpener()
            try opened.prune(now: wallClock())
            publishStore(opened, error: nil)
        } catch { publishStore(nil, error: (error as? LocalizedError)?.errorDescription ?? "이력 저장소를 열지 못했습니다.") }
    }
    private func publishStore(_ store: MetricStore?, error: String?) { lock.lock(); self.store = store; storeError = error; lock.unlock() }

    /// One observation, process sample and store write. Slow work runs under `tickLock` only; results are published under `lock` briefly.
    public func tick() {
        tickLock.lock(); defer { tickLock.unlock() }
        let now = wallClock()
        ticks += 1
        lock.lock(); lastAttempt = now; lock.unlock()
        let observed: ObservedServices
        do { observed = try observer.observe() }
        catch {
            tracker.markGap()
            let failedState: CollectionState = { if case .notGUISession? = error as? ObservationError { return .notGUISession }; return .failed }()
            let message = (error as? LocalizedError)?.errorDescription ?? "관측에 실패했습니다."
            lock.lock(); failures += 1; state = failedState; lastError = message; sequence += 1; lock.unlock()
            return
        }
        let mono = monotonic()
        var rows: [ServiceSnapshot] = []
        var stored: [StoredSample] = []
        var running = Set<String>()
        for service in observed.services {
            var metrics: ServiceMetrics?
            if let pid = service.runtime?.pid, let pid32 = Int32(exactly: pid), pid32 > 0, service.observed {
                running.insert(service.id)
                if let sample = sampler.sample(pid: pid32) {
                    let reading = tracker.update(serviceID: service.id, sample: sample, monotonicNanos: mono)
                    if let cpu = reading.cpuPercent, let seconds = reading.intervalSeconds { window.add(serviceID: service.id, cpuPercent: cpu, intervalSeconds: seconds, monotonicNanos: mono) }
                    let summary = window.summary(serviceID: service.id, now: mono)
                    metrics = ServiceMetrics(pid: pid32, processStart: sample.start, sampledAt: now, cpuPercent: reading.cpuPercent, cpuQuality: reading.quality,
                                             intervalSeconds: reading.intervalSeconds, rssBytes: sample.rssBytes, cpuAverage1m: summary.average, cpuMax1m: summary.max,
                                             cpuCoverage1mSeconds: summary.coverage)
                    stored.append(StoredSample(date: now, session: session.sessionID, domain: service.domain, label: service.label, pid: pid32, start: sample.start,
                                               cpuPercent: reading.cpuPercent, intervalSeconds: reading.intervalSeconds, rssBytes: sample.rssBytes, quality: reading.quality))
                } else {
                    tracker.forget(serviceID: service.id)
                    let summary = window.summary(serviceID: service.id, now: mono)
                    metrics = ServiceMetrics(pid: pid32, processStart: nil, sampledAt: now, cpuPercent: nil, cpuQuality: .unavailable, intervalSeconds: nil, rssBytes: nil,
                                             cpuAverage1m: summary.average, cpuMax1m: summary.max, cpuCoverage1mSeconds: summary.coverage)
                    stored.append(StoredSample(date: now, session: session.sessionID, domain: service.domain, label: service.label, pid: pid32, start: nil,
                                               cpuPercent: nil, intervalSeconds: nil, rssBytes: nil, quality: .unavailable))
                }
            }
            rows.append(ServiceSnapshot(service: service, metrics: metrics))
        }
        tracker.retain(running)
        window.retain(Set(observed.services.map(\.id)))
        lock.lock()
        services = rows
        counts = (observed.definitionWarnings, observed.emptyDefinitions)
        state = .ok; lastSuccess = now; failures = 0; lastError = nil
        sequence += 1
        let current = store
        lock.unlock()
        if current == nil, ticks % pruneEvery == 0 { openStore() }
        lock.lock(); let writer = store; lock.unlock()
        guard let writer else { return }
        do {
            try writer.record(stored)
            if ticks % pruneEvery == 0 { try writer.prune(now: now) }
            lock.lock(); lastWrite = now; storeError = nil; lock.unlock()
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "이력 저장 실패"
            lock.lock(); storeError = message; lock.unlock()
        }
    }

    public func snapshot() -> MonitorSnapshot {
        lock.lock(); defer { lock.unlock() }
        return MonitorSnapshot(serverID: identity.serverID, collectorSessionID: session.sessionID, sequence: sequence, observedAt: lastSuccess, generatedAt: wallClock(),
                               collection: CollectionStatus(state: state, lastAttemptAt: lastAttempt, lastSuccessAt: lastSuccess, consecutiveFailures: failures, lastError: lastError),
                               store: StoreStatus(available: store != nil && storeError == nil, lastError: storeError, lastWriteAt: lastWrite, rawRetentionSeconds: limits.rawRetention,
                                                  aggregateRetentionSeconds: limits.aggregateRetention, maxRawRows: limits.maxRawRows, maxAggregateRows: limits.maxAggregateRows,
                                                  maxDatabaseBytes: limits.maxDatabaseBytes),
                               services: services, definitionWarnings: counts.warnings, emptyDefinitions: counts.empty)
    }

    public func hello() -> MonitorHello { MonitorHello(server: identity, collector: session, capabilities: groupStore == nil ? ["snapshot", "history"] : MonitorProtocol.capabilities) }

    public func history(_ query: HistoryQuery) throws -> MetricHistory {
        lock.lock(); let store = self.store; let error = storeError; lock.unlock()
        guard let store else { throw StoreError.sqlite(error ?? "저장소 없음") }
        return try store.history(query, now: wallClock())
    }

    /// Service observation and bounded group edits shared by the socket server.
    public func handle(_ request: MonitorProtocol.Parsed) -> MonitorResponse {
        switch request.method {
        case .hello: return MonitorResponse(id: request.id, ok: true, hello: hello())
        case .snapshot: return MonitorResponse(id: request.id, ok: true, snapshot: snapshot())
        case let .history(query):
            do { return MonitorResponse(id: request.id, ok: true, history: try history(query)) }
            catch { return .failure(id: request.id, .storeUnavailable, (error as? LocalizedError)?.errorDescription ?? "이력을 읽지 못했습니다.") }
        case .groupsRead:
            guard let groupStore else { return .failure(id: request.id, .unknownMethod, "그룹 조회를 지원하지 않습니다.") }
            do {
                let current = try groupStore.loadSnapshot()
                let exported = ServerGroups.export(current.value, revision: current.revision, serverID: identity.serverID, uid: identity.uid, sessionID: session.sessionID)
                try GroupValidation.check(exported, serverID: identity.serverID, uid: identity.uid, sessionID: session.sessionID)
                return MonitorResponse(id: request.id, ok: true, groups: exported)
            } catch { return .failure(id: request.id, .storeUnavailable, "그룹 데이터를 읽지 못했습니다.") }
        case let .groupsEdit(mutation):
            guard let groupStore else { return .failure(id: request.id, .unknownMethod, "그룹 편집을 지원하지 않습니다.") }
            guard mutation.targetServerID == identity.serverID, mutation.targetUserName == identity.userName,
                  mutation.targetUID == identity.uid, mutation.targetDomain == identity.domain,
                  mutation.collectorSessionID == session.sessionID else {
                return .failure(id: request.id, .invalidRequest, "대상 서버 신원 또는 수집기 세션이 다릅니다.")
            }
            if case let .membership(_, serviceID, _) = mutation.edit,
               !ServerGroups.containsObservedDomain(serviceID, serverID: identity.serverID, uid: identity.uid) {
                return .failure(id: request.id, .invalidRequest, "서비스 ID가 관측 범위를 벗어났습니다.")
            }
            do {
                let saved = try groupStore.change(expectedRevision: mutation.expectedRevision) {
                    try ServerGroups.apply(mutation.edit, to: &$0, serverID: identity.serverID, uid: identity.uid)
                    let candidate = ServerGroups.export($0, revision: mutation.expectedRevision, serverID: identity.serverID, uid: identity.uid, sessionID: session.sessionID)
                    try GroupValidation.check(candidate, serverID: identity.serverID, uid: identity.uid, sessionID: session.sessionID)
                }
                let exported = ServerGroups.export(saved.value, revision: saved.revision, serverID: identity.serverID, uid: identity.uid, sessionID: session.sessionID)
                return MonitorResponse(id: request.id, ok: true, groups: exported)
            } catch is MonitorClientError {
                return .failure(id: request.id, .invalidRequest, "그룹 데이터가 전송 제한을 벗어납니다. 기존 파일은 보존됐습니다.")
            } catch { return .failure(id: request.id, .conflict, "그룹을 변경하지 못했습니다. 새로고침 후 확인하세요: \(error.localizedDescription)") }
        }
    }

    /// Starts the single sample loop. Ticks are scheduled on monotonic time without drift.
    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard thread == nil else { return }
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "LaunchBoard collector sample loop"
        self.thread = thread
        thread.start()
    }
    /// Stops the loop, waits (bounded) for an in-flight tick, then closes the store so no write races the close.
    public func stop(wait: TimeInterval = 5) {
        lock.lock(); stopping = true; let running = thread != nil; lock.unlock()
        wake.signal()
        if running { _ = loopDone.wait(timeout: .now() + wait) }
        if tickLock.lock(before: Date().addingTimeInterval(wait)) {
            lock.lock(); let current = store; store = nil; storeError = "수집기가 종료되었습니다."; lock.unlock()
            current?.close()
            tickLock.unlock()
        }
    }
    private let loopDone = DispatchSemaphore(value: 0)
    private func loop() {
        defer { loopDone.signal() }
        var next = monotonic()
        while true {
            lock.lock(); let done = stopping; lock.unlock()
            if done { return }
            // This long-lived Thread has no event loop to drain Foundation's temporary objects.
            // Release each observation's objects before sleeping, including failed/early-return ticks.
            autoreleasepool { tick() }
            next &+= UInt64(interval * 1e9)
            let now = monotonic()
            if next <= now { next = now &+ UInt64(interval * 1e9) } // after sleep or a slow tick, resume the cadence instead of bursting
            _ = wake.wait(timeout: .now() + .nanoseconds(Int(min(next - now, UInt64(Int.max)))))
        }
    }
}

/// Display metadata override for fixtures and screenshots. UID and domain stay real because they describe socket ownership.
public struct DisplayIdentity: Sendable, Equatable {
    public let hostName: String, userName: String, osVersion: String
    public init(hostName: String, userName: String, osVersion: String) { self.hostName = hostName; self.userName = userName; self.osVersion = osVersion }
    public static let fixture = DisplayIdentity(hostName: "fixture-mac", userName: "fixture", osVersion: "fixture")
}

/// Wires lock, identity, store, engine and socket server in the order that keeps a single writer and safe socket ownership.
public final class CollectorRuntime: @unchecked Sendable {
    public let paths: CollectorPaths
    public let engine: CollectorEngine
    public let server: CollectorSocketServer
    private let lock: SingleInstanceLock

    public init(paths: CollectorPaths, interval: TimeInterval = 10, observer: ServiceObserving? = nil, sampler: ProcessSampling = DarwinProcessSampler(),
                limits: StoreLimits = .standard, launchdSession: String? = LaunchctlObserver.managerName(), displayIdentity: DisplayIdentity? = nil) throws {
        self.paths = paths
        try SafePath.ensurePrivateDirectory(paths.root)
        try SafePath.ensurePrivateDirectory(paths.runtimeDirectory)
        lock = try SingleInstanceLock(acquire: paths.lock)
        let serverID = try ServerIDFile.loadOrCreate(paths.serverIDFile)
        let uid = getuid()
        let identity = ServerIdentity(serverID: serverID, hostName: displayIdentity?.hostName ?? Self.hostName(), userName: displayIdentity?.userName ?? Self.userName(uid),
                                      uid: uid, domain: "gui/\(uid)", launchdSession: launchdSession,
                                      osVersion: displayIdentity?.osVersion ?? ProcessInfo.processInfo.operatingSystemVersionString)
        let session = CollectorSessionInfo(sessionID: CollectorSessionID(), startedAt: Date(), version: CollectorAgent.version, pid: getpid(), sampleIntervalSeconds: interval)
        let database = paths.database
        engine = CollectorEngine(identity: identity, session: session, observer: observer ?? LaunchctlObserver(session: launchdSession, uid: uid, home: Self.homeDirectory(uid) ?? FileManager.default.homeDirectoryForCurrentUser),
                                 sampler: sampler, limits: limits, storeOpener: { try MetricStore(url: database, serverID: serverID, limits: limits) },
                                 groupStore: ServiceCollectionStore(url: ServiceCollectionStore.url(root: paths.root)))
        let engine = self.engine
        server = CollectorSocketServer(paths: paths, handler: { engine.handle($0) })
        do { try server.start(holding: lock) } catch { lock.release(); throw error }
    }
    public func startSampling() { engine.start() }
    public func stop() {
        server.stop()
        engine.stop()
        lock.release()
    }
    static func hostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "unknown" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    static func userName(_ uid: uid_t) -> String {
        guard let entry = getpwuid(uid), let name = entry.pointee.pw_name else { return String(uid) }
        return String(validatingCString: name) ?? String(uid)
    }
    static func homeDirectory(_ uid: uid_t) -> URL? {
        guard let entry = getpwuid(uid), let dir = entry.pointee.pw_dir, let path = String(validatingCString: dir) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

public enum LocalCollectorStatus: Sendable, Equatable {
    case running(MonitorHello)
    case unreachable(String)
}

public enum CollectorProbe {
    /// Never starts or registers anything; only tries the socket.
    public static func probe(paths: CollectorPaths, timeout: TimeInterval = 2) -> LocalCollectorStatus {
        do {
            let client = try LocalCollectorClient(paths: paths, timeout: timeout)
            defer { client.close() }
            return .running(try client.hello())
        } catch { return .unreachable((error as? LocalizedError)?.errorDescription ?? "수집기에 연결할 수 없습니다.") }
    }
}
