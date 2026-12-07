import Foundation

// Facts the app already holds about one service, shaped for the on-device explanation.
// Nothing here carries environment values, raw launchctl output, definition contents, or an absolute path.

/// Executable signature kind as a person would name it. Never carries a Team ID or a path.
public enum ExplainSignature: String, Sendable, Equatable, CaseIterable {
    case apple, thirdParty, adHoc, unsigned, invalid, missing, unreadable

    public init(_ signature: CodeSignature) {
        switch signature {
        case .apple: self = .apple
        case .team: self = .thirdParty
        case .adHoc: self = .adHoc
        case .unsigned: self = .unsigned
        case .invalid: self = .invalid
        case .missing: self = .missing
        case .denied, .unknown: self = .unreadable
        }
    }
    public var phrase: String {
        switch self {
        case .apple: "Apple 서명"
        case .thirdParty: "서드파티 개발자 서명"
        case .adHoc: "임시(ad-hoc) 서명"
        case .unsigned: "서명 없음"
        case .invalid: "서명이 유효하지 않음"
        case .missing: "실행 파일을 찾지 못함"
        case .unreadable: "서명을 확인하지 못함"
        }
    }
}

/// What the definition says about when the job runs, as booleans, numbers and key names only.
/// Key names come from fixed lists, so an arbitrary key (or anything under it, such as a path) never reaches a prompt.
public struct ExplainDefinitionSummary: Sendable, Equatable {
    public enum KeepAlive: Sendable, Equatable {
        case no, always
        /// Names of the conditions (e.g. `SuccessfulExit`); their values are not read.
        case conditional([String])
    }
    public var runAtLoad: Bool?
    public var keepAlive: KeepAlive?
    public var startIntervalSeconds: Int?
    public var hasCalendarSchedule: Bool
    public var triggerKeys: [String]

    static let keepAliveConditions: Set<String> = ["SuccessfulExit", "NetworkState", "PathState", "OtherJobEnabled", "Crashed", "AfterInitialDemand"]
    static let triggers = ["WatchPaths", "QueueDirectories", "StartOnMount", "Sockets", "MachServices", "LaunchEvents"]

    public init(runAtLoad: Bool? = nil, keepAlive: KeepAlive? = nil, startIntervalSeconds: Int? = nil, hasCalendarSchedule: Bool = false, triggerKeys: [String] = []) {
        self.runAtLoad = runAtLoad; self.keepAlive = keepAlive; self.startIntervalSeconds = startIntervalSeconds
        self.hasCalendarSchedule = hasCalendarSchedule; self.triggerKeys = triggerKeys
    }

    public init(plist: [String: Any]) {
        runAtLoad = plist["RunAtLoad"] as? Bool
        switch plist["KeepAlive"] {
        case let flag as Bool: keepAlive = flag ? .always : KeepAlive.no
        case let conditions as [String: Any]:
            let names = conditions.keys.filter { Self.keepAliveConditions.contains($0) }.sorted()
            keepAlive = names.isEmpty && conditions.isEmpty ? KeepAlive.no : .conditional(names)
        default: keepAlive = nil
        }
        // NSNumber bridges booleans too, so a boolean here is not an interval.
        if let number = plist["StartInterval"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            startIntervalSeconds = Int(exactly: number.int64Value.clamped(to: 0...315_360_000))
        } else { startIntervalSeconds = nil }
        hasCalendarSchedule = plist["StartCalendarInterval"] != nil
        triggerKeys = Self.triggers.filter { plist[$0] != nil }
    }

