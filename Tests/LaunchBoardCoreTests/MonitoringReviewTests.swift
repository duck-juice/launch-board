import XCTest
import Darwin
@testable import LaunchBoardCore

/// Regressions for the independent review findings (slow tick lock, close races, atomic ID, clocks, wire validation, byte budget).
final class MonitoringReviewTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = try makePrivateRoot() }
    override func tearDown() { cleanup(root) }

    final class BlockingObserver: ServiceObserving, @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        func observe() throws -> ObservedServices { entered.signal(); release.wait(); return ObservedServices(services: [runningService("slow", pid: 3)]) }
    }

    func testSnapshotStaysResponsiveDuringSlowTick() {
        let observer = BlockingObserver()
        let engine = CollectorEngine(identity: testIdentity(), session: testSession(), observer: observer, sampler: ScriptedSampler(), storeOpener: nil)
        let finished = DispatchSemaphore(value: 0)
        Thread { engine.tick(); finished.signal() }.start()
        XCTAssertEqual(observer.entered.wait(timeout: .now() + 2), .success)
        let started = Date()
        let during = engine.snapshot()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2, "snapshot must not wait for discovery")
        XCTAssertEqual(during.collection.state, .starting); XCTAssertNotNil(during.collection.lastAttemptAt)
        XCTAssertEqual(engine.handle(MonitorProtocol.Parsed(id: "h", method: .hello, client: nil)).ok, true)
        observer.release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(engine.snapshot().services.map(\.label), ["slow"])
    }

    func testStoreRecoversFromFullByDroppingOldestAndReportsUnrecoverable() throws {
        let limits = StoreLimits(rawRetention: 86_400, aggregateRetention: 604_800, maxRawRows: 10_000_000, maxAggregateRows: 10_000_000, maxDatabaseBytes: 256 << 10)
        let url = root.appendingPathComponent("m.sqlite")
        let store = try MetricStore(url: url, serverID: ServerID(UUID()), limits: limits)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var freed = 0
        for batch in 0..<120 {
            let samples = (0..<50).map { i in
                StoredSample(date: base.addingTimeInterval(Double(batch * 50 + i)), session: CollectorSessionID(), domain: "gui/501", label: "label-\(i % 7)-padding-to-grow-rows",
                             pid: 5, start: nil, cpuPercent: 1, intervalSeconds: 1, rssBytes: 4_096, quality: .valid)
            }
            freed += try store.record(samples)       // never throws: oldest rows make room
        }
        XCTAssertGreaterThan(freed, 0, "budget was reached and recovered")
        var info = stat(); XCTAssertEqual(stat(url.path, &info), 0)
        XCTAssertLessThanOrEqual(info.st_size, Int64(256 << 10) + 8_192)
        let newest = try store.history(HistoryQuery(domain: "gui/501", label: "label-0-padding-to-grow-rows", since: base, until: base.addingTimeInterval(10_000), resolution: .raw, maxPoints: 1), now: base)
        XCTAssertEqual(newest.points.last?.end, base.addingTimeInterval(Double(119 * 50 + 49)))
        XCTAssertEqual(try store.metadata()["max_database_bytes"], String(256 << 10))
        // A single batch larger than the whole budget cannot be stored: reported, not hidden.
        let huge = (0..<20_000).map { i in
            StoredSample(date: base.addingTimeInterval(Double(i)), session: CollectorSessionID(), domain: "gui/501", label: String(repeating: "x", count: 64) + "\(i)",
                         pid: 5, start: nil, cpuPercent: 1, intervalSeconds: 1, rssBytes: 1, quality: .valid)
        }
        XCTAssertThrowsError(try store.record(huge)) { XCTAssertEqual($0 as? StoreError, .full) }
        XCTAssertNoThrow(try store.counts())
    }

    func testServerIDPublishIsAtomicAndNeverOverwrites() throws {
        let url = root.appendingPathComponent("server-id")
        var results = [ServerID?](repeating: nil, count: 8)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            let id = try? ServerIDFile.loadOrCreate(url)
            lock.lock(); results[index] = id; lock.unlock()
        }
        XCTAssertEqual(Set(results.compactMap { $0 }).count, 1, "racing creators agree on one identity")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }, [])
        let empty = root.appendingPathComponent("empty-id")
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        XCTAssertThrowsError(try ServerIDFile.loadOrCreate(empty), "an empty file from an old crash is reported, not replaced")
    }

    func testValidationHandlesExtremeIntegersWithoutTrapping() throws {
        func snapshot(exit: Int?, quality: CPUSampleQuality = .valid, cpu: Double? = 1, interval: Double? = 10) -> MonitorSnapshot {
            let metrics = ServiceMetrics(pid: 5, processStart: nil, sampledAt: Date(), cpuPercent: cpu, cpuQuality: quality, intervalSeconds: interval, rssBytes: 1,
                                         cpuAverage1m: nil, cpuMax1m: nil, cpuCoverage1mSeconds: 0)
            return MonitorSnapshot(serverID: ServerID(UUID()), collectorSessionID: CollectorSessionID(), sequence: 1, observedAt: nil, generatedAt: Date(),
                                   collection: CollectionStatus(state: .ok, lastAttemptAt: nil, lastSuccessAt: nil, consecutiveFailures: 0, lastError: nil),
                                   store: StoreStatus(available: true, lastError: nil, lastWriteAt: nil, rawRetentionSeconds: 1, aggregateRetentionSeconds: 1, maxRawRows: 1, maxAggregateRows: 1),
                                   services: [ServiceSnapshot(domain: "gui/501", label: "a", state: .running, observed: true, pid: 5, lastExitStatus: exit, scheduled: false, hasDefinition: true, metrics: metrics)],
                                   definitionWarnings: 0, emptyDefinitions: 0)
        }
        // Decoded from the wire exactly as a hostile or broken peer would send it.
        let json = String(decoding: try MonitorJSON.encoder().encode(snapshot(exit: 0)), as: UTF8.self)
            .replacingOccurrences(of: "\"lastExitStatus\":0", with: "\"lastExitStatus\":-9223372036854775808")
        let decoded = try MonitorJSON.decoder().decode(MonitorSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.services.first?.lastExitStatus, Int.min)
        XCTAssertThrowsError(try MonitorValidation.check(decoded))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(exit: Int.max)))
        XCTAssertNoThrow(try MonitorValidation.check(snapshot(exit: -9)))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(exit: 0, interval: nil)), "valid CPU needs a positive interval")
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(exit: 0, interval: .nan)))
        XCTAssertNoThrow(try MonitorValidation.check(snapshot(exit: 0, quality: .first, cpu: nil, interval: nil)))
    }

    func testStalenessUsesServerClockNotLocalClock() {
        // Server clock one day behind the client: still fresh because generatedAt-observedAt is small.
        let serverNow = Date().addingTimeInterval(-86_400)
        let snapshot = MonitorSnapshot(serverID: ServerID(UUID()), collectorSessionID: CollectorSessionID(), sequence: 3, observedAt: serverNow.addingTimeInterval(-5), generatedAt: serverNow,
                                       collection: CollectionStatus(state: .ok, lastAttemptAt: serverNow, lastSuccessAt: serverNow, consecutiveFailures: 0, lastError: nil),
                                       store: StoreStatus(available: true, lastError: nil, lastWriteAt: nil, rawRetentionSeconds: 1, aggregateRetentionSeconds: 1, maxRawRows: 1, maxAggregateRows: 1),
                                       services: [], definitionWarnings: 0, emptyDefinitions: 0)
        XCTAssertFalse(snapshot.isStale(sampleInterval: 10))
        XCTAssertEqual(snapshot.observationAge!, 5, accuracy: 1e-6)
        XCTAssertTrue(snapshot.isStale(sampleInterval: 10, now: Date()), "an explicit local clock is only for same-clock checks")
    }

    func testFixtureRuntimeUsesSyntheticDisplayIdentity() throws {
        let paths = CollectorPaths(root: root)
        let runtime = try CollectorRuntime(paths: paths, interval: 0.2, observer: FixtureObserver(), sampler: FixtureSampler(), launchdSession: "Fixture", displayIdentity: .fixture)
        defer { runtime.stop() }
        let hello = try LocalCollectorClient(paths: paths).hello()
        XCTAssertEqual(hello.server.hostName, "fixture-mac"); XCTAssertEqual(hello.server.userName, "fixture"); XCTAssertEqual(hello.server.osVersion, "fixture")
        XCTAssertEqual(hello.server.uid, getuid())
    }

    func testStopWaitsForInFlightTickBeforeClosingStore() throws {
        let observer = BlockingObserver()
        let url = root.appendingPathComponent("m.sqlite")
        let identity = testIdentity()
        let engine = CollectorEngine(identity: identity, session: testSession(interval: 0.05), observer: observer, sampler: ScriptedSampler(),
                                     storeOpener: { try MetricStore(url: url, serverID: identity.serverID) })
        engine.start()
        XCTAssertEqual(observer.entered.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { observer.release.signal() }
        engine.stop()
        XCTAssertEqual(engine.snapshot().services.map(\.label), ["slow"], "the in-flight tick completed before stop returned")
        XCTAssertFalse(engine.snapshot().store.available)
    }
}
