import XCTest
import SwiftUI
@testable import LaunchBoard
import LaunchBoardCore

/// D-0026 on the board's side: "묶어 보기" folds one app's services (and the person's groups) under a parent row of the inventory table.
/// Synthetic data only: the demo board, a per-test defaults suite and hand-made rows. Nothing reads or writes this Mac's settings.
@MainActor
final class GroupedBoardTests: XCTestCase {
    let byName = [BoardRowComparator<BoardRow>(.name)]

    func makeModel(grouping: Bool? = nil) throws -> (BoardModel, defaults: UserDefaults, cleanup: () -> Void) {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if let grouping { defaults.set(grouping, forKey: "boardGrouping") }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        model.selectServer(.server(BoardModel.localDescriptorID))
        model.filter = "전체 서비스"
        return (model, defaults, { defaults.removePersistentDomain(forName: suite) })
    }

    func localRef() -> ServerRef { ServerRef(descriptorID: BoardModel.localDescriptorID, name: "이 Mac", isLocal: true, serverID: DemoData.localServerID, host: nil) }
    func remoteRef(_ name: String = "Studio") -> ServerRef { ServerRef(descriptorID: UUID(), name: name, isLocal: false, serverID: ServerID(UUID()), host: "studio.invalid") }

    /// A hand-made row. `app` makes it an installed app's service; `running` gives it a PID and, with `cpu`, a collector sample.
    func row(_ label: String, on server: ServerRef? = nil, app: String? = nil, kind: ServiceSourceKind? = nil, running: Bool = true, observed: Bool = true,
             current: Bool = true, cpu: Bool = true, firstSample: Bool = false) -> BoardRow {
        let server = server ?? localRef()
        let service = Service(label: label, domain: "gui/501", runtime: running ? RuntimeEntry(pid: 4000 + abs(label.hashValue % 1000), exit: 0) : RuntimeEntry(pid: nil, exit: 0),
                              observed: observed, demoName: label)
        let provenance = ServiceProvenance(kind: kind ?? (app == nil ? .launched : .appInstalled), evidence: "합성", appName: app)
        // `firstSample`: the collector has the process's memory but no CPU yet (the first sample of a process has no interval).
        let metrics = running && cpu ? DemoData.metrics(label: label, pid: 4000, firstSample: firstSample) : nil
        return BoardRow(id: "\(server.descriptorID.uuidString)|gui/501/\(label)", server: server, service: service, provenance: provenance, metrics: metrics, observedAt: Date(), current: current)
    }

    func parents(_ nodes: [BoardNode]) -> [BoardNode] { nodes.filter(\.isParent) }

    // MARK: Persona round 1, item 4 (D-0028): rows joined by prefix say why, and a parent's commands act on every child

    func testAParentThatAdoptedARowByPrefixSaysSoInItsHelp() {
        let rows = [row("com.docker.helper", app: "Docker"), row("com.docker.vmnetd", kind: .appInstalled), row("other")]
        let nodes = BoardNode.tree(rows, groups: [], userGroups: true)
        let parent = try! XCTUnwrap(parents(nodes).first?.parent)
        XCTAssertEqual(parent.rowIDs.count, 2)
        XCTAssertTrue(parent.help.contains("com.docker"), parent.help)
        XCTAssertTrue(parent.help.contains("‘Docker’"), parent.help)
        XCTAssertTrue(parent.help.contains("1개"), "how many rows came in by prefix: \(parent.help)")
        let plain = try! XCTUnwrap(parents(BoardNode.tree([row("a", app: "Docker"), row("b", app: "Docker")], groups: [], userGroups: true)).first?.parent)
        XCTAssertFalse(plain.help.contains("접두어"), "a parent of named rows only keeps the old sentence: \(plain.help)")
    }

    func testAParentsCommandsMarkEveryChildAsMineFavoriteAndGrouped() throws {
        let (model, _, cleanup) = try makeModel(grouping: true)
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let parent = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let children = BoardNodeSelection.rows(ofNodeIDs: [parent.id], in: nodes, among: model.rows)
        XCTAssertEqual(children.count, 3)
        XCTAssertFalse(model.allMine(children))
        XCTAssertEqual(model.mineMenuTitle(for: children), "내 서비스에 추가 (3개)")
        model.setMine(children, true)
        XCTAssertTrue(children.allSatisfy(model.isMine))

        XCTAssertEqual(model.favoriteMenuTitle(for: children), "즐겨찾기에 추가 (3개)")
        model.setFavorite(children, true)
        XCTAssertTrue(children.allSatisfy(model.isFavorite))
        XCTAssertEqual(model.favoriteMenuTitle(for: children), "즐겨찾기에서 제거 (3개)")
        model.setFavorite(children, false)
        XCTAssertFalse(children.contains(where: model.isFavorite))
        XCTAssertEqual(model.favoriteMenuTitle(for: [children[0]]), "즐겨찾기에 추가", "one row keeps the old title")

        // `ServiceGroup` is a value: after a change the group is read again from the model, as the menus do on every render.
        let group = try XCTUnwrap(model.collections.groups.first)
        XCTAssertFalse(model.allInGroup(children, group))
        model.setGroup(children, group, true)
        var current = try XCTUnwrap(model.collections.groups.first { $0.id == group.id })
        XCTAssertTrue(children.allSatisfy { model.inGroup($0, current) })
        XCTAssertTrue(model.allInGroup(children, current))
        model.setGroup(children, current, false)
        current = try XCTUnwrap(model.collections.groups.first { $0.id == group.id })
        XCTAssertFalse(children.contains { model.inGroup($0, current) })
        XCTAssertTrue(children.allSatisfy(model.isMine), "leaving a group does not take a service out of ‘내 서비스’")
    }

    func testTheDemoHasAnAppWhoseUnnamedHelperIsFoldedByPrefix() throws {
        let (model, _, cleanup) = try makeModel(grouping: true)
        defer { cleanup() }
        let parent = try XCTUnwrap(parents(model.displayedNodes(sortOrder: byName)).first { $0.title == "Example Dock" }?.parent)
        XCTAssertEqual(parent.rowIDs.count, 2)
        XCTAssertEqual(parent.adoptedPrefixes, ["io.exampledock"])
        XCTAssertEqual(parent.adoptedCount, 1)
        let vmnetd = try XCTUnwrap(model.localRows.first { $0.service.label == "io.exampledock.vmnetd" })
        XCTAssertNil(vmnetd.provenance.appName, "the row itself keeps its origin: no app name")
        XCTAssertEqual(vmnetd.provenance.kind, .appInstalled)
    }

