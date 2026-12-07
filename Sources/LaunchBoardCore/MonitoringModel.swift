import Foundation

// Public DTOs shared by the collector, CLI, SSH bridge and GUI.
// Snapshots never carry definition paths, log paths, environment values or plist contents.

/// Persistent identity of one monitored Mac account. Independent of host name or address.
public struct ServerID: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    public let rawValue: UUID
    public init(_ rawValue: UUID) { self.rawValue = rawValue }
    public init?(_ string: String) { guard let uuid = UUID(uuidString: string) else { return nil }; rawValue = uuid }
    public var description: String { rawValue.uuidString }
    public static func < (lhs: ServerID, rhs: ServerID) -> Bool { lhs.rawValue.uuidString < rhs.rawValue.uuidString }
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let uuid = UUID(uuidString: text) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid server ID")) }
        rawValue = uuid
    }
    public func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(rawValue.uuidString) }
}

/// Identity of one collector process run. A new value after every collector start.
public struct CollectorSessionID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public var description: String { rawValue.uuidString }
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let uuid = UUID(uuidString: text) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid session ID")) }
        rawValue = uuid
    }
    public func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(rawValue.uuidString) }
}

/// Server-scoped service identity. `serviceID` stays the launchctl target (`Service.id`); `id` is for rows, favorites and selection.
public struct ServiceKey: Hashable, Codable, Sendable, Comparable, Identifiable {
    public let serverID: ServerID
    public let domain: String
    public let label: String
    public init(serverID: ServerID, domain: String, label: String) { self.serverID = serverID; self.domain = domain; self.label = label }
    /// Parses a legacy `Service.id` such as "gui/501/com.example.job" or "system/com.example.job".
    public init?(serverID: ServerID, serviceID: String) {
        let parts = serviceID.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let domainParts: Int
        switch parts.first {
        case "gui", "user", "pid", "login": domainParts = 2
        case "system": domainParts = 1
        default: return nil
        }
        guard parts.count > domainParts, parts[..<domainParts].allSatisfy({ !$0.isEmpty }) else { return nil }
        let label = parts[domainParts...].joined(separator: "/")
        guard !label.isEmpty else { return nil }
        self.init(serverID: serverID, domain: parts[..<domainParts].joined(separator: "/"), label: label)
    }
    public var serviceID: String { domain + "/" + label }
    public var id: String { serverID.description + "|" + serviceID }
    public static func < (lhs: ServiceKey, rhs: ServiceKey) -> Bool { lhs.serverID != rhs.serverID ? lhs.serverID < rhs.serverID : lhs.serviceID < rhs.serviceID }
}

public struct ServerIdentity: Codable, Sendable, Equatable {
    public let serverID: ServerID
    /// Display only; never used to decide identity.
    public let hostName: String
    public let userName: String
    public let uid: UInt32
    public let domain: String
    /// `launchctl managername` of the collector ("Aqua" in a GUI login session); nil when unknown.
    public let launchdSession: String?
    public let osVersion: String
    public init(serverID: ServerID, hostName: String, userName: String, uid: UInt32, domain: String, launchdSession: String?, osVersion: String) {
        self.serverID = serverID; self.hostName = hostName; self.userName = userName; self.uid = uid; self.domain = domain; self.launchdSession = launchdSession; self.osVersion = osVersion
    }
}

public struct CollectorSessionInfo: Codable, Sendable, Equatable {
    public let sessionID: CollectorSessionID
    public let startedAt: Date
    public let version: String
    public let pid: Int32
    public let sampleIntervalSeconds: Double
    public init(sessionID: CollectorSessionID, startedAt: Date, version: String, pid: Int32, sampleIntervalSeconds: Double) {
        self.sessionID = sessionID; self.startedAt = startedAt; self.version = version; self.pid = pid; self.sampleIntervalSeconds = sampleIntervalSeconds
    }
}

public struct MonitorHello: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let minimumProtocolVersion: Int
    public let server: ServerIdentity
    public let collector: CollectorSessionInfo
    public let capabilities: [String]
    public let readOnly: Bool
    public init(protocolVersion: Int = MonitorProtocol.version, minimumProtocolVersion: Int = MonitorProtocol.minimumVersion, server: ServerIdentity,
                collector: CollectorSessionInfo, capabilities: [String] = MonitorProtocol.capabilities, readOnly: Bool = true) {
        self.protocolVersion = protocolVersion; self.minimumProtocolVersion = minimumProtocolVersion; self.server = server
        self.collector = collector; self.capabilities = capabilities; self.readOnly = readOnly
    }
}