    /// One short line of facts, or nil when the definition says nothing about start conditions.
    public var line: String? {
        var parts: [String] = []
        // "Key: value" rather than "Key=value", so the prompt sanitizer's NAME=value redaction never mistakes it for an environment assignment.
        if let runAtLoad { parts.append("RunAtLoad: \(runAtLoad ? "예" : "아니오")") }
        switch keepAlive {
        case .no?: parts.append("KeepAlive: 아니오")
        case .always?: parts.append("KeepAlive: 항상")
        case let .conditional(names)?: parts.append("KeepAlive: 조건부" + (names.isEmpty ? "" : "(" + names.joined(separator: ", ") + ")"))
        case nil: break
        }
        if let startIntervalSeconds { parts.append("StartInterval: \(startIntervalSeconds)초") }
        if hasCalendarSchedule { parts.append("StartCalendarInterval 있음") }
        if !triggerKeys.isEmpty { parts.append("트리거 키: " + triggerKeys.joined(separator: ", ")) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

private extension Int64 {
    func clamped(to range: ClosedRange<Int64>) -> Int64 { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}

/// Details read from this Mac's own definition and executable. Remote snapshots never carry either, so a remote explanation has none.
public struct ExplainLocalDetails: Sendable, Equatable {
    public var definition: ExplainDefinitionSummary?
    public var signature: ExplainSignature?
    public init(definition: ExplainDefinitionSummary? = nil, signature: ExplainSignature? = nil) { self.definition = definition; self.signature = signature }
}

public struct ExplainFacts: Sendable, Equatable {
    public var label: String
    public var domain: String
    public var isRemote: Bool
    public var sourceKind: ServiceSourceKind
    public var manualSource: Bool
    public var evidence: String
    public var appName: String?
    public var homebrew: Bool
    public var signature: ExplainSignature?
    public var state: RunState
    public var termination: Termination?
    public var hasPID: Bool
    public var scheduled: Bool
    /// False when the feed behind this row is stale; the state is then the last observation, not the present.
    public var current: Bool
    public var definition: ExplainDefinitionSummary?
    /// nil: not observable (failed, unsupported, or a stale feed). Empty: observed, none listening.
    public var tcpPorts: [Int]?
    public var cpuPercent: Double?
    public var rssBytes: UInt64?

    public init(label: String, domain: String, isRemote: Bool = false, sourceKind: ServiceSourceKind = .unclassified, manualSource: Bool = false, evidence: String = "",
                appName: String? = nil, homebrew: Bool = false, signature: ExplainSignature? = nil, state: RunState = .unknown, termination: Termination? = nil,
                hasPID: Bool = false, scheduled: Bool = false, current: Bool = true, definition: ExplainDefinitionSummary? = nil, tcpPorts: [Int]? = nil,
                cpuPercent: Double? = nil, rssBytes: UInt64? = nil) {
        self.label = label; self.domain = domain; self.isRemote = isRemote; self.sourceKind = sourceKind; self.manualSource = manualSource; self.evidence = evidence
        self.appName = appName; self.homebrew = homebrew; self.signature = signature; self.state = state; self.termination = termination; self.hasPID = hasPID
        self.scheduled = scheduled; self.current = current; self.definition = definition; self.tcpPorts = tcpPorts; self.cpuPercent = cpuPercent; self.rssBytes = rssBytes
    }

    /// Builds the facts from what a board row holds. `metrics` is the collector sample for the same process, if any.
    public init(service: Service, provenance: ServiceProvenance, metrics: ServiceMetrics?, isRemote: Bool, current: Bool, local: ExplainLocalDetails? = nil) {
        let ports: [Int]?
        if service.observed, service.runtime?.pid != nil, let listeners = service.tcpListeners { ports = Set(listeners.map(\.port)).sorted() } else { ports = nil }
        self.init(label: service.label, domain: service.domain, isRemote: isRemote, sourceKind: provenance.kind, manualSource: provenance.manual, evidence: provenance.evidence,
                  appName: provenance.appName, homebrew: provenance.homebrew, signature: local?.signature, state: service.state, termination: service.runtime?.termination,
                  hasPID: service.runtime?.pid != nil, scheduled: service.scheduled, current: current, definition: local?.definition, tcpPorts: ports,
                  cpuPercent: metrics?.cpuAverage1m ?? metrics?.cpuPercent ?? service.cpu,
                  rssBytes: metrics?.rssBytes ?? service.memoryMB.flatMap { $0.isFinite && $0 >= 0 ? UInt64($0 * 1_048_576) : nil })
    }

    /// Fingerprint of what the explanation was made from: the state, exit, source and its evidence, ports, and, once they have been read,
    /// the executable's signature and the definition summary. CPU and memory are left out so a routine refresh does not mark an
    /// explanation outdated.
    public var stateFingerprint: String {
        [label, domain, isRemote ? "r" : "l", sourceKind.rawValue, manualSource ? "m" : "a", appName ?? "", homebrew ? "b" : "", state.rawValue, hasPID ? "p" : "",
         termination.map { $0.summary } ?? "", scheduled ? "s" : "", current ? "c" : "x", tcpPorts.map { $0.map(String.init).joined(separator: ",") } ?? "?",
         evidence, signature?.rawValue ?? "-", definition.map { $0.line ?? "(none)" } ?? "-"].joined(separator: "|")
    }
}

/// Reads the definition and executable of one local service, off the main thread. Only fixed-list facts leave this function.
public enum ExplainLocalInspector {
    public static func inspect(definitionPath: String?, inspector: ProvenanceInspecting = SystemProvenanceInspector()) -> ExplainLocalDetails {
        guard let definitionPath, case let .definition(plist, label) = DefinitionReader.read(URL(fileURLWithPath: definitionPath)) else { return ExplainLocalDetails() }
        var details = ExplainLocalDetails(definition: ExplainDefinitionSummary(plist: plist))
        // An interpreter's own signature says nothing about the script it runs, so it is not reported.
        let target = ServiceProvenanceClassifier.launchTarget(DefinitionFacts(label: label, path: definitionPath, plist: plist), environment: inspector)
        if target.interpreter == nil, let executable = target.executable { details.signature = ExplainSignature(inspector.signature(executable)) }
        return details
    }
}
