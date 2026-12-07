import Foundation

/// Deterministic synthetic services for `launchboard-collector --fixture`, UI previews and black-box tests.
/// Never runs launchctl, ServiceLoader or proc_pidinfo; labels are clearly synthetic.
public enum MonitorFixture {
    public static let domain = "gui/501"
    /// pid, CPU load (1 core = 1.0) and RSS. The restarting service gets a new PID/start every `restartEvery` ticks.
    struct Spec: Sendable { let label: String; let pid: Int?; let exit: Int; let load: Double; let rss: UInt64; let scheduled: Bool }
    static let specs: [Spec] = [
        Spec(label: "dev.launchboard.fixture.busy", pid: 90_001, exit: 0, load: 0.5, rss: 256 << 20, scheduled: false),
        Spec(label: "dev.launchboard.fixture.idle", pid: 90_002, exit: 0, load: 0.01, rss: 24 << 20, scheduled: false),
        Spec(label: "dev.launchboard.fixture.restarting", pid: 90_003, exit: 0, load: 0.2, rss: 64 << 20, scheduled: false),
        Spec(label: "dev.launchboard.fixture.failed", pid: nil, exit: 78, load: 0, rss: 0, scheduled: false),
        Spec(label: "dev.launchboard.fixture.nightly", pid: nil, exit: 0, load: 0, rss: 0, scheduled: true),
    ]
}

/// Synthetic observer. Restarting service: PID changes every `restartEvery` observations.
public final class FixtureObserver: ServiceObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    public let restartEvery: Int
    public init(restartEvery: Int = 30) { self.restartEvery = max(restartEvery, 1) }
    public func observe() throws -> ObservedServices {
        lock.lock(); count += 1; let generation = count / restartEvery; lock.unlock()
        let services = MonitorFixture.specs.map { spec -> Service in
            var pid = spec.pid
            if spec.label.hasSuffix(".restarting"), let base = pid { pid = base + generation * 10 }
            return Service(label: spec.label, domain: MonitorFixture.domain, path: "/fixture/\(spec.label).plist", runtime: RuntimeEntry(pid: pid, exit: spec.exit),
                           scheduled: spec.scheduled, logs: ["/fixture/\(spec.label).log"])
        }
        return ObservedServices(services: services, definitionWarnings: 0, emptyDefinitions: 0)
    }
}

/// Synthetic sampler: cumulative CPU grows at each service's load over monotonic time since the process "started".
public final class FixtureSampler: ProcessSampling, @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [Int32: UInt64] = [:]
    private let clock: @Sendable () -> UInt64
    public init(clock: @escaping @Sendable () -> UInt64 = MonotonicClock.now) { self.clock = clock }
    public func sample(pid: Int32) -> ProcessSample? {
        let base = pid >= 90_003 && (pid - 90_003) % 10 == 0 ? 90_003 : pid
        guard let spec = MonitorFixture.specs.first(where: { $0.pid == Int(base) }) else { return nil }
        let now = clock()
        lock.lock(); let start = starts[pid] ?? now; starts[pid] = start; lock.unlock()
        let cpu = UInt64(Double(now - start) * spec.load)
        return ProcessSample(pid: pid, start: ProcessStartID(seconds: Int64(start / 1_000_000_000), microseconds: Int32((start / 1_000) % 1_000_000)),
                             cpuNanoseconds: cpu, rssBytes: spec.rss)
    }
}