public enum MonitorRunState: String, Codable, Sendable, CaseIterable {
    case running, waiting, scheduled, notLoaded, failed, unknown
    public init(_ state: RunState) {
        switch state {
        case .running: self = .running
        case .waiting: self = .waiting
        case .scheduled: self = .scheduled
        case .stopped: self = .notLoaded
        case .failed: self = .failed
        case .unknown: self = .unknown
        }
    }
    public var runState: RunState {
        switch self {
        case .running: return .running
        case .waiting: return .waiting
        case .scheduled: return .scheduled
        case .notLoaded: return .stopped
        case .failed: return .failed
        case .unknown: return .unknown
        }
    }
}

/// Why an interval CPU value is present or missing. Only `.valid` carries a number; the others are never shown as 0.
public enum CPUSampleQuality: String, Codable, Sendable {
    case valid, first, gap, reset, unavailable
}

/// Process start time (kernel `pbi_start_tvsec/usec`). Together with the PID it tells a reused PID apart.
public struct ProcessStartID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let seconds: Int64
    public let microseconds: Int32
    public init(seconds: Int64, microseconds: Int32) { self.seconds = seconds; self.microseconds = microseconds }
    public var description: String { "\(seconds).\(microseconds)" }
}

public struct ServiceMetrics: Codable, Sendable, Equatable {
    public let pid: Int32
    public let processStart: ProcessStartID?
    public let sampledAt: Date
    /// Interval CPU: cumulative CPU time delta / monotonic time delta. One core = 100.
    public let cpuPercent: Double?
    public let cpuQuality: CPUSampleQuality
    public let intervalSeconds: Double?
    public let rssBytes: UInt64?
    public let cpuAverage1m: Double?
    public let cpuMax1m: Double?
    public let cpuCoverage1mSeconds: Double
    public init(pid: Int32, processStart: ProcessStartID?, sampledAt: Date, cpuPercent: Double?, cpuQuality: CPUSampleQuality, intervalSeconds: Double?,
                rssBytes: UInt64?, cpuAverage1m: Double?, cpuMax1m: Double?, cpuCoverage1mSeconds: Double) {
        self.pid = pid; self.processStart = processStart; self.sampledAt = sampledAt; self.cpuPercent = cpuPercent; self.cpuQuality = cpuQuality
        self.intervalSeconds = intervalSeconds; self.rssBytes = rssBytes; self.cpuAverage1m = cpuAverage1m; self.cpuMax1m = cpuMax1m
        self.cpuCoverage1mSeconds = cpuCoverage1mSeconds
    }
}

public struct ServiceSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let domain: String
    public let label: String
    public let state: MonitorRunState
    public let observed: Bool
    public let pid: Int?
    public let lastExitStatus: Int?
    public let scheduled: Bool
    public let hasDefinition: Bool
    /// Optional source category; older collectors omit it. No definition path crosses IPC.
    public let origin: ServiceOrigin?
    /// Optional four-way source with evidence (0.3.3+). Older clients ignore the key and keep using `origin`;
    /// newer clients show snapshots without it as unclassified from an older collector.
    public let provenance: ServiceProvenance?
    /// Optional for compatibility with collectors before 0.3.0. Empty means none observed, nil means unknown.
    public let tcpListeners: [TCPListener]?
    public let metrics: ServiceMetrics?
    public var serviceID: String { domain + "/" + label }
    public var id: String { serviceID }
    public func key(on server: ServerID) -> ServiceKey { ServiceKey(serverID: server, domain: domain, label: label) }
    public init(domain: String, label: String, state: MonitorRunState, observed: Bool, pid: Int?, lastExitStatus: Int?, scheduled: Bool, hasDefinition: Bool, metrics: ServiceMetrics?, tcpListeners: [TCPListener]? = nil, origin: ServiceOrigin? = nil, provenance: ServiceProvenance? = nil) {
        self.domain = domain; self.label = label; self.state = state; self.observed = observed; self.pid = pid; self.lastExitStatus = lastExitStatus
        self.scheduled = scheduled; self.hasDefinition = hasDefinition; self.metrics = metrics
        self.tcpListeners = tcpListeners
        self.origin = origin
        self.provenance = provenance
    }
    /// Drops path, logs and demo names; only observation fields cross the boundary.
    public init(service: Service, metrics: ServiceMetrics?) {
        self.init(domain: service.domain, label: service.label, state: MonitorRunState(service.state), observed: service.observed, pid: service.runtime?.pid,
                  lastExitStatus: service.runtime?.exit, scheduled: service.scheduled, hasDefinition: service.path != nil, metrics: metrics, tcpListeners: service.tcpListeners, origin: service.origin,
                  provenance: service.provenance)
    }
}

