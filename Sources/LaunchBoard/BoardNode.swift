import Foundation
import LaunchBoardCore

/// One line of the inventory table when "묶어 보기" is on: a service, or a parent that holds services (D-0026). The rules that decide who
/// sits under whom are `ServiceGrouping` in the core library; this type gives them the rows, the sort values and the IDs a `Table` needs.
struct BoardNode: Identifiable, Equatable {
    /// What a parent line shows. It adds nothing of its own: every number is derived from its children by `GroupSummary`.
    struct Parent: Equatable {
        let isApp: Bool
        let title: String
        /// The one server all children are on.
        let server: ServerRef
        let summary: GroupSummary
        /// Origin cell of an app parent (‘앱이 설치함’ and the app's name); a group has none.
        let provenance: ServiceProvenance?
        /// False when any child comes from a stale or disconnected feed.
        let current: Bool
        /// The most urgent state rank among the children, so sorting by state puts a parent with a failing child first.
        let stateRank: Int
        let rowIDs: [String]
        /// Rule 3b of `ServiceGrouping`: the vendor prefixes that brought unnamed rows in, and how many rows, for the tooltip. Empty when none did.
        var adoptedPrefixes: [String] = []
        var adoptedCount = 0
        var symbol: String { isApp ? "app.badge" : "folder" }
        var countText: String { "\(rowIDs.count)개" }
        /// Tooltip of the name cell: what the line holds, and — when rows came in by label prefix — why they are here.
        var help: String {
            guard isApp else { return "내 그룹 ‘\(title)’의 서비스 \(countText)" }
            let base = "‘\(title)’ 앱이 등록한 서비스 \(countText)"
            guard !adoptedPrefixes.isEmpty, adoptedCount > 0 else { return base }
            return base + " · 이 중 \(adoptedCount)개는 앱 이름 없이 ‘앱이 설치함’으로 판정됐지만 label 접두어 \(adoptedPrefixes.joined(separator: "·"))가 ‘\(title)’ 앱 서비스와 같아 함께 묶었습니다. 출처 판정은 바꾸지 않았습니다."
        }
        var accessibilityLabel: String { summary.accessibilityText(title: title) }

        /// The three totals of a parent line.
        enum Metric: Equatable {
            case cpuInterval, cpuMean, memory
            var title: String {
                switch self {
                case .cpuInterval: "구간 CPU"
                case .cpuMean: "1분 평균 CPU"
                case .memory: "주 프로세스 RSS"
                }
            }
        }
        /// Tooltip of one total: what it adds up, or — only when that total is missing — how many children lack that value. Decided per metric,
        /// so a memory total that is shown is never explained as not added up because a CPU sample is missing.
        func totalHelp(_ metric: Metric) -> String {
            let total: Double?, missing: Int
            switch metric {
            case .cpuInterval: (total, missing) = (summary.cpuInterval, summary.missingCPUInterval)
            case .cpuMean: (total, missing) = (summary.cpuMean, summary.missingCPUMean)
            case .memory: (total, missing) = (summary.rssBytes, summary.missingMemory)
            }
            if total != nil { return "묶음 \(countText)의 \(metric.title) 합계" }
            return "합계를 내지 않았습니다. \(metric.title) 값이 없는 서비스가 \(missing)개 있어 일부만 더하지 않습니다."
        }
    }
    enum Content: Equatable {
        case service(BoardRow)
        case parent(Parent)
    }

    /// Unique in the whole tree. A top-level service keeps its row ID; a service under a parent is `<parent ID>><row ID>`, because a service in
    /// two groups is shown under both and a table must not see one ID twice.
    let id: String
    let content: Content
    /// nil for a service line, so a `Table` draws no disclosure arrow for it.
    var children: [BoardNode]?

    var row: BoardRow? { if case let .service(row) = content { row } else { nil } }
    var parent: Parent? { if case let .parent(parent) = content { parent } else { nil } }
    var isParent: Bool { parent != nil }
    var title: String { parent?.title ?? row?.name ?? "" }
    /// The service rows this line stands for: itself, or all of its children.
    var rowIDs: [String] { row.map { [$0.id] } ?? parent?.rowIDs ?? [] }

    static func leaf(_ row: BoardRow, id: String? = nil) -> BoardNode { BoardNode(id: id ?? row.id, content: .service(row), children: nil) }