    /// Codex round 1, Medium 1 (b): a search that hides the other app of a prefix must not let the shown app adopt the unnamed helper.
    func testASearchThatHidesTheOtherAppDoesNotMakeTheShownAppAdoptTheHelper() throws {
        let (model, _, cleanup) = try makeModel(grouping: true)
        defer { cleanup() }
        func service(_ label: String, app: String?) -> Service {
            var value = Service(label: label, domain: "gui/501", runtime: RuntimeEntry(pid: 4000 + abs(label.hashValue % 1000), exit: 0), demoName: label)
            value.provenance = ServiceProvenance(kind: .appInstalled, evidence: "합성", appName: app)
            return value
        }
        // The unnamed helper's label matches the same search as App A's rows ("vendor.a"), so one search can hide App B alone.
        model.services = [service("com.vendor.a.agent", app: "App A"), service("com.vendor.a.helper", app: "App A"), service("com.vendor.b.main", app: "App B"),
                          service("com.vendor.a-privileged", app: nil)]
        model.query = "a."
        XCTAssertEqual(Set(model.visible.map(\.service.label)), ["com.vendor.a.agent", "com.vendor.a.helper"], "the search hides App B and the helper")
        model.query = ""
        model.filter = "전체 서비스"
        let everything = model.displayedNodes(sortOrder: byName)
        XCTAssertEqual(parents(everything).map(\.title), ["App A"], "App B has one row and folds nothing")
        XCTAssertTrue(everything.contains { $0.row?.service.label == "com.vendor.a-privileged" }, "two apps own com.vendor, so the helper stays alone")
        model.query = "privileged"
        let hidden = model.displayedNodes(sortOrder: byName)
        XCTAssertTrue(hidden.contains { $0.row?.service.label == "com.vendor.a-privileged" && !$0.isParent }, "shown alone: the hidden App B still owns com.vendor too")
        XCTAssertTrue(parents(hidden).isEmpty)
        model.query = "a."
        let onlyA = model.displayedNodes(sortOrder: byName)
        XCTAssertEqual(parents(onlyA).first?.parent?.rowIDs.count, 2, "App A's own two rows, no adopted helper")
        // Codex round 2, Low: App A and the helper are shown while App B alone is hidden — the case that fails when `displayedNodes` stops passing
        // every observed row as `ownership`.
        model.query = "vendor.a"
        XCTAssertEqual(Set(model.visible.map(\.service.label)), ["com.vendor.a.agent", "com.vendor.a.helper", "com.vendor.a-privileged"])
        let aAndHelper = model.displayedNodes(sortOrder: byName)
        XCTAssertEqual(parents(aAndHelper).map(\.title), ["App A"])
        XCTAssertEqual(parents(aAndHelper).first?.parent?.rowIDs.count, 2, "the hidden App B still owns com.vendor, so the shown helper is not adopted")
        XCTAssertTrue(aAndHelper.contains { $0.row?.service.label == "com.vendor.a-privileged" && !$0.isParent }, "the helper is shown alone")
    }

    func testAParentThatAdoptedByTwoPrefixesNamesBoth() {
        let rows = [row("com.alpha.main", app: "Dual"), row("io.beta.main", app: "Dual"), row("com.alpha.helper", kind: .appInstalled), row("io.beta.helper", kind: .appInstalled)]
        let parent = try! XCTUnwrap(parents(BoardNode.tree(rows, groups: [], userGroups: true)).first?.parent)
        XCTAssertEqual(parent.adoptedPrefixes, ["com.alpha", "io.beta"])
        XCTAssertTrue(parent.help.contains("com.alpha·io.beta"), parent.help)
        XCTAssertTrue(parent.help.contains("2개"), parent.help)
    }

    func testAMixedSelectionAddsToFavoritesAndGroupsLikeMine() throws {
        let (model, _, cleanup) = try makeModel(grouping: true)
        defer { cleanup() }
        let rows = Array(model.localRows.prefix(2))
        model.toggleFavorite(rows[0])
        XCTAssertEqual(model.favoriteMenuTitle(for: rows), "즐겨찾기에 추가 (2개)", "removing only when every row is already marked")
        model.setFavorite(rows, true)
        XCTAssertTrue(rows.allSatisfy(model.isFavorite))
    }

    // MARK: The toggle

    func testGroupingIsOnByDefaultAndTheChoiceIsRemembered() throws {
        let (model, defaults, cleanup) = try makeModel()
        defer { cleanup() }
        XCTAssertTrue(model.grouping, "the board opens grouped")
        XCTAssertNil(defaults.object(forKey: "boardGrouping"), "a default that was never chosen is not written")
        model.grouping = false
        XCTAssertEqual(defaults.object(forKey: "boardGrouping") as? Bool, false)
        XCTAssertFalse(BoardModel(preferences: defaults, demo: true).grouping, "the next board opens as it was left")
        model.grouping = true
        XCTAssertTrue(BoardModel(preferences: defaults, demo: true).grouping)
    }

    func testTheShortcutIsShiftCommandGAndNothingElseUsesIt() {
        XCTAssertEqual(AppShortcut.grouping.display, "⇧⌘G")
        XCTAssertEqual(AppShortcut.grouping.title, "앱·그룹으로 묶어 보기")
        let all = AppShortcut.allCases.map(\.display)
        XCTAssertEqual(Set(all).count, all.count, "a key is bound to one command only: \(all)")
        for taken in ["⌘F", "⌘R", "⌘B", "⌘L", "⌘I", "⌥⌘I", "⌘,", "⇧⌘A"] { XCTAssertTrue(all.contains(taken), "\(taken) is still in use") }
        XCTAssertTrue(ShortcutsHelpView.items.map(\.1).contains("⇧⌘G"), "the help window lists it")
    }

    // MARK: Off is what it was

    func testTurnedOffTheListIsTheFlatListInEveryFilterAndScope() throws {
        let (model, _, cleanup) = try makeModel(grouping: false)
        defer { cleanup() }
        let sorts: [[BoardRowComparator<BoardRow>]] = [byName, [BoardRowComparator(.cpuMean, order: .reverse)], [BoardRowComparator(.state)]]
        let scopes = [ServerScope.all, .server(BoardModel.localDescriptorID)] + model.remotes.map { ServerScope.server($0.id) }
        for scope in scopes {
            model.selectServer(scope)
            for filter in ["내 서비스", "전체 서비스", "앱이 설치함", "직접 띄움", "주의 필요", "즐겨찾기"] {
                model.filter = filter
                for sort in sorts {
                    let nodes = model.displayedNodes(sortOrder: sort)
                    XCTAssertEqual(nodes.map(\.id), model.visible.sorted(using: sort).map(\.id), "\(scope) \(filter)")
                    XCTAssertTrue(nodes.allSatisfy { !$0.isParent && $0.children == nil }, "no parent and no disclosure when it is off (\(scope) \(filter))")
                }
            }
        }
    }

    // MARK: Folding

