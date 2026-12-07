import XCTest
import SwiftUI
@testable import LaunchBoard
import LaunchBoardCore

/// D-0025 with the real `BoardModel` (the synthetic demo board, or a live one over a temporary collections file): the empty "내 서비스" is
/// resolved by the sheet's own buttons, a dismissed service stays out the next time, and each button is one save. No test here calls the
/// system model: the sheet gets a fake.
@MainActor
final class SetupAssistantBoardTests: XCTestCase {
    func wait(_ message: String = "", timeout: TimeInterval = 5, _ condition: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        var satisfied = condition()
        while !satisfied && Date() < end {
            try? await Task.sleep(for: .milliseconds(5))
            satisfied = condition()
        }
        XCTAssertTrue(satisfied, message)
    }

    func makeDemoBoard() throws -> (BoardModel, cleanup: () -> Void) {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        model.demoCollections = ServiceCollections()
        return (model, { defaults.removePersistentDomain(forName: suite) })
    }

    final class SaveLog: @unchecked Sendable {
        private let lock = NSLock()
        private var revisions: [String] = []
        func record(_ revision: String) { lock.lock(); revisions.append(revision); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return revisions.count }
    }

    /// A live board over its own temporary collector root and collections file: it reads and writes nothing of this Mac's.
    func makeLiveBoard() throws -> (BoardModel, store: ServiceCollectionStore, log: SaveLog, cleanup: () -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-setup-\(UUID().uuidString)", isDirectory: true)
        let log = SaveLog()
        let store = ServiceCollectionStore(url: directory.appendingPathComponent("groups.json"), didSave: { log.record($0) })
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let live = BoardModel(preferences: defaults, demo: false, testCollectorRoot: directory.appendingPathComponent("collector", isDirectory: true), collectionStore: store)
        return (live, store, log, { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) })
    }

    func liveRows(_ live: BoardModel, labels: [String], kind: ServiceSourceKind = .launched) -> [BoardRow] {
        labels.map { label in
            BoardRow(id: "local|gui/501/\(label)", server: live.localRef, service: Service(label: label, domain: "gui/501", runtime: RuntimeEntry(pid: 10, exit: 0)),
                     provenance: ServiceProvenance(kind: kind, evidence: "실행 대상이 스크립트입니다."), metrics: nil, observedAt: nil, current: true)
        }
    }

    // MARK: The empty state and the entry points

    func testTheSheetOpensFromAStateThatThreeEntryPointsShareAndStartsClosed() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = BoardUIState(defaults: defaults, chat: ChatController(model: ScriptedChatModel()))
        XCTAssertFalse(ui.setupShown, "the board opens without the sheet")
        ui.setupShown = true
        XCTAssertTrue(ui.setupShown)
        ui.setupShown = false
        XCTAssertFalse(ui.setupShown)
    }

    func testTheSheetIsOfferedWhereTheEmptyStateIsAndTheAccessoryRendersAButton() throws {
        let (model, cleanup) = try makeDemoBoard()
        defer { cleanup() }
        XCTAssertTrue(model.showsMyServicesEmptyState)
        var opened = 0
        let view = MyServicesEmptyView(scopeName: "이 Mac", counts: model.categoryCounts, choose: { _ in }) { Button("도우미로 찾기…") { opened += 1 } }
        _ = view.body
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(SetupAssistantSheet.minimumSize, CGSize(width: 720, height: 520))
    }

    // MARK: Choosing on the demo board

    func testCheckingAndAddingResolvesTheEmptyMyServicesAndTheRowsAreMine() async throws {
        let (model, cleanup) = try makeDemoBoard()
        defer { cleanup() }
        XCTAssertTrue(model.showsMyServicesEmptyState)
        let assistant = SetupAssistantController.board(model, assistantModel: FakeSetupModel(.preparing))
        assistant.start()
        let offered = assistant.offered
        XCTAssertFalse(offered.isEmpty)
        XCTAssertFalse(offered.contains { $0.kind == .macOS }, "macOS's own services are not offered")
        let pick = Array(offered.prefix(3))
        for row in pick { assistant.setChecked(row.key, true) }
        assistant.addChecked()
        XCTAssertNil(assistant.failure)
        XCTAssertEqual(model.collections.mine, Set(pick.map(\.key)))
        XCTAssertFalse(model.showsMyServicesEmptyState, "the empty state is gone")
        XCTAssertEqual(Set(model.visible.map { ServiceCollections.key($0) }), Set(pick.map(\.key)), "and 내 서비스 lists exactly what was added")
        XCTAssertFalse(assistant.offered.contains { pick.map(\.key).contains($0.key) })
    }

    func testTheDemoScopeShowsAServerThatIsNotConnectedAsNotConnectedAndNeverOffersIt() async throws {
        let (model, cleanup) = try makeDemoBoard()
        defer { cleanup() }
        model.scope = .all
        let mini = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.miniID })
        let miniKeys = Set(model.remoteRows(mini).map { ServiceCollections.key($0) })
        XCTAssertFalse(miniKeys.isEmpty)
        XCTAssertTrue(model.remoteRows(mini).allSatisfy { !$0.current }, "Mini dropped its connection in the demo")
        let assistant = SetupAssistantController.board(model, assistantModel: FakeSetupModel(.preparing))
        assistant.start()
        XCTAssertTrue(Set(assistant.offered.map(\.key)).isDisjoint(with: miniKeys))
        XCTAssertTrue(miniKeys.isSubset(of: Set(assistant.disconnected.map(\.key))), "shown, as not connected")
    }

    func testARemoteServersScopeOffersThatServersServicesOnly() async throws {
        let (model, cleanup) = try makeDemoBoard()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        model.selectServer(.server(studio.id))
        let assistant = SetupAssistantController.board(model, assistantModel: FakeSetupModel(.preparing))
        assistant.start()
        XCTAssertFalse(assistant.offered.isEmpty)
        XCTAssertTrue(assistant.offered.allSatisfy { !$0.isLocalServer && $0.serverName == studio.descriptor.name })
        XCTAssertTrue(assistant.offered.allSatisfy { $0.definitionPath == nil }, "a remote service has no definition to read")
    }

    func testDismissingTheRestIsRememberedAndTheNextSheetDoesNotOfferThem() async throws {
        let (model, cleanup) = try makeDemoBoard()
        defer { cleanup() }
        let first = SetupAssistantController.board(model, assistantModel: FakeSetupModel(.preparing))
        first.start()
        let all = first.offered
        let keep = try XCTUnwrap(all.first)
        first.setChecked(keep.key, true)
        first.dismissUnchecked()
        XCTAssertEqual(model.collections.dismissed, Set(all.dropFirst().map(\.key)))
        XCTAssertTrue(model.collections.mine.isEmpty)
        first.cancel()

        let second = SetupAssistantController.board(model, assistantModel: FakeSetupModel(.preparing))
        second.start()
        XCTAssertEqual(second.offered.map(\.key), [keep.key], "only what was not dismissed")
        XCTAssertEqual(second.selection.skipped.count, all.count - 1)
        second.showsSkipped = true
        XCTAssertEqual(second.checkable.count, all.count, "the toggle brings them back")
    }

    func testTheModelsAnswersNeverChangeAListOnTheirOwn() async throws {
        let (model, cleanup) = try makeDemoBoard()
        defer { cleanup() }
        let before = (model.collections.mine, model.collections.dismissed, model.collections.groups)
        let assistant = SetupAssistantController.board(model, assistantModel: FakeSetupModel(behavior: FakeSetupModel.answerByCode(.mine)))
        assistant.start()
        await wait("every explanation is in") { assistant.phase == .finished }
        XCTAssertFalse(assistant.notes.isEmpty)
        XCTAssertEqual(assistant.suggestedMine.count, assistant.notes.count, "everything is suggested as mine")
        XCTAssertTrue(assistant.checked.isEmpty)
        XCTAssertEqual(model.collections.mine, before.0)
        XCTAssertEqual(model.collections.dismissed, before.1)
        XCTAssertEqual(model.collections.groups, before.2)
        XCTAssertTrue(model.showsMyServicesEmptyState, "after the whole run, still nothing is mine")
    }

    func testTheDemoSheetNeverReadsDefinitionsAndStillNamesTheProgram() async throws {
        let (model, cleanup) = try makeDemoBoard()
        defer { cleanup() }
        let assistant = SetupAssistantController.board(model, assistantModel: FakeSetupModel(behavior: FakeSetupModel.answerByCode(.unsure)))
        assistant.start()
        await wait { assistant.phase == .finished }
        let atlas = try XCTUnwrap(assistant.offered.first { $0.label == "dev.example.atlas" })
        XCTAssertEqual(assistant.facts(for: atlas)?.programLocation, "~/…/atlas-api.js")
        XCTAssertEqual(assistant.facts(for: atlas)?.interpreter, "node")
    }

    // MARK: Saving on a live board: one save a button

    func testAddingManyRowsIsOneSaveAndTheFileHoldsThem() async throws {
        let (live, store, log, cleanup) = try makeLiveBoard()
        defer { cleanup() }
        let rows = liveRows(live, labels: (0..<6).map { "dev.example.row\($0)" })
        let assistant = SetupAssistantController(model: FakeSetupModel(.preparing), rows: { rows.map(\.setupCandidate) }, collections: { (live.collections.mine, live.collections.dismissed) },
                                                 commit: { live.applySetupChange($0) }, enrich: { _ in nil })
        assistant.start()
        XCTAssertEqual(log.count, 0, "opening the sheet saves nothing")
        for row in assistant.offered.prefix(5) { assistant.setChecked(row.key, true) }
        assistant.addChecked()
        XCTAssertNil(live.collectionError)
        XCTAssertEqual(log.count, 1, "five rows are one save")
        XCTAssertEqual(try store.load().mine.count, 5)
        XCTAssertEqual(live.collections.mine.count, 5)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1, "nothing was dismissed, so the file is still readable by the collector installed before D-0025")
    }

    func testDismissingTheRestIsOneSaveAndWritesVersionTwo() async throws {
        let (live, store, log, cleanup) = try makeLiveBoard()
        defer { cleanup() }
        let rows = liveRows(live, labels: (0..<4).map { "dev.example.row\($0)" })
        let assistant = SetupAssistantController(model: FakeSetupModel(.preparing), rows: { rows.map(\.setupCandidate) }, collections: { (live.collections.mine, live.collections.dismissed) },
                                                 commit: { live.applySetupChange($0) }, enrich: { _ in nil })
        assistant.start()
        assistant.setChecked(assistant.offered[0].key, true)
        assistant.dismissUnchecked()
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(try store.load().dismissed.count, 3)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 2)
        XCTAssertEqual((json["dismissed"] as? [String])?.count, 3)
        assistant.reviveChecked()
        XCTAssertEqual(log.count, 1, "nothing skipped is checked, so nothing is saved")
    }

    func testAnEditMadeElsewhereSinceTheLastRefreshIsMergedNotRefused() async throws {
        let (live, store, _, cleanup) = try makeLiveBoard()
        defer { cleanup() }
        let rows = liveRows(live, labels: ["dev.example.a", "dev.example.b"])
        live.reloadCollections()
        // The collector, the CLI or another window saves a group after the board last read the file.
        _ = try store.change { try $0.saveGroup(id: nil, name: "다른 창에서 만든 그룹") }
        let assistant = SetupAssistantController(model: FakeSetupModel(.preparing), rows: { rows.map(\.setupCandidate) }, collections: { (live.collections.mine, live.collections.dismissed) },
                                                 commit: { live.applySetupChange($0) }, enrich: { _ in nil })
        assistant.start()
        assistant.setChecked(assistant.offered[0].key, true)
        assistant.addChecked()
        XCTAssertNil(assistant.failure, "a sentence about a changed file would be a refusal; none")
        let saved = try store.load()
        XCTAssertEqual(saved.groups.map(\.name), ["다른 창에서 만든 그룹"], "the other edit is kept")
        XCTAssertEqual(saved.mine.count, 1)
    }

    func testAFileTheBoardCannotReadIsKeptAndTheSheetSaysSo() async throws {
        let (live, store, _, cleanup) = try makeLiveBoard()
        defer { cleanup() }
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let future = Data(#"{"version":3,"mine":[],"groups":[]}"#.utf8)
        try future.write(to: store.url)
        let rows = liveRows(live, labels: ["dev.example.a"])
        let assistant = SetupAssistantController(model: FakeSetupModel(.preparing), rows: { rows.map(\.setupCandidate) }, collections: { (live.collections.mine, live.collections.dismissed) },
                                                 commit: { live.applySetupChange($0) }, enrich: { _ in nil })
        assistant.start()
        assistant.setChecked(assistant.offered[0].key, true)
        assistant.addChecked()
        XCTAssertNotNil(assistant.failure)
        XCTAssertEqual(try Data(contentsOf: store.url), future, "the file is not rewritten")
        XCTAssertEqual(assistant.checked.count, 1)
    }
}