    /// The flat list, one line per row, in the order given: what the table showed before this feature.
    static func flat(_ rows: [BoardRow]) -> [BoardNode] { rows.map { leaf($0) } }

    /// Parents first, then the lines that stay alone; the caller sorts. `userGroups: false` for a list that already is one group. `ownership`:
    /// every observed row, so rule 3b's "one app owns the prefix" is judged on the whole board and not on what a search or filter left (nil: `rows`).
    static func tree(_ rows: [BoardRow], groups: [ServiceGroup], userGroups: Bool, ownership: [BoardRow]? = nil) -> [BoardNode] {
        let plan = ServiceGrouping.plan(rows.map(\.groupingMember), groups: groups, userGroups: userGroups, ownership: ownership?.map(\.groupingMember))
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let parents: [BoardNode] = plan.parents.compactMap { parent in
            let members = parent.memberIDs.compactMap { byID[$0] }
            guard let first = members.first else { return nil }
            let app: Bool = if case .app = parent.kind { true } else { false }
            let info = Parent(isApp: app, title: parent.title, server: first.server, summary: GroupSummary(members.map(\.groupingMember)),
                              provenance: app ? ServiceProvenance(kind: .appInstalled, evidence: "‘\(parent.title)’ 앱이 등록한 서비스를 한 줄로 묶었습니다. 앱 이름은 출처 판정이 확인한 값입니다.", appName: parent.title) : nil,
                              current: members.allSatisfy(\.current), stateRank: members.map { $0.service.stateRank }.min() ?? 0, rowIDs: members.map(\.id),
                              adoptedPrefixes: parent.adoptedPrefixes, adoptedCount: parent.adoptedMemberIDs.count)
            return BoardNode(id: parent.id, content: .parent(info), children: members.map { leaf($0, id: parent.id + ">" + $0.id) })
        }
        return parents + plan.looseIDs.compactMap { byID[$0] }.map { leaf($0) }
    }

    /// The parents among themselves and with the lines that stay alone, and the children of each parent among themselves, by the same order.
    static func sorted(_ nodes: [BoardNode], using comparators: [BoardRowComparator<BoardNode>]) -> [BoardNode] {
        nodes.sorted(using: comparators).map { node in
            guard let children = node.children else { return node }
            var copy = node
            copy.children = children.sorted(using: comparators)
            return copy
        }
    }

    /// The lines a table has rows for, top to bottom: a parent's children only while that parent is open.
    static func visibleLines(_ nodes: [BoardNode], expanded: Set<String>) -> [BoardNode] {
        nodes.flatMap { node in [node] + (expanded.contains(node.id) ? node.children ?? [] : []) }
    }

    /// Every line of the tree, parents before their children.
    static func flattened(_ nodes: [BoardNode]) -> [BoardNode] { nodes.flatMap { [$0] + flattened($0.children ?? []) } }

    /// The parents of a list as a set: a refresh that only reorders the lines gives the same set, so it does not look like a change.
    static func parentIDs(_ nodes: [BoardNode]) -> Set<String> { Set(nodes.filter(\.isParent).map(\.id)) }
}

extension BoardRow {
    /// What the grouping rules and a parent's summary read from a row.
    var groupingMember: GroupingMember {
        GroupingMember(id: id, serverID: server.descriptorID, memberKey: ServiceCollections.key(self), sourceKind: provenance.kind, appName: provenance.appName,
                       label: service.label, state: service.state, current: current, needsAttention: needsAttention, cpuInterval: metrics?.cpuPercent, cpuMean: metrics?.cpuAverage1m,
                       rssBytes: metrics?.rssBytes.map { Double($0) })
    }
}

extension BoardNode: SortableBoardRow {
    var sortName: String { row?.sortName ?? title }
    var sortServer: String { row?.sortServer ?? parent?.server.name ?? "" }
    /// A group has no source: it sorts after the four categories.
    var sortOrigin: String {
        if let row { return row.sortOrigin }
        guard let parent else { return "" }
        return parent.isApp ? "\(ServiceSourceKind.appInstalled.rank)|\(parent.title)" : "\(ServiceSourceKind.allCases.count)|"
    }
    var sortDomain: String { row?.sortDomain ?? "" }
    var sortStateRank: Int { row?.sortStateRank ?? parent?.stateRank ?? 0 }
    var sortPID: Double? { row?.sortPID }
    /// Unknown when any child has no value, so a parent without a total sorts last in both directions like any unknown.
    var sortCPUInterval: Double? { row?.sortCPUInterval ?? parent?.summary.cpuInterval }
    var sortCPUMean: Double? { row?.sortCPUMean ?? parent?.summary.cpuMean }
    var sortRSS: Double? { row?.sortRSS ?? parent?.summary.rssBytes }
}