extension Service {
    /// Rebuilds a display `Service` from a snapshot. Path and logs stay empty: snapshot rows are never controllable or log-readable.
    /// `cpu` receives the interval CPU (not the ps decaying average) and `memoryMB` the RSS.
    public init(snapshot: ServiceSnapshot) {
        let runtime: RuntimeEntry? = (!snapshot.observed || snapshot.state == .notLoaded) ? nil : RuntimeEntry(pid: snapshot.pid, exit: snapshot.lastExitStatus ?? 0)
        self.init(label: snapshot.label, domain: snapshot.domain, runtime: runtime, observed: snapshot.observed, scheduled: snapshot.scheduled)
        cpu = snapshot.metrics?.cpuPercent
        memoryMB = snapshot.metrics?.rssBytes.map { Double($0) / 1_048_576 }
        tcpListeners = snapshot.tcpListeners
        origin = snapshot.origin ?? .unknown
        // An oversized or malformed provenance degrades to unclassified for that row; it never rejects the whole server.
        provenance = snapshot.provenance?.displayable ?? .legacy(snapshot.origin)
    }
}

public enum CollectionState: String, Codable, Sendable { case starting, ok, failed, notGUISession }

public struct CollectionStatus: Codable, Sendable, Equatable {
    public let state: CollectionState
    public let lastAttemptAt: Date?
    public let lastSuccessAt: Date?
    public let consecutiveFailures: Int
    public let lastError: String?
    public init(state: CollectionState, lastAttemptAt: Date?, lastSuccessAt: Date?, consecutiveFailures: Int, lastError: String?) {
        self.state = state; self.lastAttemptAt = lastAttemptAt; self.lastSuccessAt = lastSuccessAt; self.consecutiveFailures = consecutiveFailures; self.lastError = lastError
    }
}

public struct StoreStatus: Codable, Sendable, Equatable {
    public let available: Bool
    public let lastError: String?
    public let lastWriteAt: Date?
    public let rawRetentionSeconds: Double
    public let aggregateRetentionSeconds: Double
    public let maxRawRows: Int
    public let maxAggregateRows: Int
    /// Hard database size budget (SQLite max_page_count). Retention can be shorter than nominal when this or a row cap is reached first.
    public let maxDatabaseBytes: Int64?
    public init(available: Bool, lastError: String?, lastWriteAt: Date?, rawRetentionSeconds: Double, aggregateRetentionSeconds: Double, maxRawRows: Int, maxAggregateRows: Int,
                maxDatabaseBytes: Int64? = nil) {
        self.available = available; self.lastError = lastError; self.lastWriteAt = lastWriteAt; self.rawRetentionSeconds = rawRetentionSeconds
        self.aggregateRetentionSeconds = aggregateRetentionSeconds; self.maxRawRows = maxRawRows; self.maxAggregateRows = maxAggregateRows; self.maxDatabaseBytes = maxDatabaseBytes
    }
}

public struct MonitorSnapshot: Codable, Sendable, Equatable {
    public let serverID: ServerID
    public let collectorSessionID: CollectorSessionID
    public let sequence: UInt64
    public let observedAt: Date?
    public let generatedAt: Date
    public let collection: CollectionStatus
    public let store: StoreStatus
    public let services: [ServiceSnapshot]
    public let definitionWarnings: Int
    public let emptyDefinitions: Int
    public let metricScope: String
    public init(serverID: ServerID, collectorSessionID: CollectorSessionID, sequence: UInt64, observedAt: Date?, generatedAt: Date, collection: CollectionStatus,
                store: StoreStatus, services: [ServiceSnapshot], definitionWarnings: Int, emptyDefinitions: Int, metricScope: String = "mainPID") {
        self.serverID = serverID; self.collectorSessionID = collectorSessionID; self.sequence = sequence; self.observedAt = observedAt; self.generatedAt = generatedAt
        self.collection = collection; self.store = store; self.services = services; self.definitionWarnings = definitionWarnings; self.emptyDefinitions = emptyDefinitions
        self.metricScope = metricScope
    }
    /// Age of the last successful observation on the server's own clock (immune to client/server clock skew).
    public var observationAge: TimeInterval? { observedAt.map { generatedAt.timeIntervalSince($0) } }
    /// Stale when collection is not ok or the last success is older than three sample intervals.
    /// `now` nil (default) judges on the server clock via `generatedAt`; pass a time only for same-clock (local) checks.
    public func isStale(sampleInterval: TimeInterval, now: Date? = nil) -> Bool {
        guard collection.state == .ok, let observedAt else { return true }
        return (now ?? generatedAt).timeIntervalSince(observedAt) > 3 * sampleInterval
    }
}

