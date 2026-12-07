import SwiftUI
import AppKit
import LaunchBoardCore

#if DEBUG
/// Verification-only, for a Mac where the automation tools are not available (D-0026). Honoured with `--demo` like the other `--ui-test-*` options:
/// `--ui-test-table-script "select:0,extend:3,collapse:0"` drives the board's table through AppKit's own selection and folding calls — the
/// same path a click takes into SwiftUI's selection and expansion bindings — and `--ui-test-dump <dir>` receives, after each step, a line in
/// `actions.txt` (the board's selection and the open parents) and, after the last, a window bitmap. Steps (row = the table's row index):
/// A row is its number or a line's name (`개발 환경`, `Atlas API`, `개발 환경/Atlas API`). `select:<row>` replaces the selection, `extend:<row>` adds a row, `deselect:<row>` removes one, `collapse:<row>` / `expand:<row>` fold a parent.
@MainActor
enum GroupingQA {
    private static var started = false

    static func start(model: BoardModel, ui: BoardUIState) {
        guard let script = UITestOptions.value("--ui-test-table-script"), !started else { return }
        started = true
        let directory = UITestOptions.value("--ui-test-dump").map { URL(fileURLWithPath: $0, isDirectory: true) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.5))
            note(directory, "start: rows=\(tableView()?.numberOfRows ?? -1) selected=\(model.selectedIDs.count) open=\(ui.expandedParents.count)")
            for step in script.split(separator: ",") {
                if step == "axdump" { axRows(directory); continue }
                let parts = step.split(separator: ":")
                guard parts.count == 2, let row = lineIndex(String(parts[1]), model: model, ui: ui), let table = tableView(), row >= 0, row < table.numberOfRows else { note(directory, "\(step): no such row"); continue }
                switch parts[0] {
                case "click": click(row, in: table, modifiers: [])
                case "cmdclick": click(row, in: table, modifiers: [.command])
                case "shiftclick": click(row, in: table, modifiers: [.shift])
                case "select": table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                case "extend": table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: true)
                case "deselect": table.deselectRow(row)
                case "collapse": if let item = table.item(atRow: row) { table.collapseItem(item) }
                case "expand": if let item = table.item(atRow: row) { table.expandItem(item) }
                default: note(directory, "\(step): unknown step"); continue
                }
                try? await Task.sleep(for: .milliseconds(700))
                let names = model.selectedRows.map(\.service.label).sorted().joined(separator: " ")
                note(directory, "\(step): table rows=\(tableView()?.numberOfRows ?? -1) table-selected=\(tableView()?.selectedRowIndexes.map(String.init).joined(separator: ",") ?? "-") "
                    + "model.selectedIDs=\(model.selectedIDs.count) [\(names)] parentInSelection=\(model.selectedIDs.contains { $0.hasPrefix("app:") || $0.hasPrefix("ugroup:") }) open=\(ui.expandedParents.count)")
            }
            ChatQA.dump(directory, tag: "after", ui: ui)
        }
    }

    /// The table row a step names: a row number, or a line by name — a parent's title (`개발 환경`), a service (`Atlas API`) or a service under a
    /// parent (`개발 환경/Atlas API`, which tells apart the copies of a row that is in two groups). Names are looked up in the table as the board
    /// draws it (its default order, the open parents of this session), so a script does not depend on the order of groups that have random IDs.
    private static func lineIndex(_ spec: String, model: BoardModel, ui: BoardUIState) -> Int? {
        if let number = Int(spec) { return number }
        var index = 0
        for node in model.displayedNodes(sortOrder: [BoardRowComparator<BoardRow>(.cpuMean, order: .reverse)]) {
            if (node.isParent ? node.title : node.row?.name) == spec { return index }
            index += 1
            guard node.isParent, ui.expandedParents.contains(node.id) else { continue }
            for child in node.children ?? [] {
                if "\(node.title)/\(child.row?.name ?? "")" == spec { return index }
                index += 1
            }
        }
        return nil
    }

    /// What assistive technology can read of each row of the table: the row's own role, disclosure level and state, and the label, value and
    /// children of every cell, to the depth SwiftUI's hosting views expose. Written to `ax-rows.txt`.
    private static func axRows(_ directory: URL?) {
        guard let directory, let table = tableView() else { return }
        var lines: [String] = ["table: rows=\(table.numberOfRows) columns=\(table.numberOfColumns) role=\(table.accessibilityRole()?.rawValue ?? "?") label=\(table.accessibilityLabel() ?? "-")"]
        func describe(_ element: Any, depth: Int, into lines: inout [String]) {
            guard depth < 6, let item = element as? NSAccessibilityProtocol else { return }
            let role = item.accessibilityRole()?.rawValue ?? "?"
            let label = item.accessibilityLabel() ?? "", value = (item.accessibilityValue() as? String) ?? "", title = item.accessibilityTitle() ?? ""
            if !(role == "?" && label.isEmpty && value.isEmpty && title.isEmpty) {
                lines.append(String(repeating: "  ", count: depth) + role + (title.isEmpty ? "" : " title=‘\(title)’") + (label.isEmpty ? "" : " label=‘\(label)’") + (value.isEmpty ? "" : " value=‘\(value)’"))
            }
            for child in item.accessibilityChildren() ?? [] { describe(child, depth: depth + 1, into: &lines) }
        }
        for row in 0..<table.numberOfRows {
            guard let rowView = table.rowView(atRow: row, makeIfNecessary: true) else { continue }
            let level = table.level(forRow: row)
            let expandable = table.item(atRow: row).map { table.isExpandable($0) } ?? false
            let expanded = table.item(atRow: row).map { table.isItemExpanded($0) } ?? false
            lines.append("row \(row): level=\(level) expandable=\(expandable) expanded=\(expanded) selected=\(table.isRowSelected(row)) axRole=\(rowView.accessibilityRole()?.rawValue ?? "?") axSubrole=\(rowView.accessibilitySubrole()?.rawValue ?? "?") axLabel=‘\(rowView.accessibilityLabel() ?? "")’")
            describe(rowView, depth: 1, into: &lines)
        }
        try? lines.joined(separator: "\n").write(to: directory.appendingPathComponent("ax-rows.txt"), atomically: true, encoding: .utf8)
    }

    /// A real mouse click (down and up with the given modifiers) on `row`, delivered through the window's event handling, so the table and
    /// SwiftUI see what they see for a person's click. The mouse-up is queued first because the table's mouse-down waits for it.
    private static func click(_ row: Int, in table: NSOutlineView, modifiers: NSEvent.ModifierFlags) {
        guard let window = table.window else { return }
        let rect = table.convert(table.frameOfCell(atColumn: 1, row: row), to: nil)   // the server column: no disclosure arrow, no label to hit
        let point = NSPoint(x: rect.midX, y: rect.midY)
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
        window.postEvent(up, atStart: false)
        window.sendEvent(down)
    }

    /// The inventory table's outline view: the one with several columns (the sidebar's has one).
    private static func tableView() -> NSOutlineView? {
        func find(_ view: NSView) -> NSOutlineView? {
            if let outline = view as? NSOutlineView, outline.numberOfColumns > 1 { return outline }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        for window in NSApp.windows { if let content = window.contentView, let found = find(content) { return found } }
        return nil
    }

    private static func note(_ directory: URL?, _ text: String) {
        guard let directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("actions.txt")
        let line = text + "\n"
        if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() } else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}
#endif