    func testTheDemoHasAnAppWithSeveralServicesAndTheyFoldTogether() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let children = try XCTUnwrap(sync.children)
        XCTAssertGreaterThanOrEqual(children.count, 2)
        XCTAssertEqual(Set(children.compactMap { $0.row?.provenance.appName }), ["Sync Studio"])
        XCTAssertEqual(sync.id, "app:\(BoardModel.localDescriptorID.uuidString)|Sync Studio")
        XCTAssertTrue(children.allSatisfy { $0.children == nil }, "one level only")
        for child in children { XCTAssertFalse(nodes.contains { $0.id == child.row?.id }, "a folded row is not also listed at the top") }
    }

    func testEveryVisibleRowIsInTheNodesOnceAndTheCountsAreRowCounts() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        for filter in ["전체 서비스", "앱이 설치함", "내 서비스", "직접 띄움"] {
            model.filter = filter
            let nodes = model.displayedNodes(sortOrder: byName)
            let shown = nodes.flatMap { $0.children?.compactMap(\.row) ?? ($0.row.map { [$0] } ?? []) }
            XCTAssertEqual(Set(shown.map(\.id)), Set(model.visible.map(\.id)), filter)
            XCTAssertEqual(shown.count, model.visible.count, "\(filter): the header ‘서비스 N개’ counts rows, never parents")
        }
    }

    func testAnAppOnTwoServersIsTwoParentsInTheAllServersScope() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        model.selectServer(.all)
        model.filter = "앱이 설치함"
        let syncs = parents(model.displayedNodes(sortOrder: byName)).filter { $0.title == "Sync Studio" }
        XCTAssertEqual(syncs.count, 2, "this Mac's Sync Studio and the Studio server's are not one app")
        XCTAssertEqual(Set(syncs.map { $0.parent?.server.descriptorID }).count, 2)
        for parent in syncs { XCTAssertEqual(Set(parent.children?.compactMap { $0.row?.server.descriptorID } ?? []).count, 1) }
    }

    func testRowsWithoutAppEvidenceAreNeverFolded() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        model.selectServer(.all)
        model.filter = "전체 서비스"
        let nodes = model.displayedNodes(sortOrder: byName)
        // Every child is ‘앱이 설치함’ and either carries the parent's name, or (rule 3b, D-0028) has no name and a label under the prefix the parent says it adopted.
        for parent in parents(nodes) where parent.parent?.isApp == true {
            let prefixes = parent.parent?.adoptedPrefixes ?? []
            XCTAssertTrue(parent.children?.allSatisfy { child in
                guard let row = child.row, row.provenance.kind == .appInstalled else { return false }
                if row.provenance.appName == parent.title { return true }
                return row.provenance.appName == nil && ServiceGrouping.vendorPrefix(row.service.label).map(prefixes.contains) == true
            } == true, parent.title)
        }
        let loose = nodes.compactMap(\.row)
        XCTAssertTrue(loose.contains { $0.provenance.kind == .unclassified }, "unclassified rows stay in the list")
        XCTAssertTrue(loose.contains { $0.provenance.kind == .macOS })
    }

    func testGroupsOfThePersonFoldTheirRowsAndTheAppRuleTakesTheRest() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let dev = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        XCTAssertEqual(Set(dev.children?.compactMap { $0.row?.service.label } ?? []), ["dev.example.atlas", "dev.example.database"])
        XCTAssertEqual(dev.parent?.isApp, false)
        XCTAssertEqual(dev.parent?.server.descriptorID, BoardModel.localDescriptorID)
        // Backup is in a group *and* installed by an app: the group wins, so ‘Example Backup’ is not a parent of its own.
        XCTAssertNotNil(parents(nodes).first { $0.title == "백그라운드 작업" })
        XCTAssertNil(parents(nodes).first { $0.title == "Example Backup" })
    }

    func testAGroupListDoesNotNestTheGroupAgain() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        XCTAssertTrue(model.groupsFoldInList)
        let group = try XCTUnwrap(model.collections.groups.first)
        model.filter = group.filter
        XCTAssertFalse(model.groupsFoldInList, "‘그룹’ 보기 already is one group")
        XCTAssertTrue(parents(model.displayedNodes(sortOrder: byName)).allSatisfy { $0.parent?.isApp == true })
        model.filter = "server-group:00000000-0000-4000-8000-000000000001:x:y"
        XCTAssertFalse(model.groupsFoldInList)
    }

    func testARowInTwoGroupsIsUnderBothWithDistinctNodeIDs() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let database = try XCTUnwrap(model.rows.first { $0.service.label == "dev.example.database" })
        model.demoCollections.groups[1].members.insert(ServiceCollections.key(database))
        let nodes = model.displayedNodes(sortOrder: byName)
        let owners = parents(nodes).filter { $0.children?.contains { $0.row?.id == database.id } == true }
        XCTAssertEqual(Set(owners.map(\.title)), ["개발 환경", "백그라운드 작업"])
        var ids: [String] = []
        func collect(_ list: [BoardNode]) { for node in list { ids.append(node.id); collect(node.children ?? []) } }
        collect(nodes)
        XCTAssertEqual(Set(ids).count, ids.count, "a table needs unique row IDs even when a service is shown twice")
        // Selecting it once shows it as selected in one place only (a second highlighted copy could not be told apart from a click on it);
        // the selection itself holds the one row.
        model.userSelect([database.id])
        let highlighted = model.highlightedNodeIDs(in: nodes)
        let copies = owners.flatMap { $0.children ?? [] }.filter { $0.row?.id == database.id }.map(\.id)
        XCTAssertEqual(copies.count, 2)
        XCTAssertEqual(Set(copies).intersection(highlighted).count, 1, "one of the two places shows the selected row as selected")
        XCTAssertEqual(model.visible.count, Set(model.visible.map(\.id)).count)
    }

    // MARK: Parent rows

    func testAParentHasOneServerAndSumsOnlyWhenEveryChildHasAValue() throws {
        let nodes = BoardNode.tree([row("a1", app: "Docker"), row("a2", app: "Docker"), row("b")], groups: [], userGroups: true)
        let docker = try XCTUnwrap(nodes.first { $0.isParent })
        let parent = try XCTUnwrap(docker.parent)
        XCTAssertEqual(parent.server.name, "이 Mac")
        XCTAssertEqual(parent.summary.badge, "실행 2/2")
        XCTAssertNotNil(parent.summary.cpuMean)
        XCTAssertEqual(docker.sortCPUMean, parent.summary.cpuMean)
        let partial = BoardNode.tree([row("a1", app: "Docker"), row("a2", app: "Docker", running: false)], groups: [], userGroups: true)
        XCTAssertNil(partial[0].sortCPUMean, "a stopped service has no sample, so there is no total — not a partial one")
        XCTAssertNil(partial[0].sortRSS)
        XCTAssertEqual(partial[0].parent?.summary.badge, "실행 1/2")
    }

    func testAParentOfAStaleServerIsStaleAndDimmed() throws {
        let nodes = BoardNode.tree([row("a1", app: "Docker", current: false), row("a2", app: "Docker", current: false)], groups: [], userGroups: true)
        let parent = try XCTUnwrap(nodes[0].parent)
        XCTAssertEqual(parent.summary.badge, "지난 관측 2/2")
        XCTAssertFalse(parent.current)
    }

    func testAParentWithAnUnknownChildIsUnknown() throws {
        let nodes = BoardNode.tree([row("a1", app: "Docker"), row("a2", app: "Docker", observed: false)], groups: [], userGroups: true)
        XCTAssertEqual(nodes[0].parent?.summary.badge, "미확인 1/2")
    }

    func testAParentsAccessibilityLabelReadsAsOneSentence() throws {
        let failed = BoardRow(id: "x|gui/501/a3", server: localRef(), service: Service(label: "a3", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 78), demoName: "a3"),
                              provenance: ServiceProvenance(kind: .appInstalled, evidence: "합성", appName: "Sync Studio"), metrics: nil, observedAt: Date(), current: true)
        let nodes = BoardNode.tree([row("a1", app: "Sync Studio"), row("a2", app: "Sync Studio"), failed], groups: [], userGroups: true)
        XCTAssertEqual(nodes[0].parent?.accessibilityLabel, "Sync Studio, 서비스 3개, 실행 2/3, 주의 1")
        XCTAssertEqual(nodes[0].parent?.countText, "3개")
    }

    // MARK: Selecting a parent

    func testSelectingAParentSelectsItsChildrenAndNeverTheParent() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let childRows = Set(sync.children?.compactMap { $0.row?.id } ?? [])
        model.userSelect(nodeIDs: [sync.id], in: nodes)
        XCTAssertEqual(model.selectedIDs, childRows, "the same ‘서비스 N개 선택’ the inspector already shows")
        XCTAssertFalse(model.selectedIDs.contains(sync.id))
        XCTAssertNil(model.selection, "several rows, so the inspector shows the many-selection")
        XCTAssertEqual(model.selectedRows.count, childRows.count)
    }

    func testClickingAChildSelectsThatRowAlone() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let child = try XCTUnwrap(sync.children?.first)
        model.userSelect(nodeIDs: [sync.id], in: nodes)
        model.userSelect(nodeIDs: [child.id], in: nodes)
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(child.row?.id)])
        XCTAssertEqual(model.selection, child.row?.id, "one row: the inspector shows it as before")
    }

    func testTheHighlightOfAParentIsDerivedAndNeverStored() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let kids = try XCTUnwrap(sync.children)
        model.userSelect(nodeIDs: [sync.id], in: nodes)
        var highlighted = model.highlightedNodeIDs(in: nodes)
        XCTAssertTrue(highlighted.contains(sync.id), "a collapsed parent shows that it is selected")
        XCTAssertTrue(kids.allSatisfy { highlighted.contains($0.id) })
        // Command-click one child: the table hands back what it showed minus that child.
        let dropped = kids[0]
        highlighted.remove(dropped.id)
        model.userSelect(nodeIDs: highlighted, in: nodes)
        XCTAssertEqual(model.selectedIDs, Set(kids.dropFirst().compactMap { $0.row?.id }), "one child out; the others stay — the parent id does not bring it back")
        XCTAssertFalse(model.highlightedNodeIDs(in: nodes).contains(sync.id), "no longer every child, so no longer highlighted")
    }

    func testSelectingAnotherRowReplacesAParentSelection() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let other = try XCTUnwrap(nodes.first { $0.row != nil })
        model.userSelect(nodeIDs: [sync.id], in: nodes)
        model.userSelect(nodeIDs: [other.id], in: nodes)
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(other.row?.id)])
    }

    func testExtendingASelectionWithAParentAddsItsChildren() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let other = try XCTUnwrap(nodes.first { $0.row != nil })
        model.userSelect(nodeIDs: [other.id], in: nodes)
        let shown = model.highlightedNodeIDs(in: nodes)
        model.userSelect(nodeIDs: shown.union([sync.id]), in: nodes)
        XCTAssertEqual(model.selectedIDs, Set(sync.children?.compactMap { $0.row?.id } ?? []).union([try XCTUnwrap(other.row?.id)]))
    }

    func testTheContextMenuOfAParentActsOnItsChildrenThroughTheBulkPath() throws {
        let (model, defaults, cleanup) = try makeModel()
        defer { cleanup() }
        _ = defaults
        let nodes = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let rowIDs = BoardNodeSelection.rowIDs(ofNodeIDs: [sync.id], in: nodes)
        XCTAssertEqual(rowIDs, Set(sync.children?.compactMap { $0.row?.id } ?? []))
        let chosen = BoardNodeSelection.rows(ofNodeIDs: [sync.id], in: nodes, among: model.rows)
        XCTAssertEqual(Set(chosen.map(\.id)), rowIDs)
        XCTAssertEqual(model.mineMenuTitle(for: chosen), "내 서비스에 추가 (\(chosen.count)개)")
        model.setMine(chosen, true)
        XCTAssertTrue(chosen.allSatisfy(model.isMine), "one saved change for the whole app")
        XCTAssertEqual(model.mineMenuTitle(for: chosen), "내 서비스에서 제거 (\(chosen.count)개)")
    }

    // MARK: Search and folding state

    func testSearchOpensTheParentsThatHaveMatchesAndClearingItLeavesThemOpen() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = BoardUIState(defaults: defaults, chat: ChatController(model: ScriptedChatModel()))
        XCTAssertTrue(ui.expandedParents.isEmpty, "parents start folded")
        model.query = "sync"
        let found = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(found).first { $0.title == "Sync Studio" })
        ui.searchQueryChanged(model.query, parentIDs: BoardNode.parentIDs(found))
        XCTAssertTrue(ui.expandedParents.contains(sync.id))
        model.query = ""
        ui.searchQueryChanged(model.query, parentIDs: BoardNode.parentIDs(model.displayedNodes(sortOrder: byName)))
        XCTAssertTrue(ui.expandedParents.contains(sync.id), "emptying the search does not fold them again")
        XCTAssertNil(defaults.object(forKey: "expandedParents"), "folding is for the session, never saved")
    }

    func testAParentThatTheSearchDoesNotReachStaysFolded() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = BoardUIState(defaults: defaults, chat: ChatController(model: ScriptedChatModel()))
        model.query = "atlas"
        let found = model.displayedNodes(sortOrder: byName)
        ui.searchQueryChanged(model.query, parentIDs: BoardNode.parentIDs(found))
        XCTAssertNil(parents(found).first { $0.title == "Sync Studio" }, "no matching child, so no parent to open")
        XCTAssertFalse(ui.expandedParents.contains(where: { $0.contains("Sync Studio") }))
    }

    func testSearchFindsAChildInsideAClosedParentAndKeepsTheRowCount() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        model.query = "dev.example.sync"
        XCTAssertGreaterThanOrEqual(model.visible.count, 2)
        let nodes = model.displayedNodes(sortOrder: byName)
        let shown = nodes.flatMap { $0.children?.compactMap(\.row) ?? ($0.row.map { [$0] } ?? []) }
        XCTAssertEqual(shown.count, model.visible.count)
    }

    // MARK: Sorting

    func testTheSortOrderAppliesToParentsAmongThemselvesAndToChildrenWithinAParent() throws {
        let rows = [row("Zed"), row("Sync Updater", app: "Sync Studio"), row("Alpha"), row("Sync Helper", app: "Sync Studio")]
        var nodes = BoardNode.tree(rows, groups: [], userGroups: true)
        nodes = BoardNode.sorted(nodes, using: [BoardRowComparator<BoardNode>(.name)])
        XCTAssertEqual(nodes.map { $0.isParent ? $0.title : ($0.row?.name ?? "") }, ["Alpha", "Sync Studio", "Zed"])
        XCTAssertEqual(nodes[1].children?.compactMap { $0.row?.name }, ["Sync Helper", "Sync Updater"])
        nodes = BoardNode.sorted(nodes, using: [BoardRowComparator<BoardNode>(.name, order: .reverse)])
        XCTAssertEqual(nodes.map { $0.isParent ? $0.title : ($0.row?.name ?? "") }, ["Zed", "Sync Studio", "Alpha"])
        XCTAssertEqual(nodes[1].children?.compactMap { $0.row?.name }, ["Sync Updater", "Sync Helper"])
    }

    func testAParentWithoutATotalSortsLastInBothDirections() throws {
        let complete = [row("a1", app: "Docker"), row("a2", app: "Docker")]
        let partial = [row("b1", app: "Tailscale"), row("b2", app: "Tailscale", running: false)]
        let nodes = BoardNode.tree(complete + partial + [row("solo")], groups: [], userGroups: true)
        for order in [SortOrder.forward, .reverse] {
            let sorted = BoardNode.sorted(nodes, using: [BoardRowComparator<BoardNode>(.cpuMean, order: order)])
            XCTAssertEqual(sorted.last { $0.isParent }?.title, "Tailscale", "the parent whose total is missing is last, like any unknown (\(order))")
            XCTAssertLessThan(try XCTUnwrap(sorted.firstIndex { $0.title == "Docker" }), try XCTUnwrap(sorted.firstIndex { $0.title == "Tailscale" }))
        }
    }

    func testAParentSortsByItsWorstChildWhenSortedByState() throws {
        // The failing app's name sorts after "Docker", so only the children's state — not the name or the ID — can put it first.
        let failed = BoardRow(id: "x|gui/501/f", server: localRef(), service: Service(label: "f", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 1), demoName: "f"),
                              provenance: ServiceProvenance(kind: .appInstalled, evidence: "합성", appName: "Zeta Broken"), metrics: nil, observedAt: Date(), current: true)
        let nodes = BoardNode.tree([row("a1", app: "Docker"), row("a2", app: "Docker"), failed, row("f2", app: "Zeta Broken")], groups: [], userGroups: true)
        let sorted = BoardNode.sorted(nodes, using: [BoardRowComparator<BoardNode>(.state)])
        XCTAssertEqual(sorted.map(\.title), ["Zeta Broken", "Docker"], "attention first, as in the flat list")
        XCTAssertEqual(sorted[0].parent?.stateRank, 0)
        XCTAssertGreaterThan(try XCTUnwrap(sorted[1].parent?.stateRank), 0)
    }

    func testTheOneSortOrderServesTheListAndTheGroupedTable() {
        let list = BoardRowComparator<BoardRow>(.cpuMean, order: .reverse)
        let table: BoardRowComparator<BoardNode> = list.retargeted()
        XCTAssertEqual(table.key, .cpuMean)
        XCTAssertEqual(table.order, .reverse)
    }

    // MARK: Choosing again, and taking a line out
    //
    // The table hands back the set of lines it shows as selected after every click. A parent and its children are shown selected together,
    // so the same hand-back can mean "keep" or "drop" — these fix the cases where a click that keeps the selection used to empty it
    // (Codex review of D-0026, Medium 1), and the command-clicks that really do take a line out.

    // These helpers call `BoardModel.userSelect(nodeIDs:in:)` with the set the table would report; no mouse event and no `Table` binding is
    // involved. The real table path is covered by the DEBUG `GroupingQA` clicks (`evidence/table-clicks-*.txt`).

    /// What the table hands back for a plain click on `id`: that line alone.
    func chooseLine(_ id: String, _ model: BoardModel, _ nodes: [BoardNode]) { model.userSelect(nodeIDs: [id], in: nodes) }

    /// What the table hands back for a command-click on `id`: the lines it shows as selected, with that line added or taken out.
    func toggleLine(_ id: String, _ model: BoardModel, _ nodes: [BoardNode]) {
        var shown = model.highlightedNodeIDs(in: nodes)
        if shown.contains(id) { shown.remove(id) } else { shown.insert(id) }
        model.userSelect(nodeIDs: shown, in: nodes)
    }

    func rowIDs(of parent: BoardNode) -> Set<String> { Set(parent.children?.compactMap { $0.row?.id } ?? []) }

    func testChoosingAnAlreadySelectedParentAgainKeepsItsChildren() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        var nodes = model.displayedNodes(sortOrder: byName)
        let dev = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let kids = rowIDs(of: dev)
        XCTAssertEqual(kids.count, 2)
        chooseLine(dev.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, kids)
        nodes = model.displayedNodes(sortOrder: byName)
        XCTAssertTrue(model.highlightedNodeIDs(in: nodes).isSuperset(of: [dev.id] + (dev.children ?? []).map(\.id)), "the table shows the parent and its children as selected")
        // Clicking the parent again hands back the parent alone — also what a folded parent hands back.
        for _ in 0..<3 {
            chooseLine(dev.id, model, nodes)
            XCTAssertEqual(model.selectedIDs, kids, "the same click on the same parent keeps the selection")
        }
    }

    func testChoosingTheOnlyChildOfAParentOrTheParentKeepsTheRow() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let only = try XCTUnwrap(parents(nodes).first { $0.title == "백그라운드 작업" })
        let child = try XCTUnwrap(only.children?.first)
        let rowID = try XCTUnwrap(child.row?.id)
        XCTAssertEqual(only.children?.count, 1)
        chooseLine(child.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [rowID])
        XCTAssertEqual(model.highlightedNodeIDs(in: nodes), [child.id], "the line that was clicked is the line shown as selected")
        chooseLine(child.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [rowID], "clicking the shown child again keeps it")
        chooseLine(only.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [rowID])
        XCTAssertEqual(model.highlightedNodeIDs(in: nodes), [only.id], "now the parent is the line that was chosen")
        chooseLine(only.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [rowID], "and again")
        chooseLine(child.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [rowID])
    }

    func testChoosingEitherCopyOfARowInTwoGroupsKeepsTheRow() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let atlas = try XCTUnwrap(model.rows.first { $0.service.label == "dev.example.atlas" })
        model.demoCollections.groups[1].members.insert(ServiceCollections.key(atlas))
        let nodes = model.displayedNodes(sortOrder: byName)
        let copies = BoardNode.flattened(nodes).filter { $0.row?.id == atlas.id && $0.id != atlas.id }
        XCTAssertEqual(copies.count, 2, "atlas is under both groups")
        for copy in copies + copies.reversed() {
            chooseLine(copy.id, model, nodes)
            XCTAssertEqual(model.selectedIDs, [atlas.id], "choosing a copy selects the row")
            XCTAssertEqual(Set(copies.map(\.id)).intersection(model.highlightedNodeIDs(in: nodes)), [copy.id], "the copy that was chosen is the one shown as selected")
            chooseLine(copy.id, model, nodes)
            XCTAssertEqual(model.selectedIDs, [atlas.id], "the same copy again keeps the row")
        }
    }

    func testCommandClickTakesOutOneChildAndKeepsTheOthers() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let sync = try XCTUnwrap(parents(nodes).first { $0.title == "Sync Studio" })
        let kids = try XCTUnwrap(sync.children)
        chooseLine(sync.id, model, nodes)
        toggleLine(kids[0].id, model, nodes)
        XCTAssertEqual(model.selectedIDs, Set(kids.dropFirst().compactMap { $0.row?.id }))
        toggleLine(kids[1].id, model, nodes)
        XCTAssertEqual(model.selectedIDs, Set(kids.dropFirst(2).compactMap { $0.row?.id }))
        toggleLine(kids[0].id, model, nodes)
        XCTAssertEqual(model.selectedIDs, Set([kids[0], kids[2]].compactMap { $0.row?.id }), "a line taken out can be put back")
    }

    func testCommandClickOnASelectedParentTakesOutAllItsChildren() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let dev = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let other = try XCTUnwrap(nodes.first { $0.row != nil })
        chooseLine(dev.id, model, nodes)
        toggleLine(dev.id, model, nodes)
        XCTAssertTrue(model.selectedIDs.isEmpty, "the parent was the selected line, and it is out")
        // With another row selected too, only the parent's children go.
        chooseLine(other.id, model, nodes)
        toggleLine(dev.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, Set([try XCTUnwrap(other.row?.id)]).union(rowIDs(of: dev)))
        toggleLine(dev.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(other.row?.id)])
    }

    func testCommandClickOnAFoldedSelectedParentTakesItOut() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let dev = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let other = try XCTUnwrap(nodes.first { $0.row != nil })
        chooseLine(other.id, model, nodes)
        // A folded parent is the only line of it the table can hold, so that is all it hands back.
        model.userSelect(nodeIDs: [other.id, dev.id], in: nodes)
        XCTAssertEqual(model.selectedIDs, rowIDs(of: dev).union([try XCTUnwrap(other.row?.id)]))
        model.userSelect(nodeIDs: [other.id, dev.id], in: nodes)
        XCTAssertEqual(model.selectedIDs, rowIDs(of: dev).union([try XCTUnwrap(other.row?.id)]), "a folded parent that stays selected keeps its children")
        model.userSelect(nodeIDs: [other.id], in: nodes)
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(other.row?.id)], "command-click on the folded parent")
    }

    func testCommandClickOnTheOnlyChildOrOnTheShownCopyTakesTheRowOut() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let atlas = try XCTUnwrap(model.rows.first { $0.service.label == "dev.example.atlas" })
        model.demoCollections.groups[1].members.insert(ServiceCollections.key(atlas))
        let nodes = model.displayedNodes(sortOrder: byName)
        // The only child: a group of one.
        let single = try XCTUnwrap(parents(nodes).first { $0.title == "백그라운드 작업" }?.children?.first { $0.row?.service.label == "dev.example.backup" })
        let solo = try XCTUnwrap(nodes.first { $0.row != nil })
        chooseLine(single.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(single.row?.id)])
        toggleLine(single.id, model, nodes)
        XCTAssertTrue(model.selectedIDs.isEmpty, "the only child, taken out")
        // A row shown in two places: the shown copy goes, and the row with it.
        let copies = BoardNode.flattened(nodes).filter { $0.row?.id == atlas.id && $0.id != atlas.id }
        chooseLine(solo.id, model, nodes)
        toggleLine(copies[0].id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(solo.row?.id), atlas.id])
        let shown = try XCTUnwrap(copies.first { model.highlightedNodeIDs(in: nodes).contains($0.id) })
        toggleLine(shown.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(solo.row?.id)], "taking out the copy that is shown takes the row out")
    }

    func testRowsChosenOneByOneStayShownAsRowsAndNotAsTheirParent() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let dev = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let kids = try XCTUnwrap(dev.children)
        chooseLine(kids[0].id, model, nodes)
        toggleLine(kids[1].id, model, nodes)
        XCTAssertEqual(model.selectedIDs, rowIDs(of: dev), "every child is selected now")
        XCTAssertEqual(model.highlightedNodeIDs(in: nodes), Set(kids.map(\.id)), "still the rows the person chose, not a parent that took their place")
        toggleLine(kids[0].id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(kids[1].row?.id)])
    }

    func testASelectionMadeElsewhereShowsAWholeParentAsTheParentWithItsChildren() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let dev = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let only = try XCTUnwrap(parents(nodes).first { $0.title == "백그라운드 작업" })
        model.userSelect(rowIDs(of: dev))
        XCTAssertEqual(model.highlightedNodeIDs(in: nodes), Set([dev.id]).union((dev.children ?? []).map(\.id)))
        model.userSelect(rowIDs(of: only))
        XCTAssertEqual(model.highlightedNodeIDs(in: nodes), Set((only.children ?? []).map(\.id)), "a parent of one is not shown together with its one child, which could not be told apart")
    }

    // Two groups that hold the same services (Codex re-review of D-0026): choosing one used to show both parents and all four child lines as
    // selected, so taking one child out left the same row selected through the other group's copy.

    /// "개발 환경" and "백그라운드 작업" both hold atlas and database.
    func overlappingGroups(_ model: BoardModel) throws -> (rows: Set<String>, atlas: BoardRow, database: BoardRow) {
        let atlas = try XCTUnwrap(model.rows.first { $0.service.label == "dev.example.atlas" })
        let database = try XCTUnwrap(model.rows.first { $0.service.label == "dev.example.database" })
        model.demoCollections.groups[1].members = [ServiceCollections.key(atlas), ServiceCollections.key(database)]
        return ([atlas.id, database.id], atlas, database)
    }

    func testCommandClickOnAChildOfTwoFullySelectedGroupsTakesThatRowOut() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let (both, atlas, database) = try overlappingGroups(model)
        let nodes = model.displayedNodes(sortOrder: byName)
        let first = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let second = try XCTUnwrap(parents(nodes).first { $0.title == "백그라운드 작업" })
        XCTAssertEqual(rowIDs(of: first), both)
        XCTAssertEqual(rowIDs(of: second), both, "the same two services are under both groups")
        func child(_ parent: BoardNode, _ row: BoardRow) throws -> BoardNode { try XCTUnwrap(parent.children?.first { $0.row?.id == row.id }) }

        chooseLine(first.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, both)
        XCTAssertEqual(model.highlightedNodeIDs(in: nodes), Set([first.id]).union(first.children?.map(\.id) ?? []), "the group that was chosen is shown selected; its twin is not shown a second time")
        toggleLine(try child(first, atlas).id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [database.id], "atlas is out, though the other group holds it too")

        // The same from the other group, and with the other row.
        chooseLine(second.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, both)
        XCTAssertEqual(model.highlightedNodeIDs(in: nodes), Set([second.id]).union(second.children?.map(\.id) ?? []))
        toggleLine(try child(second, database).id, model, nodes)
        XCTAssertEqual(model.selectedIDs, [atlas.id])

        // Taking the whole parent out takes both rows out, and the twin does not bring them back.
        chooseLine(first.id, model, nodes)
        toggleLine(first.id, model, nodes)
        XCTAssertTrue(model.selectedIDs.isEmpty)
    }

    func testAGroupWhoseServicesAnotherGroupAlreadyShowsIsNotShownAsAGroupToo() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let (both, _, _) = try overlappingGroups(model)
        let nodes = model.displayedNodes(sortOrder: byName)
        let first = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let second = try XCTUnwrap(parents(nodes).first { $0.title == "백그라운드 작업" })
        // A selection made elsewhere: one group is shown (the first in the table), never both.
        model.userSelect(both)
        let shown = model.highlightedNodeIDs(in: nodes)
        let blocks = [first, second].filter { shown.contains($0.id) }
        XCTAssertEqual(blocks.count, 1, "a service is shown selected in one place")
        XCTAssertEqual(shown.count, 3, "one parent and its two children")
        // Choosing the other group moves the display to it.
        let chosen = try XCTUnwrap([first, second].first { !shown.contains($0.id) })
        chooseLine(chosen.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, both)
        XCTAssertEqual(model.highlightedNodeIDs(in: nodes), Set([chosen.id]).union(chosen.children?.map(\.id) ?? []))
    }

    func testAnExplicitTakingOutOfAServiceLineIsKeptWhileAnotherCopyStaysInTheSet() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let (both, atlas, database) = try overlappingGroups(model)
        let nodes = model.displayedNodes(sortOrder: byName)
        let first = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let second = try XCTUnwrap(parents(nodes).first { $0.title == "백그라운드 작업" })
        // Whatever the table was shown — here both groups and all four child lines — a line the person took out of the set is taken out, even
        // though another line of the same row is still in it.
        let shown = Set([first, second].flatMap { [$0.id] + ($0.children ?? []).map(\.id) })
        let atlasInFirst = try XCTUnwrap(first.children?.first { $0.row?.id == atlas.id }).id
        let taken = BoardNodeSelection.rows(afterTableSet: shown.subtracting([atlasInFirst]), shown: shown, nodes: nodes)
        XCTAssertEqual(taken, [database.id])
        // A click on a copy of the row that was not shown is a choice of the row, even though the shown copy left the set.
        let atlasInSecond = try XCTUnwrap(second.children?.first { $0.row?.id == atlas.id }).id
        let moved = BoardNodeSelection.rows(afterTableSet: [atlasInSecond], shown: [atlasInFirst], nodes: nodes)
        XCTAssertEqual(moved, [atlas.id])
        XCTAssertEqual(both.count, 2)
    }

    // A click on one line of a selection of several makes SwiftUI's `Table` report an empty set while the table itself has that line selected
    // (seen with real mouse events, also with grouping off). The board reads the table's own selection for that report.

    func testAnEmptyReportIsReadAsTheLinesTheTableReallyHas() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let dev = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        let kids = try XCTUnwrap(dev.children)
        let kidRows = rowIDs(of: dev)
        chooseLine(dev.id, model, nodes)
        XCTAssertEqual(model.selectedIDs, kidRows)
        // Click on the parent again: the report is empty, the table has the parent.
        model.userSelect(nodeIDs: [], in: nodes, tableNow: { [dev.id] })
        XCTAssertEqual(model.selectedIDs, kidRows, "a second click on the selected parent keeps its children")
        // Click on one child: the table has that child alone.
        model.userSelect(nodeIDs: [], in: nodes, tableNow: { [kids[1].id] })
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(kids[1].row?.id)], "the click narrows the selection to that child")
        // The same on a plain list: a click on one row of two selected rows.
        let other = try XCTUnwrap(nodes.first { $0.row != nil })
        model.userSelect(nodeIDs: [kids[0].id, other.id], in: nodes)
        model.userSelect(nodeIDs: [], in: nodes, tableNow: { [other.id] })
        XCTAssertEqual(model.selectedIDs, [try XCTUnwrap(other.row?.id)])
    }

    func testAnEmptyReportStaysEmptyWhenTheTableHasNothingSelected() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let dev = try XCTUnwrap(parents(nodes).first { $0.title == "개발 환경" })
        chooseLine(dev.id, model, nodes)
        // Command-click on the last selected line, or a click on empty space: the table is empty too, so the selection is.
        model.userSelect(nodeIDs: [], in: nodes, tableNow: { [] })
        XCTAssertTrue(model.selectedIDs.isEmpty)
        chooseLine(dev.id, model, nodes)
        model.userSelect(nodeIDs: [], in: nodes, tableNow: { nil })
        XCTAssertTrue(model.selectedIDs.isEmpty, "when the table cannot be asked, the report is taken as it came")
        // A report that is not empty is never second-guessed.
        chooseLine(dev.id, model, nodes)
        model.userSelect(nodeIDs: [nodes.first { $0.row != nil }!.id], in: nodes, tableNow: { [dev.id] })
        XCTAssertEqual(model.selectedIDs.count, 1)
    }

    func testTheLinesOfATableFollowWhatIsOpen() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let nodes = model.displayedNodes(sortOrder: byName)
        let open = BoardNode.parentIDs(nodes)
        let all = BoardNode.visibleLines(nodes, expanded: open).map(\.id)
        XCTAssertEqual(all, BoardNode.flattened(nodes).map(\.id), "with every parent open, a table shows every line, parents before their children")
        let folded = BoardNode.visibleLines(nodes, expanded: []).map(\.id)
        XCTAssertEqual(folded, nodes.map(\.id), "folded parents show no children")
        let first = try XCTUnwrap(parents(nodes).first)
        let some = BoardNode.visibleLines(nodes, expanded: [first.id]).map(\.id)
        XCTAssertEqual(some.count, nodes.count + (first.children?.count ?? 0))
    }

    // MARK: Right-click targets

    func testTheRightClickTargetsAreComputedOnceAndStayFastForThreeThousandRows() {
        let server = localRef()
        let rows = (0..<3_000).map { row("svc.\($0)", on: server, app: $0 % 3 == 0 ? "App \($0 % 400)" : nil, cpu: false) }
        let grouped = BoardNode.sorted(BoardNode.tree(rows, groups: [], userGroups: true), using: [BoardRowComparator<BoardNode>(.name)])
        let flat = BoardNode.flat(rows)
        let firstParent = grouped.first { $0.isParent }
        let started = Date()
        // ⌘A and then a right-click: every line of the table is a target.
        let everythingGrouped = BoardNodeSelection.rows(ofNodeIDs: Set(BoardNode.flattened(grouped).map(\.id)), in: grouped, among: rows)
        let everythingFlat = BoardNodeSelection.rows(ofNodeIDs: Set(flat.map(\.id)), in: flat, among: rows)
        let oneParent = BoardNodeSelection.rows(ofNodeIDs: [firstParent?.id ?? ""], in: grouped, among: rows)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(Set(everythingGrouped.map(\.id)), Set(rows.map(\.id)))
        XCTAssertEqual(Set(everythingFlat.map(\.id)), Set(rows.map(\.id)))
        XCTAssertEqual(oneParent.count, firstParent?.rowIDs.count)
        print("right-click targets for 3,000 rows (three menus): \(Int(elapsed * 1000)) ms")
        XCTAssertLessThan(elapsed, 0.5, "the targets are worked out once, not once per service: \(elapsed) s")
    }

    // MARK: Search opens parents

    func testTypingASearchOpensEveryParentAndARefreshOpensOnlyTheNewOnes() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = BoardUIState(defaults: defaults, chat: ChatController(model: ScriptedChatModel()))
        let p1 = "app:s|One", p2 = "app:s|Two", fresh = "app:s|New"
        ui.searchQueryChanged("sync", parentIDs: [p1, p2])
        XCTAssertEqual(ui.expandedParents, [p1, p2])
        ui.expandedParents.remove(p1)   // the person folds one while searching
        ui.openNewParents(query: "sync", previous: [p1, p2], current: [p2, p1])
        XCTAssertEqual(ui.expandedParents, [p2], "a refresh that only reorders the same parents opens nothing")
        ui.openNewParents(query: "sync", previous: [p1, p2], current: [p1, p2, fresh])
        XCTAssertEqual(ui.expandedParents, [p2, fresh], "only the parent that appeared opens; the one the person folded stays folded")
        ui.openNewParents(query: "", previous: [], current: [p1, "app:s|Other"])
        XCTAssertEqual(ui.expandedParents, [p2, fresh], "no search, no opening")
        ui.searchQueryChanged("sync s", parentIDs: [p1, p2, fresh])
        XCTAssertEqual(ui.expandedParents, [p1, p2, fresh], "a new query opens every parent that holds a match, even if the same parents were there before")
    }

    func testTheParentsOfATableDoNotDependOnItsOrder() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let byName = BoardNode.parentIDs(model.displayedNodes(sortOrder: self.byName))
        let byLoad = BoardNode.parentIDs(model.displayedNodes(sortOrder: [BoardRowComparator(.cpuMean, order: .reverse)]))
        let byNameBackwards = BoardNode.parentIDs(model.displayedNodes(sortOrder: [BoardRowComparator(.name, order: .reverse)]))
        XCTAssertFalse(byName.isEmpty)
        XCTAssertEqual(byName, byLoad, "what the view watches is a set, so a refresh that reorders the lines changes nothing")
        XCTAssertEqual(byName, byNameBackwards)
    }

    // MARK: Where the control applies

    func testTheGroupingControlIsOffWhereTheListFoldsItsGroupsItself() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let group = try XCTUnwrap(model.collections.groups.first)
        for filter in ["내 서비스", group.filter] {
            model.filter = filter
            XCTAssertTrue(model.showsManagedList, filter)
            XCTAssertFalse(model.groupingAvailable, filter)
            XCTAssertTrue(model.grouping, "the saved choice is not touched by looking at such a list")
        }
        for filter in ["전체 서비스", "앱이 설치함", "직접 띄움", "주의 필요", "즐겨찾기", "예약 작업", "내 LaunchAgents", "server-group:00000000-0000-4000-8000-000000000001:x:y"] {
            model.filter = filter
            XCTAssertFalse(model.showsManagedList, filter)
            XCTAssertTrue(model.groupingAvailable, filter)
        }
        model.filter = "전체 서비스"
        XCTAssertTrue(model.groupsFoldInList)
        model.filter = group.filter
        XCTAssertFalse(model.groupsFoldInList, "the core rule for group filters is kept as it was: no group nested in a group")
        XCTAssertEqual(GroupingControl.value(available: false, on: true), "이 화면은 그룹별로 이미 접혀 있습니다")
        XCTAssertEqual(GroupingControl.value(available: false, on: false), "이 화면은 그룹별로 이미 접혀 있습니다")
        XCTAssertEqual(GroupingControl.value(available: true, on: true), "켜짐")
        XCTAssertEqual(GroupingControl.value(available: true, on: false), "꺼짐")
        XCTAssertTrue(GroupingControl.help(available: false).contains("이 화면은 그룹별로 이미 접혀 있습니다"))
        XCTAssertTrue(GroupingControl.help(available: false).contains(AppShortcut.grouping.display))
        XCTAssertFalse(GroupingControl.help(available: true).contains("이 화면은 그룹별로 이미 접혀 있습니다"))
    }

    // MARK: Totals tooltips

    func testATotalTooltipSaysWhatIsMissingForThatMetricAlone() throws {
        // One child has its memory but no CPU yet (first sample): the memory total is shown and must not be explained as missing.
        let nodes = BoardNode.tree([row("a1", app: "Docker"), row("a2", app: "Docker", firstSample: true)], groups: [], userGroups: true)
        let parent = try XCTUnwrap(nodes[0].parent)
        XCTAssertNotNil(parent.summary.rssBytes)
        XCTAssertNil(parent.summary.cpuInterval)
        XCTAssertNil(parent.summary.cpuMean)
        XCTAssertEqual(parent.totalHelp(.memory), "묶음 2개의 주 프로세스 RSS 합계")
        XCTAssertEqual(parent.totalHelp(.cpuInterval), "합계를 내지 않았습니다. 구간 CPU 값이 없는 서비스가 1개 있어 일부만 더하지 않습니다.")
        XCTAssertEqual(parent.totalHelp(.cpuMean), "합계를 내지 않았습니다. 1분 평균 CPU 값이 없는 서비스가 1개 있어 일부만 더하지 않습니다.")
        let none = try XCTUnwrap(BoardNode.tree([row("b1", app: "Tail", running: false), row("b2", app: "Tail", running: false)], groups: [], userGroups: true)[0].parent)
        XCTAssertEqual(none.totalHelp(.memory), "합계를 내지 않았습니다. 주 프로세스 RSS 값이 없는 서비스가 2개 있어 일부만 더하지 않습니다.")
        let full = try XCTUnwrap(BoardNode.tree([row("c1", app: "Full"), row("c2", app: "Full"), row("c3", app: "Full")], groups: [], userGroups: true)[0].parent)
        XCTAssertEqual(full.totalHelp(.cpuMean), "묶음 3개의 1분 평균 CPU 합계")
    }

    func testEachTotalTooltipUsesItsOwnCount() {
        // Three different counts (interval 3, mean 1, memory 2), so a tooltip that read another metric's count would show.
        func member(_ id: String, _ cpu: Double?, _ mean: Double?, _ rss: Double?) -> GroupingMember {
            GroupingMember(id: id, serverID: UUID(), memberKey: id, sourceKind: .appInstalled, appName: "X", state: .running, current: true, needsAttention: false,
                           cpuInterval: cpu, cpuMean: mean, rssBytes: rss)
        }
        let summary = GroupSummary([member("m1", nil, nil, nil), member("m2", nil, 1, 1), member("m3", nil, 1, nil), member("m4", 1, 1, 1)])
        let parent = BoardNode.Parent(isApp: true, title: "X", server: localRef(), summary: summary, provenance: nil, current: true, stateRank: 0, rowIDs: ["m1", "m2", "m3", "m4"])
        XCTAssertTrue(parent.totalHelp(.cpuInterval).contains("구간 CPU 값이 없는 서비스가 3개"), parent.totalHelp(.cpuInterval))
        XCTAssertTrue(parent.totalHelp(.cpuMean).contains("1분 평균 CPU 값이 없는 서비스가 1개"), parent.totalHelp(.cpuMean))
        XCTAssertTrue(parent.totalHelp(.memory).contains("주 프로세스 RSS 값이 없는 서비스가 2개"), parent.totalHelp(.memory))
    }

    // MARK: Scale

    /// A busy Mac has a little over a thousand launchd services. Folding and sorting them runs on every refresh of the table, so it has to stay
    /// far below a frame. The bound is generous (a debug build takes tens of milliseconds) so only a change of complexity trips it.
    func testFoldingAndSortingAThousandRowsStaysFast() {
        let server = localRef()
        let rows = (0..<3_000).map { index in
            row("svc.\(index)", on: server, app: index % 3 == 0 ? "App \(index % 400)" : nil, running: index % 5 != 0, cpu: index % 7 != 0)
        }
        let groups = [ServiceGroup(name: "큰 그룹", members: Set(rows.prefix(500).map(ServiceCollections.key)))]
        let started = Date()
        let nodes = BoardNode.sorted(BoardNode.tree(rows, groups: groups, userGroups: true), using: [BoardRowComparator<BoardNode>(.cpuMean, order: .reverse)])
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThan(nodes.count, 100)
        XCTAssertEqual(Set(BoardNode.flattened(nodes).compactMap { $0.row?.id }), Set(rows.map(\.id)), "every row is shown")
        print("grouping 3,000 rows: \(Int(elapsed * 1000)) ms")
        XCTAssertLessThan(elapsed, 2.0, "3,000 rows folded and sorted in \(elapsed) s")
    }

    // MARK: Staying out of the way

    func testGroupingDoesNotChangeWhatTheBoardCountsOrSelects() throws {
        let (model, _, cleanup) = try makeModel()
        defer { cleanup() }
        let before = (model.visible.map(\.id), model.attention, model.showsMyServicesEmptyState, model.categoryCounts)
        model.grouping = false
        let after = (model.visible.map(\.id), model.attention, model.showsMyServicesEmptyState, model.categoryCounts)
        XCTAssertEqual(before.0, after.0)
        XCTAssertEqual(before.1, after.1)
        XCTAssertEqual(before.2, after.2)
        XCTAssertEqual(before.3, after.3)
        model.demoCollections = ServiceCollections()
        model.filter = "내 서비스"
        XCTAssertTrue(model.showsMyServicesEmptyState, "the empty state is decided by rows, not by parents")
    }
}
