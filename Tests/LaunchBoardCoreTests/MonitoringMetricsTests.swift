import XCTest
import Darwin
@testable import LaunchBoardCore

final class MonitoringCPUTests: XCTestCase {
    let start = ProcessStartID(seconds: 1_700_000_000, microseconds: 5)
    func sample(_ pid: Int32 = 10, start: ProcessStartID? = nil, cpu: UInt64) -> ProcessSample {
        ProcessSample(pid: pid, start: start ?? self.start, cpuNanoseconds: cpu, rssBytes: 1_024)
    }

    func testFirstSampleIsUnknownThenDeltaOverMonotonicTime() {
        var tracker = CPUDeltaTracker(maxGap: 25)
        let first = tracker.update(serviceID: "gui/501/a", sample: sample(cpu: 1_000_000_000), monotonicNanos: 100_000_000_000)
        XCTAssertEqual(first, CPUReading(cpuPercent: nil, quality: .first, intervalSeconds: nil))
        // 5 s of CPU over 10 s → 50 % of one core.
        let second = tracker.update(serviceID: "gui/501/a", sample: sample(cpu: 6_000_000_000), monotonicNanos: 110_000_000_000)
        XCTAssertEqual(second.quality, .valid)
        XCTAssertEqual(second.cpuPercent!, 50, accuracy: 1e-9)
        XCTAssertEqual(second.intervalSeconds!, 10, accuracy: 1e-9)
        // Multi-core: 25 s CPU in 10 s → 250 %.
        let third = tracker.update(serviceID: "gui/501/a", sample: sample(cpu: 31_000_000_000), monotonicNanos: 120_000_000_000)
        XCTAssertEqual(third.cpuPercent!, 250, accuracy: 1e-9)
    }

    func testPIDChangeAndPIDReuseResetInsteadOfSpikeOrZero() {
        var tracker = CPUDeltaTracker(maxGap: 25)
        _ = tracker.update(serviceID: "s", sample: sample(10, cpu: 50_000_000_000), monotonicNanos: 0)
        // New PID with a small counter must not produce a negative or zero reading.
        XCTAssertEqual(tracker.update(serviceID: "s", sample: sample(11, cpu: 1_000), monotonicNanos: 10_000_000_000).quality, .reset)
        // Same PID reused by a different process (different start identity) is also a reset, even with a larger counter.
        XCTAssertEqual(tracker.update(serviceID: "s", sample: sample(11, start: ProcessStartID(seconds: 1_800_000_000, microseconds: 0), cpu: 90_000_000_000), monotonicNanos: 20_000_000_000).quality, .reset)
        let next = tracker.update(serviceID: "s", sample: sample(11, start: ProcessStartID(seconds: 1_800_000_000, microseconds: 0), cpu: 91_000_000_000), monotonicNanos: 30_000_000_000)
        XCTAssertEqual(next.quality, .valid)
        XCTAssertEqual(next.cpuPercent!, 10, accuracy: 1e-9)
    }

    func testGapAndBackwardsCounterGiveNil() {
        var tracker = CPUDeltaTracker(maxGap: 25)
        _ = tracker.update(serviceID: "s", sample: sample(cpu: 0), monotonicNanos: 0)
        let gap = tracker.update(serviceID: "s", sample: sample(cpu: 1_000_000_000), monotonicNanos: 3_600_000_000_000) // sleep / missed ticks
        XCTAssertEqual(gap.quality, .gap); XCTAssertNil(gap.cpuPercent)
        let backwards = tracker.update(serviceID: "s", sample: sample(cpu: 10), monotonicNanos: 3_610_000_000_000)
        XCTAssertEqual(backwards.quality, .reset); XCTAssertNil(backwards.cpuPercent)
        let sameTime = tracker.update(serviceID: "s", sample: sample(cpu: 20), monotonicNanos: 3_610_000_000_000)
        XCTAssertEqual(sameTime.quality, .gap)
        tracker.markGap()
        XCTAssertEqual(tracker.update(serviceID: "s", sample: sample(cpu: 30), monotonicNanos: 3_620_000_000_000).quality, .first)
        tracker.forget(serviceID: "s")
        XCTAssertEqual(tracker.update(serviceID: "s", sample: sample(cpu: 40), monotonicNanos: 3_630_000_000_000).quality, .first)
    }