/// How the table's selection of lines and the board's selection of rows relate. The board's selection holds service row IDs only — never a
/// parent's: choosing a parent chooses its children, so the inspector, the context menu and the bulk "내 서비스" commands see the same
/// selection a person would have made by selecting those rows.
///
/// Two things are kept apart. What the table **reported** (`BoardModel.tableSelection`, the lines the person actually chose) says how a
/// click was meant; what the table is **shown** (`highlighted`) is derived from the selected rows and only helps the eye. A parent whose
/// children are all selected is shown selected together with its children, so the table can hand back that same set after a click that
/// means "keep", after one that means "drop one child" and after one that means "drop the parent"; `rows(afterTableSet:)` reads each.
enum BoardNodeSelection {
    /// The lines the table shows as selected for the selected service rows, with `hint` (what the table last reported) deciding between lines
    /// that would both be right:
    /// - a parent whose children are all selected is shown with its children when it was chosen itself, or when nobody chose its children one by
    ///   one and it has more than one; the same selection of a parent with one child is shown as the parent only if the parent was chosen,
    ///   otherwise as that child, because "parent and child" could not be told from a click on either;
    /// - rows chosen one by one stay shown as those rows, even when together they are the whole parent;
    /// - **a row is shown selected in one place only**, for parents as for rows: a row in two groups is shown under the one that was chosen
    ///   (else the first), and a parent whose children another shown parent already shows — two groups holding the same services — is not
    ///   shown as a parent too, the one that was chosen first wins. Two shown copies could not be told from a click on one of them and a
    ///   command-click on the other.
    static func highlighted(selected: Set<String>, nodes: [BoardNode], hint: Set<String> = []) -> Set<String> {
        let all = BoardNode.flattened(nodes)
        var result: Set<String> = []
        var covered: Set<String> = []
        let wholeParents = all.filter { node in
            guard let children = node.children, !children.isEmpty else { return false }
            return children.allSatisfy { $0.row.map { selected.contains($0.id) } ?? false }
        }
        // The parents the person chose go first, so their twin does not take the place.
        for node in wholeParents.filter({ hint.contains($0.id) }) + wholeParents.filter({ !hint.contains($0.id) }) {
            guard let children = node.children else { continue }
            let chosenItself = hint.contains(node.id)
            let childrenChosen = children.contains { hint.contains($0.id) }
            guard chosenItself || (!childrenChosen && children.count > 1) else { continue }
            guard covered.isDisjoint(with: node.rowIDs) else { continue }
            result.insert(node.id)
            if children.count > 1 { result.formUnion(children.map(\.id)) }
            covered.formUnion(node.rowIDs)
        }
        var copies: [String: [String]] = [:]
        for node in all {
            if let row = node.row, selected.contains(row.id), !covered.contains(row.id) { copies[row.id, default: []].append(node.id) }
        }
        for ids in copies.values { result.insert(ids.first(where: hint.contains) ?? ids[0]) }
        return result
    }

    /// The service rows the given lines stand for.
    static func rowIDs(ofNodeIDs ids: Set<String>, in nodes: [BoardNode]) -> Set<String> {
        Set(BoardNode.flattened(nodes).filter { ids.contains($0.id) }.flatMap(\.rowIDs))
    }

    /// The rows a context menu opened on `ids` acts on, in the order of `rows`. The lines are resolved once, not once per row: with a thousand
    /// services the per-row version took tens of seconds for one menu.
    static func rows(ofNodeIDs ids: Set<String>, in nodes: [BoardNode], among rows: [BoardRow]) -> [BoardRow] {
        let targetIDs = rowIDs(ofNodeIDs: ids, in: nodes)
        return rows.filter { targetIDs.contains($0.id) }
    }

