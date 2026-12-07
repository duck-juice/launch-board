import Foundation
import LaunchBoardCore

/// Sortable values a board row exposes to the table. Kept as a protocol so the comparator stays independent of how rows are built.
protocol SortableBoardRow {
    var id: String { get }
    var sortName: String { get }
    var sortServer: String { get }
    var sortOrigin: String { get }
    var sortDomain: String { get }
    var sortStateRank: Int { get }
    var sortPID: Double? { get }
    var sortCPUInterval: Double? { get }
    var sortCPUMean: Double? { get }
    var sortRSS: Double? { get }
}

/// The columns a list can be sorted by. Not nested in the comparator, so the same key serves the flat list (`BoardRow`) and the grouped table (`BoardNode`).
enum BoardSortKey: String, Hashable { case name, server, origin, domain, state, pid, cpuInterval, cpuMean, rss }

/// One comparator type for every column so the table's sort-order binding has a single element type.
/// Numeric columns put unknown values last in both directions; equal values fall back to the row ID in a fixed order,
/// so rows with the same CPU keep their places across refreshes.
struct BoardRowComparator<Row: SortableBoardRow>: SortComparator, Hashable {
    typealias Key = BoardSortKey
    var key: Key
    var order: SortOrder = .forward
    init(_ key: Key, order: SortOrder = .forward) { self.key = key; self.order = order }

    func compare(_ lhs: Row, _ rhs: Row) -> ComparisonResult {
        let primary: ComparisonResult
        switch key {
        case .name: primary = text(lhs.sortName, rhs.sortName)
        case .server: primary = text(lhs.sortServer, rhs.sortServer)
        case .origin: primary = text(lhs.sortOrigin, rhs.sortOrigin)
        case .domain: primary = text(lhs.sortDomain, rhs.sortDomain)
        case .state: primary = number(Double(lhs.sortStateRank), Double(rhs.sortStateRank))
        case .pid: primary = unknownLast(lhs.sortPID, rhs.sortPID)
        case .cpuInterval: primary = unknownLast(lhs.sortCPUInterval, rhs.sortCPUInterval)
        case .cpuMean: primary = unknownLast(lhs.sortCPUMean, rhs.sortCPUMean)
        case .rss: primary = unknownLast(lhs.sortRSS, rhs.sortRSS)
        }
        if primary != .orderedSame { return primary }
        return lhs.id < rhs.id ? .orderedAscending : (lhs.id == rhs.id ? .orderedSame : .orderedDescending)
    }
    private func text(_ a: String, _ b: String) -> ComparisonResult {
        let result = a.localizedStandardCompare(b)
        guard result != .orderedSame else { return .orderedSame }
        return order == .forward ? result : (result == .orderedAscending ? .orderedDescending : .orderedAscending)
    }
    private func number(_ a: Double, _ b: Double) -> ComparisonResult { unknownLast(a, b) }
    private func unknownLast(_ a: Double?, _ b: Double?) -> ComparisonResult { MetricMath.compareUnknownLast(a, b, ascending: order == .forward) }
}

extension BoardRowComparator {
    /// The same column and direction for another kind of row, so one sort order serves the flat list and the grouped table.
    func retargeted<Other: SortableBoardRow>() -> BoardRowComparator<Other> { BoardRowComparator<Other>(key, order: order) }
}
