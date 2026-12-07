import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// Source categories in the board model: sidebar filters, overrides and sorting. Synthetic data and per-test defaults only.
final class OriginTests: XCTestCase {
    @MainActor
    func testDemoShowsEveryCategoryAndOldCollectorRowsAsUnclassified() throws {
        let suite = "lb-origin-ui-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        XCTAssertEqual(model.filter, "내 서비스", "the board opens on the person's own services; the source categories are filters one click away")
        XCTAssertEqual(BoardModel.originFilters, ["직접 띄움", "앱이 설치함", "macOS 기본", "미분류"])
        for kind in ServiceSourceKind.allCases {
            model.filter = kind.title
            XCTAssertFalse(model.visible.isEmpty, "\(kind) has demo rows")
            XCTAssertTrue(model.visible.allSatisfy { $0.provenance.kind == kind })
        }
        let mini = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.miniID })
        let miniRows = model.remoteRows(mini)
        XCTAssertFalse(miniRows.isEmpty)
        XCTAssertTrue(miniRows.allSatisfy { $0.provenance.legacyCollector }, "the demo Mini stands in for an older collector")
        XCTAssertTrue(model.rows.contains { $0.provenance.kind == .appInstalled && $0.provenance.appName != nil })
        XCTAssertTrue(model.rows.contains { $0.provenance.homebrew })
        // Search reaches the installing app's name.
        model.filter = "전체 서비스"
        model.query = "Sync Studio"
        // Every demo row of that app, on every server, and no other (D-0026 gave the demo several services of "Sync Studio").
        let ofThatApp = Set(model.rows.filter { $0.provenance.appName == "Sync Studio" }.map(\.service.label))
        XCTAssertTrue(ofThatApp.contains("dev.example.sync"))
        XCTAssertEqual(Set(model.visible.map(\.service.label)), ofThatApp)
    }

    @MainActor
    func testOverrideMovesRowBetweenCategoriesAndRevertsInDemoWithoutPersisting() throws {
        let suite = "lb-origin-ui-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let row = try XCTUnwrap(model.rows.first { $0.server.isLocal && $0.service.label == "dev.example.preview" })
        XCTAssertEqual(row.provenance.kind, .unclassified)
        model.setOrigin(row, .launched)
        let changed = try XCTUnwrap(model.rows.first { $0.id == row.id })
        XCTAssertEqual(changed.provenance.kind, .launched)
        XCTAssertTrue(changed.provenance.manual)
        XCTAssertTrue(changed.provenance.evidence.hasPrefix("직접 지정"))
        model.filter = ServiceSourceKind.launched.title
        XCTAssertTrue(model.visible.contains { $0.id == row.id })
        model.setOrigin(changed, nil)
        XCTAssertEqual(model.rows.first { $0.id == row.id }?.provenance, row.provenance)
        XCTAssertNil(defaults.object(forKey: ProvenanceOverrides.key), "demo overrides must not persist")
    }

    @MainActor
    func testLiveOverrideIsSavedAndRestoredByServiceID() throws {
        let suite = "lb-origin-ui-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: false)
        model.services = [Service(label: "dev.example.synthetic", domain: "gui/501")]
        let row = try XCTUnwrap(model.localRows.first)
        model.setOrigin(row, .appInstalled)
        XCTAssertEqual(defaults.dictionary(forKey: ProvenanceOverrides.key) as? [String: String], ["local|gui/501/dev.example.synthetic": "appInstalled"])

        let reopened = BoardModel(preferences: defaults, demo: false)
        reopened.services = model.services
        XCTAssertEqual(reopened.localRows.first?.provenance.kind, .appInstalled)
        XCTAssertEqual(reopened.localRows.first?.provenance.manual, true)
        reopened.setOrigin(try XCTUnwrap(reopened.localRows.first), nil)
        XCTAssertEqual(reopened.localRows.first?.provenance.kind, .unclassified)
        XCTAssertNil(defaults.object(forKey: ProvenanceOverrides.key))
    }

    func testOriginSortGroupsByCategoryThenAppName() {
        let rows = [BoardLogicTests.Row(id: "1", sortOrigin: "3|"), BoardLogicTests.Row(id: "2", sortOrigin: "1|Zeta"), BoardLogicTests.Row(id: "3", sortOrigin: "0|"),
                    BoardLogicTests.Row(id: "4", sortOrigin: "1|Alpha")]
        XCTAssertEqual(rows.sorted(using: BoardRowComparator<BoardLogicTests.Row>(.origin)).map(\.id), ["3", "4", "2", "1"])
        XCTAssertEqual(rows.sorted(using: BoardRowComparator<BoardLogicTests.Row>(.origin, order: .reverse)).map(\.id), ["1", "2", "4", "3"])
    }
}

/// Review #8: the checked menu item and the collector-mode hydrate path.
final class OriginMenuTests: XCTestCase {
    @MainActor
    func testToggleSemantics() throws {
        let suite = "lb-origin-menu-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        func row() throws -> BoardRow { try XCTUnwrap(model.rows.first { $0.server.isLocal && $0.service.label == "dev.example.atlas" }) }
        XCTAssertEqual(try row().provenance.kind, .launched)
        // Unchecking the automatically checked category changes nothing.
        model.toggleOrigin(try row(), .launched, checked: false)
        XCTAssertFalse(try row().provenance.manual)
        // Checking another category pins it; unchecking that manual category returns to automatic.
        model.toggleOrigin(try row(), .appInstalled, checked: true)
        XCTAssertEqual(try row().provenance.kind, .appInstalled)
        XCTAssertTrue(try row().provenance.manual)
        model.toggleOrigin(try row(), .appInstalled, checked: false)
        XCTAssertEqual(try row().provenance.kind, .launched)
        XCTAssertFalse(try row().provenance.manual)
        // Checking the automatic category pins it as a manual choice.
        model.toggleOrigin(try row(), .launched, checked: true)
        XCTAssertTrue(try row().provenance.manual)
    }

    func testHydrateKeepsCollectorProvenanceForJobsWithoutStandardDefinition() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lb-hydrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let registered = ServiceProvenance(kind: .appInstalled, evidence: "macOS 서비스 관리(SMAppService)가 ‘Example’ 앱으로 등록한 서비스입니다.", appName: "Example")
        let snapshot = MonitorSnapshot(serverID: ServerID(UUID()), collectorSessionID: CollectorSessionID(), sequence: 1, observedAt: Date(), generatedAt: Date(),
                                       collection: CollectionStatus(state: .ok, lastAttemptAt: nil, lastSuccessAt: nil, consecutiveFailures: 0, lastError: nil),
                                       store: StoreStatus(available: true, lastError: nil, lastWriteAt: nil, rawRetentionSeconds: 1, aggregateRetentionSeconds: 1, maxRawRows: 1, maxAggregateRows: 1),
                                       services: [ServiceSnapshot(domain: "gui/77777", label: "dev.example.smapp", state: .running, observed: true, pid: 5, lastExitStatus: 0,
                                                                  scheduled: false, hasDefinition: false, metrics: nil, provenance: registered)],
                                       definitionWarnings: 0, emptyDefinitions: 0)
        let hydrated = BoardModel.hydrate(snapshot, home: home, uid: 77777)
        XCTAssertEqual(hydrated.services.first { $0.label == "dev.example.smapp" }?.provenance, registered)
    }
}
