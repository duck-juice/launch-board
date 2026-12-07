import Foundation
import Darwin

/// One kernel reading of a main PID. `cpuNanoseconds` is cumulative user+system time.
public struct ProcessSample: Equatable, Sendable {
    public let pid: Int32
    public let start: ProcessStartID
    public let cpuNanoseconds: UInt64
    public let rssBytes: UInt64
    public init(pid: Int32, start: ProcessStartID, cpuNanoseconds: UInt64, rssBytes: UInt64) {
        self.pid = pid; self.start = start; self.cpuNanoseconds = cpuNanoseconds; self.rssBytes = rssBytes
    }
}

public protocol ProcessSampling: Sendable {
    /// nil when the process is gone or not readable by this user.
    func sample(pid: Int32) -> ProcessSample?
}

/// Reads `proc_pidinfo` directly; no `ps` subprocess. Only the main PID, never children.
public struct DarwinProcessSampler: ProcessSampling {
    private let numer: UInt64
    private let denom: UInt64
    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        numer = UInt64(max(info.numer, 1)); denom = UInt64(max(info.denom, 1))
    }
    public func sample(pid: Int32) -> ProcessSample? {
        guard pid > 0, let before = startID(pid) else { return nil }
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size) == size else { return nil }
        // A PID reused between the two calls would mix two processes; require the same start identity around the read.
        guard let after = startID(pid), after == before else { return nil }
        // Task times are Mach absolute-time units (not nanoseconds on Apple silicon).
        let ticks = task.pti_total_user &+ task.pti_total_system
        let nanos = ticks.multipliedReportingOverflow(by: numer)
        let cpu = nanos.overflow ? (ticks / denom) * numer : nanos.partialValue / denom
        return ProcessSample(pid: pid, start: before, cpuNanoseconds: cpu, rssBytes: task.pti_resident_size)
    }
    private func startID(_ pid: Int32) -> ProcessStartID? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessStartID(seconds: Int64(info.pbi_start_tvsec), microseconds: Int32(truncatingIfNeeded: info.pbi_start_tvusec))
    }
}

public enum MonotonicClock {
    /// Nanoseconds that keep advancing during sleep (Darwin CLOCK_MONOTONIC), so a sleep shows up as a gap instead of a short interval.
    public static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }
}

public struct CPUReading: Equatable, Sendable {
    public let cpuPercent: Double?
    public let quality: CPUSampleQuality
    public let intervalSeconds: Double?
}

/// Interval CPU from cumulative CPU deltas over monotonic time, keyed by `Service.id`.
/// First sample, PID/start change, backwards counters and intervals beyond `maxGap` give nil, never 0 or a spike.
public struct CPUDeltaTracker: Sendable {
    public let maxGap: TimeInterval
    private struct Previous: Sendable { let pid: Int32; let start: ProcessStartID; let cpu: UInt64; let monotonic: UInt64 }
    private var previous: [String: Previous] = [:]
    public init(maxGap: TimeInterval) { self.maxGap = maxGap }
    public mutating func update(serviceID: String, sample: ProcessSample, monotonicNanos: UInt64) -> CPUReading {
        defer { previous[serviceID] = Previous(pid: sample.pid, start: sample.start, cpu: sample.cpuNanoseconds, monotonic: monotonicNanos) }
        guard let last = previous[serviceID] else { return CPUReading(cpuPercent: nil, quality: .first, intervalSeconds: nil) }
        guard last.pid == sample.pid, last.start == sample.start else { return CPUReading(cpuPercent: nil, quality: .reset, intervalSeconds: nil) }
        guard monotonicNanos > last.monotonic else { return CPUReading(cpuPercent: nil, quality: .gap, intervalSeconds: nil) }
        let elapsed = monotonicNanos - last.monotonic
        let seconds = Double(elapsed) / 1e9
        guard seconds <= maxGap else { return CPUReading(cpuPercent: nil, quality: .gap, intervalSeconds: seconds) }
        guard sample.cpuNanoseconds >= last.cpu else { return CPUReading(cpuPercent: nil, quality: .reset, intervalSeconds: seconds) }
        let percent = Double(sample.cpuNanoseconds - last.cpu) / Double(elapsed) * 100
        return CPUReading(cpuPercent: percent, quality: .valid, intervalSeconds: seconds)
    }
    /// The process could not be read; the next readable sample starts over.
    public mutating func forget(serviceID: String) { previous[serviceID] = nil }
    /// A whole tick failed (launchctl error, sleep): every next sample is a first sample.
    public mutating func markGap() { previous.removeAll() }
    public mutating func retain(_ ids: Set<String>) { previous = previous.filter { ids.contains($0.key) } }
}

/// Rolling window of valid interval CPU values per service for the 1 minute average/max.
public struct CPUWindow: Sendable {
    public let window: TimeInterval
    private struct Entry: Sendable { let end: UInt64; let seconds: Double; let cpu: Double }
    private var entries: [String: [Entry]] = [:]
    public init(window: TimeInterval = 60) { self.window = window }
    public mutating func add(serviceID: String, cpuPercent: Double, intervalSeconds: Double, monotonicNanos: UInt64) {
        guard intervalSeconds > 0 else { return }
        entries[serviceID, default: []].append(Entry(end: monotonicNanos, seconds: intervalSeconds, cpu: cpuPercent))
    }
    /// Interval-weighted average, max and measured seconds inside (now - window, now]. Intervals are clipped at the window start.
    public mutating func summary(serviceID: String, now: UInt64) -> (average: Double?, max: Double?, coverage: Double) {
        let windowStart = Double(now) / 1e9 - window
        var kept: [Entry] = []
        var weighted = 0.0, covered = 0.0
        var peak: Double?
        for entry in entries[serviceID] ?? [] {
            let end = Double(entry.end) / 1e9
            guard end > windowStart else { continue }
            kept.append(entry)
            let clipped = end - max(end - entry.seconds, windowStart)
            guard clipped > 0 else { continue }
            weighted += entry.cpu * clipped; covered += clipped
            peak = max(peak ?? entry.cpu, entry.cpu)
        }
        entries[serviceID] = kept.isEmpty ? nil : kept
        return (covered > 0 ? weighted / covered : nil, peak, covered)
    }
    public mutating func retain(_ ids: Set<String>) { entries = entries.filter { ids.contains($0.key) } }
}