    func testOneMinuteWindowIsIntervalWeightedAndClipped() {
        var window = CPUWindow(window: 60)
        let s: UInt64 = 1_000_000_000
        window.add(serviceID: "a", cpuPercent: 100, intervalSeconds: 10, monotonicNanos: 100 * s)  // (90,100]
        window.add(serviceID: "a", cpuPercent: 0, intervalSeconds: 30, monotonicNanos: 130 * s)    // (100,130]
        let summary = window.summary(serviceID: "a", now: 130 * s)
        XCTAssertEqual(summary.average!, 1_000.0 / 40.0, accuracy: 1e-9) // 100×10 + 0×30 over 40 s, not the plain mean 50
        XCTAssertEqual(summary.max, 100)
        XCTAssertEqual(summary.coverage, 40, accuracy: 1e-9)
        // At t=155 the window starts at 95: the first interval is clipped to 5 s.
        let later = window.summary(serviceID: "a", now: 155 * s)
        XCTAssertEqual(later.coverage, 35, accuracy: 1e-9)
        XCTAssertEqual(later.average!, 500.0 / 35.0, accuracy: 1e-9)
        XCTAssertNil(window.summary(serviceID: "a", now: 500 * s).average)
        XCTAssertNil(window.summary(serviceID: "none", now: 500 * s).average)
    }

    func testDarwinSamplerMatchesOwnProcessCPUClock() throws {
        // Bounded self-process smoke test: catches a Mach timebase error (e.g. ×41) without touching other processes.
        let sampler = DarwinProcessSampler()
        let before = try XCTUnwrap(sampler.sample(pid: getpid()))
        let clockBefore = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 120_000_000
        var sink: UInt64 = 0
        while clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline { sink &+= UInt64.random(in: 0...3) }
        let after = try XCTUnwrap(sampler.sample(pid: getpid()))
        let clockDelta = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - clockBefore)
        let samplerDelta = Double(after.cpuNanoseconds - before.cpuNanoseconds)
        XCTAssertGreaterThan(sink, 0)
        XCTAssertEqual(before.start, after.start)
        XCTAssertGreaterThan(after.rssBytes, 1_000_000)
        XCTAssertGreaterThan(clockDelta, 50_000_000)
        let ratio = samplerDelta / clockDelta
        XCTAssertTrue((0.5...2.0).contains(ratio), "sampler/clock CPU ratio \(ratio)")
    }

    func testDarwinSamplerReturnsNilForMissingProcess() {
        XCTAssertNil(DarwinProcessSampler().sample(pid: 0))
        XCTAssertNil(DarwinProcessSampler().sample(pid: 99_999_999))
    }
}

final class MonitoringModelTests: XCTestCase {
    let server = ServerID(UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!)

    func testServiceKeyKeepsLaunchctlTargetAndParsesLegacyIDs() {
        let key = ServiceKey(serverID: server, domain: "gui/501", label: "com.example.job")
        XCTAssertEqual(key.serviceID, "gui/501/com.example.job")
        XCTAssertEqual(key.id, "00000000-0000-0000-0000-0000000000AA|gui/501/com.example.job")
        XCTAssertEqual(ServiceKey(serverID: server, serviceID: "gui/501/com.example.job"), key)
        XCTAssertEqual(ServiceKey(serverID: server, serviceID: "system/com.example.daemon")?.domain, "system")
        XCTAssertEqual(ServiceKey(serverID: server, serviceID: "gui/501/a/b")?.label, "a/b")
        XCTAssertNil(ServiceKey(serverID: server, serviceID: "gui/501/"))
        XCTAssertNil(ServiceKey(serverID: server, serviceID: "com.example.job"))
        XCTAssertNil(ServiceKey(serverID: server, serviceID: "gui//x"))
        let service = runningService("com.example.job", pid: 1)
        XCTAssertEqual(ServiceSnapshot(service: service, metrics: nil).key(on: server).serviceID, service.id)
    }

    func testUnknownSortsLastInBothDirectionsWithStableTies() {
        let values: [(String, Double?)] = [("b", nil), ("a", 5), ("c", 1), ("d", nil), ("e", 5)]
        let ascending = MetricMath.sorted(values, ascending: true, value: { $0.1 }, tieBreak: { $0.0 }).map(\.0)
        let descending = MetricMath.sorted(values, ascending: false, value: { $0.1 }, tieBreak: { $0.0 }).map(\.0)
        XCTAssertEqual(ascending, ["c", "a", "e", "b", "d"])
        XCTAssertEqual(descending, ["a", "e", "c", "b", "d"])
        XCTAssertEqual(MetricMath.compareUnknownLast(nil, 0, ascending: false), .orderedDescending)
        XCTAssertEqual(MetricMath.compareUnknownLast(0, nil, ascending: true), .orderedAscending)
    }

