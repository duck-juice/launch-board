import XCTest
import Darwin
@testable import LaunchBoardCore

final class MonitoringStoreTests: XCTestCase {
    var root: URL!
    let server = ServerID(UUID())
    let session = CollectorSessionID()
    let base = Date(timeIntervalSince1970: 1_800_000_000) // minute-aligned
    override func setUpWithError() throws { root = try makePrivateRoot() }
    override func tearDown() { cleanup(root) }

    func sample(_ offset: TimeInterval, cpu: Double?, interval: Double? = 10, rss: UInt64? = 1_000, quality: CPUSampleQuality = .valid, label: String = "job") -> StoredSample {
        StoredSample(date: base.addingTimeInterval(offset), session: session, domain: "gui/501", label: label, pid: 42, start: ProcessStartID(seconds: 1, microseconds: 2),
                     cpuPercent: cpu, intervalSeconds: interval, rssBytes: rss, quality: quality)
    }

    func testMinuteAggregateIsIntervalWeightedAndIgnoresUnknownCPU() throws {
        let store = try MetricStore(url: root.appendingPathComponent("m.sqlite"), serverID: server)
        try store.record([sample(10, cpu: 50, interval: 10, rss: 1_000), sample(15, cpu: 100, interval: 5, rss: 3_000),
                          sample(20, cpu: nil, interval: nil, rss: nil, quality: .first), sample(30, cpu: nil, interval: 400, rss: 2_000, quality: .gap)])
        let history = try store.history(HistoryQuery(domain: "gui/501", label: "job", since: base, until: base.addingTimeInterval(59), resolution: .minute), now: base.addingTimeInterval(60))
        XCTAssertEqual(history.resolution, .minute)
        let point = try XCTUnwrap(history.points.first)
        XCTAssertEqual(point.cpuPercent!, 1_000.0 / 15.0, accuracy: 1e-9)   // (50×10 + 100×5)/15, not (50+100)/2
        XCTAssertEqual(point.cpuMaxPercent, 100)
        XCTAssertEqual(point.rssBytes, 2_000)                                // mean of the three RSS readings
        XCTAssertEqual(point.rssMaxBytes, 3_000)
        XCTAssertEqual(point.samples, 4); XCTAssertEqual(point.validCPUSamples, 2)
        XCTAssertEqual(point.end.timeIntervalSince(point.start), 60)
        // Raw keeps the unknowns as nil, never 0.
        let raw = try store.history(HistoryQuery(domain: "gui/501", label: "job", since: base, until: base.addingTimeInterval(59), resolution: .raw), now: base.addingTimeInterval(60))
        XCTAssertEqual(raw.points.map(\.cpuPercent), [50, 100, nil, nil])
        XCTAssertEqual(raw.points.map(\.quality), [.valid, .valid, .first, .gap])
        XCTAssertEqual(raw.points[1].start, base.addingTimeInterval(10))
        // Minute with only unknown CPU reports nil CPU.
        try store.record([sample(70, cpu: nil, interval: nil, quality: .reset)])
        let second = try store.history(HistoryQuery(domain: "gui/501", label: "job", since: base.addingTimeInterval(60), until: base.addingTimeInterval(119), resolution: .minute), now: base.addingTimeInterval(120))
        XCTAssertNil(second.points.first?.cpuPercent)
    }

    func testHistoryIsBoundedNewestFirstAndAutoResolution() throws {
        let store = try MetricStore(url: root.appendingPathComponent("m.sqlite"), serverID: server)
        try store.record((0..<30).map { sample(Double($0) * 10, cpu: Double($0)) })
        let bounded = try store.history(HistoryQuery(domain: "gui/501", label: "job", since: base, until: base.addingTimeInterval(1_000), resolution: .raw, maxPoints: 5), now: base.addingTimeInterval(1_000))
        XCTAssertTrue(bounded.truncated)
        XCTAssertEqual(bounded.points.map(\.cpuPercent), [25, 26, 27, 28, 29])
        XCTAssertEqual(try store.history(HistoryQuery(domain: "gui/501", label: "job", since: base, until: base.addingTimeInterval(3_600)), now: base).resolution, .raw)
        XCTAssertEqual(try store.history(HistoryQuery(domain: "gui/501", label: "job", since: base, until: base.addingTimeInterval(86_400)), now: base).resolution, .minute)
        XCTAssertTrue(try store.history(HistoryQuery(domain: "gui/501", label: "other", since: base, until: base.addingTimeInterval(1_000), resolution: .raw), now: base).points.isEmpty)
    }