public enum HistoryResolution: String, Codable, Sendable { case auto, raw, minute }

public struct HistoryQuery: Codable, Sendable, Equatable {
    public static let defaultMaxPoints = 2_000
    public static let maxPointsLimit = 10_000
    public var domain: String
    public var label: String
    public var since: Date
    public var until: Date?
    public var resolution: HistoryResolution
    public var maxPoints: Int?
    public init(domain: String, label: String, since: Date, until: Date? = nil, resolution: HistoryResolution = .auto, maxPoints: Int? = nil) {
        self.domain = domain; self.label = label; self.since = since; self.until = until; self.resolution = resolution; self.maxPoints = maxPoints
    }
}

public struct MetricPoint: Codable, Sendable, Equatable {
    public let start: Date
    public let end: Date
    public let cpuPercent: Double?
    public let cpuMaxPercent: Double?
    public let rssBytes: UInt64?
    public let rssMaxBytes: UInt64?
    public let samples: Int
    public let validCPUSamples: Int
    public let pid: Int32?
    public let quality: CPUSampleQuality?
    public init(start: Date, end: Date, cpuPercent: Double?, cpuMaxPercent: Double?, rssBytes: UInt64?, rssMaxBytes: UInt64?, samples: Int, validCPUSamples: Int, pid: Int32?, quality: CPUSampleQuality?) {
        self.start = start; self.end = end; self.cpuPercent = cpuPercent; self.cpuMaxPercent = cpuMaxPercent; self.rssBytes = rssBytes; self.rssMaxBytes = rssMaxBytes
        self.samples = samples; self.validCPUSamples = validCPUSamples; self.pid = pid; self.quality = quality
    }
}

public struct MetricHistory: Codable, Sendable, Equatable {
    public let serverID: ServerID
    public let domain: String
    public let label: String
    public let resolution: HistoryResolution
    public let since: Date
    public let until: Date
    public let points: [MetricPoint]
    public let truncated: Bool
    public let rawRetentionSeconds: Double
    public let aggregateRetentionSeconds: Double
    public init(serverID: ServerID, domain: String, label: String, resolution: HistoryResolution, since: Date, until: Date, points: [MetricPoint], truncated: Bool,
                rawRetentionSeconds: Double, aggregateRetentionSeconds: Double) {
        self.serverID = serverID; self.domain = domain; self.label = label; self.resolution = resolution; self.since = since; self.until = until
        self.points = points; self.truncated = truncated; self.rawRetentionSeconds = rawRetentionSeconds; self.aggregateRetentionSeconds = aggregateRetentionSeconds
    }
}

public enum MetricMath {
    /// Interval-weighted mean over points with a CPU value; nil when no measured time exists. Gaps never count as 0.
    public static func weightedCPUAverage(_ points: [MetricPoint]) -> Double? {
        var weighted = 0.0, seconds = 0.0
        for point in points {
            guard let cpu = point.cpuPercent else { continue }
            let span = point.end.timeIntervalSince(point.start)
            guard span > 0 else { continue }
            weighted += cpu * span; seconds += span
        }
        return seconds > 0 ? weighted / seconds : nil
    }
    /// Unknown sorts after every known value in both directions. The nil case is decided before the direction.
    public static func compareUnknownLast(_ a: Double?, _ b: Double?, ascending: Bool) -> ComparisonResult {
        switch (a, b) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case let (x?, y?):
            if x == y { return .orderedSame }
            return (x < y) == ascending ? .orderedAscending : .orderedDescending
        }
    }
    /// Stable sort: value order with unknown last, then `tieBreak` ascending, then the original order.
    public static func sorted<T>(_ items: [T], ascending: Bool, value: (T) -> Double?, tieBreak: (T) -> String) -> [T] {
        items.enumerated().sorted { lhs, rhs in
            switch compareUnknownLast(value(lhs.element), value(rhs.element), ascending: ascending) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame:
                let a = tieBreak(lhs.element), b = tieBreak(rhs.element)
                return a != b ? a < b : lhs.offset < rhs.offset
            }
        }.map(\.element)
    }
}

/// Names shared by the bundle, the plist and the GUI's SMAppService registration.
public enum CollectorAgent {
    public static let label = "dev.launchboard.collector"
    public static let plistName = "dev.launchboard.collector.plist"
    public static let version = "0.4.0"
}
