import SwiftUI
import AppKit

/// Reads, and only reads, which rows of the board's table are selected, straight from the table AppKit draws under SwiftUI's `Table`.
///
/// SwiftUI reports an empty selection when a click narrows a selection of several lines to one of them — the table has that line selected and
/// no further report follows (seen with real mouse events in the grouped table and, before D-0026, in the flat one). The board asks the
/// probe only for such an empty report (`BoardModel.userSelect(nodeIDs:in:tableNow:)`). Where the table cannot be found the answer is nil and
/// the report is taken as it came.
@MainActor
final class TableSelectionProbe {
    fileprivate weak var anchor: NSView?

    /// The selected row indexes of the table, top to bottom; nil when no table is found.
    func selectedRows() -> IndexSet? {
        guard let content = anchor?.window?.contentView else { return nil }
        return Self.table(in: content)?.selectedRowIndexes
    }

    /// The board's table: the one with several columns (the sidebar's list has one).
    private static func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.numberOfColumns > 1 { return table }
        for sub in view.subviews { if let found = table(in: sub) { return found } }
        return nil
    }
}

/// Put in the table's `.background` so the probe knows which window it is in.
struct TableSelectionProbeView: NSViewRepresentable {
    let probe: TableSelectionProbe
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        probe.anchor = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { probe.anchor = view }
}