    func testRetentionAndRowCaps() throws {
        let limits = StoreLimits(rawRetention: 86_400, aggregateRetention: 604_800, maxRawRows: 5, maxAggregateRows: 3)
        let store = try MetricStore(url: root.appendingPathComponent("m.sqlite"), serverID: server, limits: limits)
        // 8 samples one minute apart → 8 raw rows, 8 minute rows.
        try store.record((0..<8).map { sample(Double($0) * 60, cpu: Double($0)) })
        let removed = try store.prune(now: base.addingTimeInterval(600))
        XCTAssertEqual(removed.raw, 3); XCTAssertEqual(removed.aggregate, 5)
        XCTAssertEqual(try store.counts().raw, 5); XCTAssertEqual(try store.counts().aggregate, 3)
        let kept = try store.history(HistoryQuery(domain: "gui/501", label: "job", since: base, until: base.addingTimeInterval(600), resolution: .raw), now: base)
        XCTAssertEqual(kept.points.map(\.cpuPercent), [3, 4, 5, 6, 7])          // oldest removed first
        // Time retention: after 2 days raw is gone, aggregates (cap aside) stay until 7 days.
        try store.prune(now: base.addingTimeInterval(2 * 86_400))
        XCTAssertEqual(try store.counts().raw, 0); XCTAssertEqual(try store.counts().aggregate, 3)
        try store.prune(now: base.addingTimeInterval(8 * 86_400))
        XCTAssertEqual(try store.counts().aggregate, 0)
    }

    func testReopenKeepsDataAndExplicitMetadata() throws {
        let url = root.appendingPathComponent("m.sqlite")
        do {
            let store = try MetricStore(url: url, serverID: server)
            try store.record([sample(0, cpu: 1)])
            store.close()
        }
        let reopened = try MetricStore(url: url, serverID: server)
        XCTAssertEqual(try reopened.counts().raw, 1)
        let meta = try reopened.metadata()
        XCTAssertEqual(meta["schema_version"], "1"); XCTAssertEqual(meta["server_id"], server.description)
        XCTAssertEqual(meta["raw_retention_seconds"], "86400"); XCTAssertEqual(meta["aggregate_retention_seconds"], "604800")
        XCTAssertEqual(meta["cpu_unit"], "percent_of_one_core"); XCTAssertEqual(meta["metric_scope"], "mainPID")
        XCTAssertNotNil(meta["created_at"])
        var info = stat(); XCTAssertEqual(stat(url.path, &info), 0); XCTAssertEqual(info.st_mode & 0o777, 0o600)
    }

    func testIncompatibleStoresAreReportedNotRewritten() throws {
        let url = root.appendingPathComponent("m.sqlite")
        try MetricStore(url: url, serverID: server).close()
        XCTAssertThrowsError(try MetricStore(url: url, serverID: ServerID(UUID()))) { error in
            guard case .incompatible? = error as? StoreError else { return XCTFail("expected incompatible, got \(error)") }
        }
        XCTAssertEqual(try MetricStore(url: url, serverID: server).metadata()["server_id"], server.description)
        // Garbage file: open/setup fails with an error, file left as is.
        let junk = root.appendingPathComponent("junk.sqlite")
        try Data(repeating: 0x41, count: 4_096).write(to: junk)
        XCTAssertThrowsError(try MetricStore(url: junk, serverID: server))
        XCTAssertEqual(try Data(contentsOf: junk), Data(repeating: 0x41, count: 4_096))
        XCTAssertThrowsError(try MetricStore(url: root.appendingPathComponent("missing/dir/m.sqlite"), serverID: server))
        let symlink = root.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
        XCTAssertThrowsError(try MetricStore(url: symlink, serverID: server))
    }
}

final class MonitoringCollectorEngineTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = try makePrivateRoot() }
    override func tearDown() { cleanup(root) }

    func engine(observer: ScriptedObserver, sampler: ScriptedSampler, clock: TestClock, store: Bool = true) -> CollectorEngine {
        let identity = testIdentity()
        let url = root.appendingPathComponent("m.sqlite")
        var opener: (@Sendable () throws -> MetricStore)?
        if store { opener = { try MetricStore(url: url, serverID: identity.serverID) } }
        return CollectorEngine(identity: identity, session: testSession(interval: 10), observer: observer, sampler: sampler, storeOpener: opener,
                               monotonic: { clock.monotonic }, wallClock: { clock.date })
    }

    func testTicksProduceIntervalCPUWithGapsAfterFailures() throws {
        let clock = TestClock()
        let observed = ObservedServices(services: [runningService("a", pid: 7), Service(label: "idle", domain: "gui/501")])
        let observer = ScriptedObserver([.success(observed), .success(observed), .failure(ObservationError.launchctl), .success(observed), .success(observed)])
        let sampler = ScriptedSampler()
        let start = ProcessStartID(seconds: 9, microseconds: 0)
        let engine = engine(observer: observer, sampler: sampler, clock: clock)
        XCTAssertEqual(engine.snapshot().collection.state, .starting)

        sampler.set(ProcessSample(pid: 7, start: start, cpuNanoseconds: 0, rssBytes: 4_096), pid: 7); engine.tick()
        var snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.collection.state, .ok)
        XCTAssertEqual(snapshot.services.first { $0.label == "a" }?.metrics?.cpuQuality, .first)
        XCTAssertNil(snapshot.services.first { $0.label == "a" }?.metrics?.cpuPercent)
        XCTAssertNil(snapshot.services.first { $0.label == "idle" }?.metrics)

        clock.advance(10); sampler.set(ProcessSample(pid: 7, start: start, cpuNanoseconds: 2_500_000_000, rssBytes: 8_192), pid: 7); engine.tick()
        snapshot = engine.snapshot()
        let metrics = try XCTUnwrap(snapshot.services.first { $0.label == "a" }?.metrics)
        XCTAssertEqual(metrics.cpuPercent!, 25, accuracy: 1e-9); XCTAssertEqual(metrics.rssBytes, 8_192)
        XCTAssertEqual(metrics.cpuAverage1m!, 25, accuracy: 1e-9); XCTAssertEqual(metrics.cpuCoverage1mSeconds, 10, accuracy: 1e-9)

        clock.advance(10); engine.tick()                                   // observation failure
        snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.collection.state, .failed); XCTAssertEqual(snapshot.collection.consecutiveFailures, 1)
        XCTAssertNotNil(snapshot.collection.lastError)
        XCTAssertEqual(snapshot.services.count, 2, "last good observation is kept, flagged by collection state")
        XCTAssertTrue(snapshot.isStale(sampleInterval: 10, now: clock.date))

        clock.advance(10); sampler.set(ProcessSample(pid: 7, start: start, cpuNanoseconds: 5_000_000_000, rssBytes: 8_192), pid: 7); engine.tick()
        XCTAssertEqual(engine.snapshot().services.first { $0.label == "a" }?.metrics?.cpuQuality, .first, "a failed tick never spans into a CPU value")
        clock.advance(10); sampler.set(nil, pid: 7); engine.tick()        // process vanished between list and sample
        let vanished = try XCTUnwrap(engine.snapshot().services.first { $0.label == "a" }?.metrics)
        XCTAssertEqual(vanished.cpuQuality, .unavailable); XCTAssertNil(vanished.cpuPercent); XCTAssertNil(vanished.rssBytes)
        XCTAssertEqual(engine.snapshot().sequence, 5)

        let history = try engine.history(HistoryQuery(domain: "gui/501", label: "a", since: clock.date.addingTimeInterval(-3_600), until: clock.date, resolution: .raw))
        XCTAssertEqual(history.points.map(\.quality), [.first, .valid, .first, .unavailable])
    }

    func testNotGUISessionAndStoreErrorsAreSurfaced() {
        let clock = TestClock()
        let observer = ScriptedObserver([.failure(ObservationError.notGUISession("Background"))])
        let engine = engine(observer: observer, sampler: ScriptedSampler(), clock: clock, store: false)
        engine.tick()
        let snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.collection.state, .notGUISession)
        XCTAssertFalse(snapshot.store.available); XCTAssertNotNil(snapshot.store.lastError)
        let response = engine.handle(MonitorProtocol.Parsed(id: "h", method: .history(HistoryQuery(domain: "gui/501", label: "a", since: Date())), client: nil))
        XCTAssertEqual(response.error?.code, .storeUnavailable); XCTAssertEqual(response.id, "h")

        let broken = CollectorEngine(identity: testIdentity(), session: testSession(), observer: observer, sampler: ScriptedSampler(),
                                     storeOpener: { throw StoreError.open("disk full (synthetic)") }, monotonic: { clock.monotonic }, wallClock: { clock.date })
        XCTAssertEqual(broken.snapshot().store.lastError, "이력 저장소를 열지 못했습니다: disk full (synthetic)")
    }

    func testRealObserverRefusesOutsideGUISession() {
        let observer = LaunchctlObserver(session: "Background", home: root)
        XCTAssertThrowsError(try observer.observe()) { XCTAssertEqual($0 as? ObservationError, .notGUISession("Background")) }
        XCTAssertThrowsError(try LaunchctlObserver(session: nil, home: root).observe())
    }
}
