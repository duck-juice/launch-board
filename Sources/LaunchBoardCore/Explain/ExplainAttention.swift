import Foundation

/// Why a service is worth a look, in the order the summary prefers them.
public enum AttentionGroup: Int, CaseIterable, Sendable, Hashable {
    case failed, restartTrace, invalidSignature, unclassified

    public var title: String {
        switch self {
        case .failed: "실패"
        case .restartTrace: "재시작 흔적"
        case .invalidSignature: "서명 무효"
        case .unclassified: "미분류"
        }
    }
    /// Plain meaning, shown next to the summary so the groups are not taken for more than they observe.
    public var meaning: String {
        switch self {
        case .failed: "프로세스가 없고 마지막 종료가 비정상인 서비스"
        case .restartTrace: "실행 중이지만 이전 종료가 비정상이었던 서비스(몇 번 재시작했는지는 알 수 없음)"
        case .invalidSignature: "실행 파일 서명이 유효하지 않아 출처를 판단하지 않은 서비스"
        case .unclassified: "근거가 부족해 출처를 분류하지 않은 서비스"
        }
    }
}

/// The few facts the attention summary needs from one row.
public struct AttentionCandidate: Sendable, Equatable {
    public var id: String
    public var label: String
    public var displayName: String
    public var state: RunState
    public var termination: Termination?
    public var sourceKind: ServiceSourceKind
    public var evidence: String
    public var current: Bool
    public init(id: String, label: String, displayName: String? = nil, state: RunState, termination: Termination? = nil, sourceKind: ServiceSourceKind,
                evidence: String = "", current: Bool = true) {
        self.id = id; self.label = label; self.displayName = displayName ?? label; self.state = state; self.termination = termination
        self.sourceKind = sourceKind; self.evidence = evidence; self.current = current
    }
}

public struct AttentionItem: Sendable, Equatable {
    /// Short handle the model is asked to answer with ("S1", "S2" …). Models shorten or reword long labels but copy a code exactly.
    public var code: String
    public var id: String
    public var label: String
    public var displayName: String
    public var group: AttentionGroup
    public var state: RunState
    public var termination: Termination?
    public var sourceKind: ServiceSourceKind
}

/// How many definition-file problems the banner counts ("정의 확인 필요 N개 · 빈 정의 파일 M개"). They are not services and not part of the
/// four groups, so the summary is told about them in one line and nothing more.
public struct DefinitionIssueCounts: Sendable, Equatable {
    public var warnings: Int
    public var empty: Int
    public init(warnings: Int, empty: Int) { self.warnings = warnings; self.empty = empty }
    public init(_ issues: [DefinitionIssue]) {
        let warnings = issues.filter(\.isWarning).count
        self.init(warnings: warnings, empty: issues.count - warnings)
    }
}

public struct AttentionSelection: Sendable, Equatable {
    /// At most `AttentionSelector.limit` items, most pressing group first, then by label.
    public var items: [AttentionItem]
    /// Every current candidate per group, not just the ones kept.
    public var totals: [AttentionGroup: Int]
    /// Rows left out because their feed is stale; their last state is not treated as the present.
    public var staleExcluded: Int
    /// This Mac's definition-file problems when the scope includes this Mac, otherwise nil. Not part of `candidateCount`.
    public var definitionIssues: DefinitionIssueCounts?
    public var candidateCount: Int { totals.values.reduce(0, +) }
    public var isEmpty: Bool { items.isEmpty }
    /// Fingerprint of the chosen items, so a finished summary can tell when the list it describes has changed.
    public var fingerprint: String {
        items.map { "\($0.code)|\($0.id)|\($0.group.rawValue)|\($0.state.rawValue)|\($0.termination?.summary ?? "")" }.joined(separator: "\n") + "\n#\(candidateCount)/\(staleExcluded)"
            + (definitionIssues.map { "\n#defs\($0.warnings)/\($0.empty)" } ?? "")
    }
}

/// What "주의 필요" means everywhere in the app: the sidebar filter and its count, the menu bar icon and text, the app menu, the attention
/// summary and the chat all ask `AttentionSelector` (`group(for:)` for the four groups, `counts(_:)` for whether a row is counted), so a
/// number shown in one place can only differ from another by the rows it is asked about, never by its rule.
public enum AttentionSelector {
    public static let limit = ExplainPromptBuilder.maxAttentionItems
    /// The text the classifier gives when an executable's signature does not validate (ServiceProvenance.swift); a test pins it to the real classifier.
    public static let invalidSignatureMarker = "서명이 유효하지 않"

    public static func group(for candidate: AttentionCandidate) -> AttentionGroup? {
        if candidate.state == .failed { return .failed }
        if candidate.state == .running, let termination = candidate.termination, termination != .success { return .restartTrace }
        guard candidate.sourceKind == .unclassified else { return nil }
        return candidate.evidence.contains(invalidSignatureMarker) ? .invalidSignature : .unclassified
    }

    /// Whether a row counts as needing attention now: it falls in one of the four groups and its feed is fresh. A stale row's last state is
    /// not treated as the present, so it is left out of the filter and every count (the summary reports how many were left out).
    public static func counts(_ candidate: AttentionCandidate) -> Bool {
        candidate.current && group(for: candidate) != nil
    }

    public static func select(_ candidates: [AttentionCandidate], definitionIssues: DefinitionIssueCounts? = nil) -> AttentionSelection {
        var totals: [AttentionGroup: Int] = [:]
        var items: [AttentionItem] = []
        var stale = 0
        for candidate in candidates {
            guard counts(candidate), let group = group(for: candidate) else {
                if !candidate.current, group(for: candidate) != nil { stale += 1 }
                continue
            }
            totals[group, default: 0] += 1
            items.append(AttentionItem(code: "", id: candidate.id, label: candidate.label, displayName: candidate.displayName, group: group, state: candidate.state,
                                       termination: candidate.termination, sourceKind: candidate.sourceKind))
        }
        items.sort { $0.group != $1.group ? $0.group.rawValue < $1.group.rawValue : $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        var kept = Array(items.prefix(limit))
        for index in kept.indices { kept[index].code = "S\(index + 1)" }
        return AttentionSelection(items: kept, totals: totals, staleExcluded: stale, definitionIssues: definitionIssues)
    }
}
