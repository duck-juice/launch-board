import Foundation

/// One plotted sample. `value == nil` marks a sample the collector recorded as missing (sleep, failed read, first sample, PID change).
struct ChartPoint: Equatable {
    let date: Date
    let value: Double?
}

/// Splits a series into runs that may be joined by a line. A run ends at a missing value or at a time jump
/// larger than `maxGap`, so the chart never draws a line across a period that was not measured.
enum ChartSegmenter {
    struct Segment: Equatable, Identifiable {
        let id: Int
        let points: [(date: Date, value: Double)]
        static func == (lhs: Segment, rhs: Segment) -> Bool {
            lhs.id == rhs.id && lhs.points.map(\.date) == rhs.points.map(\.date) && lhs.points.map(\.value) == rhs.points.map(\.value)
        }
    }
    static func segments(_ points: [ChartPoint], maxGap: TimeInterval) -> [Segment] {
        var result: [Segment] = []
        var current: [(date: Date, value: Double)] = []
        func close() { if !current.isEmpty { result.append(Segment(id: result.count, points: current)); current = [] } }
        for point in points.sorted(by: { $0.date < $1.date }) {
            guard let value = point.value else { close(); continue }
            if let last = current.last, point.date.timeIntervalSince(last.date) > maxGap { close() }
            current.append((point.date, value))
        }
        close()
        return result
    }
    /// Unmeasured spans between segments and around missing samples, for shading. Spans shorter than `maxGap` are not gaps.
    static func gaps(_ points: [ChartPoint], maxGap: TimeInterval) -> [ClosedRange<Date>] {
        let segments = segments(points, maxGap: maxGap)
        guard segments.count > 1 else { return [] }
        return zip(segments, segments.dropFirst()).compactMap { left, right in
            guard let end = left.points.last?.date, let start = right.points.first?.date, end < start else { return nil }
            return end...start
        }
    }
}

enum MetricFormat {
    /// CPU where one fully busy core is 100%.
    static func cpu(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f%%", min(max(value, 0), 1_000_000))
    }
    /// Binary units like Activity Monitor (1 MB = 1,048,576 bytes). Formatted directly: ByteCountFormatter's memory style
    /// returned "0KB" for some hundreds-of-MB values on macOS 27.
    static func memory(bytes: Double?) -> String {
        guard let bytes, bytes.isFinite, bytes >= 0, bytes < 1e18 else { return "—" }
        let mb = bytes / 1_048_576
        return mb >= 1024 ? String(format: "%.2f GB", mb / 1024) : String(format: "%.1f MB", mb)
    }
    /// Whole seconds for display, bounded so a non-finite or extreme value from the wire can never trap.
    static func wholeSeconds(_ value: Double?) -> Int? {
        guard let value, value.isFinite else { return nil }
        return Int(min(max(value.rounded(), -315_360_000), 315_360_000))
    }
    /// Whole percent 0…100 for coverage-style ratios.
    static func percent(_ ratio: Double) -> Int { ratio.isFinite ? Int((min(max(ratio, 0), 1) * 100).rounded()) : 0 }
    static func age(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "기록 없음" }
        let seconds = max(0, wholeSeconds(now.timeIntervalSince(date)) ?? 0)
        if seconds < 60 { return "\(seconds)초 전" }
        if seconds < 3600 { return "\(seconds / 60)분 전" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