    func testWeightedAverageSkipsUnknownAndUsesDurations() {
        let t = Date(timeIntervalSince1970: 0)
        let points = [
            MetricPoint(start: t, end: t.addingTimeInterval(10), cpuPercent: 50, cpuMaxPercent: 50, rssBytes: nil, rssMaxBytes: nil, samples: 1, validCPUSamples: 1, pid: 1, quality: .valid),
            MetricPoint(start: t.addingTimeInterval(10), end: t.addingTimeInterval(15), cpuPercent: 100, cpuMaxPercent: 100, rssBytes: nil, rssMaxBytes: nil, samples: 1, validCPUSamples: 1, pid: 1, quality: .valid),
            MetricPoint(start: t.addingTimeInterval(15), end: t.addingTimeInterval(500), cpuPercent: nil, cpuMaxPercent: nil, rssBytes: nil, rssMaxBytes: nil, samples: 1, validCPUSamples: 0, pid: 1, quality: .gap),
        ]
        XCTAssertEqual(MetricMath.weightedCPUAverage(points)!, 1_000.0 / 15.0, accuracy: 1e-9)
        XCTAssertNil(MetricMath.weightedCPUAverage(Array(points.suffix(1))))
    }

    func testSnapshotDropsPathLogsAndRoundTripsState() throws {
        let failed = Service(label: "x.failed", domain: "gui/501", path: "/private/def.plist", runtime: RuntimeEntry(pid: nil, exit: -9), logs: ["/private/x.log"])
        let snapshot = ServiceSnapshot(service: failed, metrics: nil)
        XCTAssertEqual(snapshot.state, .failed)
        XCTAssertTrue(snapshot.hasDefinition)
        let json = String(decoding: try MonitorJSON.encoder().encode(snapshot), as: UTF8.self)
        XCTAssertFalse(json.contains("/private"))
        XCTAssertFalse(json.contains("\"path\""))
        XCTAssertFalse(json.contains("\"logs\""))
        let rebuilt = Service(snapshot: snapshot)
        XCTAssertEqual(rebuilt.state, .failed)
        XCTAssertEqual(rebuilt.runtime?.termination, .signal(9))
        XCTAssertNil(rebuilt.path); XCTAssertTrue(rebuilt.logs.isEmpty)
        for state in [RunState.running, .waiting, .scheduled, .stopped, .failed, .unknown] { XCTAssertEqual(MonitorRunState(state).runState, state) }
        let unobserved = Service(label: "y", domain: "system", observed: false)
        XCTAssertEqual(Service(snapshot: ServiceSnapshot(service: unobserved, metrics: nil)).state, .unknown)
        let stopped = Service(label: "z", domain: "gui/501")
        XCTAssertEqual(Service(snapshot: ServiceSnapshot(service: stopped, metrics: nil)).state, .stopped)
    }

    func testStalenessRule() {
        let now = Date(timeIntervalSince1970: 1_000)
        func snapshot(_ state: CollectionState, observed: Date?) -> MonitorSnapshot {
            MonitorSnapshot(serverID: server, collectorSessionID: CollectorSessionID(), sequence: 1, observedAt: observed, generatedAt: now,
                            collection: CollectionStatus(state: state, lastAttemptAt: now, lastSuccessAt: observed, consecutiveFailures: 0, lastError: nil),
                            store: StoreStatus(available: true, lastError: nil, lastWriteAt: nil, rawRetentionSeconds: 1, aggregateRetentionSeconds: 1, maxRawRows: 1, maxAggregateRows: 1),
                            services: [], definitionWarnings: 0, emptyDefinitions: 0)
        }
        XCTAssertFalse(snapshot(.ok, observed: now.addingTimeInterval(-29)).isStale(sampleInterval: 10, now: now))
        XCTAssertTrue(snapshot(.ok, observed: now.addingTimeInterval(-31)).isStale(sampleInterval: 10, now: now))
        XCTAssertTrue(snapshot(.failed, observed: now).isStale(sampleInterval: 10, now: now))
        XCTAssertTrue(snapshot(.ok, observed: nil).isStale(sampleInterval: 10, now: now))
    }
}