    /// The board's new selection after the table reported `proposed`, the lines it now shows as selected, against `shown`, what it was shown.
    /// The reported set is the whole selection: rows that are not in a reported line are not selected. What a line stands for:
    /// - a service line: its row;
    /// - a parent: all of its children when it is newly in the set, or when none of its children is (a folded parent can only hand back
    ///   itself, and a click on a parent hands back the parent alone); when it stays in the set together with some of its children, those
    ///   children speak for themselves — that is how a command-click on one child of a selected parent arrives;
    /// - a parent that was shown together with its children and is not in the set while every child still is was command-clicked itself: its
    ///   children go. (A parent of one is shown without its child, so a child that arrives without the parent is simply chosen.)
    ///
    /// A service line that was shown and has left the set was taken out, and its row goes **even if another line of the same row is still in
    /// the set** (a copy under another group that stayed in the set only because it was shown too). The exception is a row the person just
    /// chose again through another line — a click on the other copy of a row, or on a parent that holds it — which stays.
    static func rows(afterTableSet proposed: Set<String>, shown: Set<String>, nodes: [BoardNode]) -> Set<String> {
        let all = BoardNode.flattened(nodes)
        let index = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: Set<String> = []
        var chosen: Set<String> = []   // rows chosen just now: a service line that is new in the set, or a parent standing for its children
        for id in proposed {
            guard let node = index[id] else { continue }
            if let row = node.row {
                result.insert(row.id)
                if !shown.contains(id) { chosen.insert(row.id) }
                continue
            }
            guard let children = node.children else { continue }
            if !children.contains(where: { proposed.contains($0.id) }) || !shown.contains(id) {
                result.formUnion(node.rowIDs)
                chosen.formUnion(node.rowIDs)
            }
        }
        for id in shown.subtracting(proposed) {
            guard let node = index[id] else { continue }
            if let row = node.row {
                if !chosen.contains(row.id) { result.remove(row.id) }
            } else if let children = node.children, !children.isEmpty, children.allSatisfy({ shown.contains($0.id) && proposed.contains($0.id) }) {
                result.subtract(node.rowIDs)
            }
        }
        return result
    }
}

extension BoardModel {
    /// "내 서비스" and a person's group are drawn by `ManagedServicesView`, which folds its groups itself; every other list is the table.
    var showsManagedList: Bool { filter == "내 서비스" || filter.hasPrefix("group:") }
    /// "묶어 보기" works in the table. In the lists that fold their groups themselves the control is off (D-0026: the table only; those lists
    /// are a later, separate decision), without touching the saved choice.
    var groupingAvailable: Bool { !showsManagedList }

    /// Lists that already are one group (a person's group, a server group) fold only by app, never by group again.
    var groupsFoldInList: Bool { !(filter.hasPrefix("group:") || filter.hasPrefix("server-group:")) }

    /// The lines of the inventory table. Off, this is the flat sorted list the table always showed, with no parent and no disclosure.
    func displayedNodes(sortOrder: [BoardRowComparator<BoardRow>]) -> [BoardNode] {
        guard grouping else { return BoardNode.flat(visible.sorted(using: sortOrder)) }
        return BoardNode.sorted(BoardNode.tree(visible, groups: collections.groups, userGroups: groupsFoldInList, ownership: rows), using: sortOrder.map { $0.retargeted() })
    }

    /// The lines the table is shown as selected: derived from the selected rows, steered by what the table last reported.
    func highlightedNodeIDs(in nodes: [BoardNode]) -> Set<String> {
        BoardNodeSelection.highlighted(selected: selectedIDs, nodes: nodes, hint: tableSelection)
    }

    /// The table reported a new selection of lines. `tableNow` reads the lines the table itself has selected, and is asked only for an empty
    /// report: when a click narrows a selection of several to one of its lines SwiftUI reports an empty set while the table has that line
    /// selected and nothing follows, so an empty report with a selected table is that line. An empty table is an empty selection.
    func userSelect(nodeIDs reported: Set<String>, in nodes: [BoardNode], tableNow: (() -> Set<String>?)? = nil) {
        var proposed = reported
        if proposed.isEmpty, let actual = tableNow?(), !actual.isEmpty { proposed = actual }
        let shown = highlightedNodeIDs(in: nodes)
        let rows = BoardNodeSelection.rows(afterTableSet: proposed, shown: shown, nodes: nodes)
        tableSelection = proposed
        userSelect(rows)
    }
}
