import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// The "이 서비스 설명" item of the Services menu and the table's context menu. A scripted model stands in for Apple Intelligence,
/// so nothing here calls the real one.
@MainActor
final class ExplainMenuTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var savedInspectorShown: Any?
    private var savedInspectorPane: Any?

    override func setUp() async throws {
        suite = "lb-explain-menu-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        // `BoardUIState` stores the inspector flag in the standard defaults; put it back so the test leaves nothing behind.
        savedInspectorShown = UserDefaults.standard.object(forKey: "inspectorShown")
        savedInspectorPane = UserDefaults.standard.object(forKey: "inspectorPane")
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        if let savedInspectorShown { UserDefaults.standard.set(savedInspectorShown, forKey: "inspectorShown") } else { UserDefaults.standard.removeObject(forKey: "inspectorShown") }
        if let savedInspectorPane { UserDefaults.standard.set(savedInspectorPane, forKey: "inspectorPane") } else { UserDefaults.standard.removeObject(forKey: "inspectorPane") }
    }

    func makeRow(_ label: String = "dev.example.sync", local: Bool = true, current: Bool = true) -> BoardRow {
        let server = ServerRef(descriptorID: UUID(), name: local ? "Mac" : "Studio", isLocal: local, serverID: local ? nil : ServerID(UUID()), host: local ? nil : "studio.example.invalid")
        let service = Service(label: label, domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 78))
        return BoardRow(id: "\(local ? "local" : "remote")|gui/501/\(label)", server: server, service: service, metrics: nil, observedAt: local ? nil : Date(), current: current)
    }

    func makeController(_ model: ScriptedExplainModel) -> ExplainController {
        ExplainController(model: model, observesSystem: false, timeout: .seconds(30), cacheCapacity: 8)
    }

    func wait(_ message: String = "", timeout: TimeInterval = 5, _ condition: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        var satisfied = condition()
        while !satisfied && Date() < end {
            try? await Task.sleep(for: .milliseconds(5))
            satisfied = condition()
        }
        XCTAssertTrue(satisfied, message)
    }

    // MARK: Enabled state

    func testItemIsEnabledOnlyWithAServiceAWindowAndAnAnsweringModel() {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let board = BoardModel(preferences: defaults, demo: true)
        let ui = BoardUIState()
        let row = makeRow()
        XCTAssertTrue(ExplainMenuAction.isEnabled(row, ui: ui, explain: controller))
        XCTAssertFalse(ExplainMenuAction.isEnabled(nil, ui: ui, explain: controller), "no selected service")
        XCTAssertFalse(ExplainMenuAction.isEnabled(row, ui: nil, explain: controller), "no focused board window")
        for state in [ExplainAvailability.appleIntelligenceOff, .preparing, .deviceUnsupported] {
            model.state = state
            controller.refreshAvailability()
            XCTAssertFalse(ExplainMenuAction.isEnabled(row, ui: ui, explain: controller), "\(state) disables the item like the inspector button")
        }
        model.state = .available
        controller.refreshAvailability()
        XCTAssertTrue(ExplainMenuAction.isEnabled(row, ui: ui, explain: controller))
        ExplainMenuAction.perform(row, model: board, ui: ui, explain: controller)
        XCTAssertFalse(ExplainMenuAction.isEnabled(row, ui: ui, explain: controller), "disabled while this service is being explained")
        XCTAssertTrue(ExplainMenuAction.isEnabled(makeRow("dev.example.other"), ui: ui, explain: controller), "another service is not blocked by the running one")
    }

    // MARK: Action

    func testChoosingItOpensTheOverviewOfThatServiceAndStartsOneRequest() async throws {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let board = BoardModel(preferences: defaults, demo: true)
        let ui = BoardUIState()
        ui.inspectorShown = false
        ui.tab = .logs
        board.selection = "local|gui/501/dev.example.unrelated"
        let row = makeRow()

        ExplainMenuAction.perform(row, model: board, ui: ui, explain: controller)

        XCTAssertEqual(board.selection, row.id, "the menu acts on the row it was opened for, which may not have been selected")
        XCTAssertTrue(ui.inspectorShown, "the answer is shown in the inspector")
        XCTAssertEqual(ui.tab, .overview, "the explanation lives in the overview tab")
        XCTAssertTrue(controller.isRunning(row.id))
        await wait { model.serviceCount == 1 }
        XCTAssertTrue(try XCTUnwrap(model.serviceRequests.first).prompt.contains("dev.example.sync"))

        ExplainMenuAction.perform(row, model: board, ui: ui, explain: controller)
        XCTAssertEqual(model.serviceCount, 1, "a second choice while it runs asks nothing more")
    }

    func testChoosingItWhileTheConversationShowsOpensTheInformationTabAndLeavesServerInfo() async throws {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let board = BoardModel(preferences: defaults, demo: true)
        board.tick()
        let ui = BoardUIState(defaults: defaults, chat: ChatController(model: ScriptedChatModel()))
        let studio = try XCTUnwrap(board.remotes.first)
        ui.showChat()
        board.inspectServer(studio.id)
        let row = makeRow()

        ExplainMenuAction.perform(row, model: board, ui: ui, explain: controller)

        XCTAssertEqual(ui.inspectorPane, .info, "the explanation is on the information tab, not the conversation")
        XCTAssertNil(board.inspectedServer, "the service the explanation is for takes the inspector from a server")
        XCTAssertEqual(board.selection, row.id)
        await wait { model.serviceCount == 1 }
    }

    func testChoosingItWhileTheServiceIsAlreadyShownMovesAnotherTabToTheOverview() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let board = BoardModel(preferences: defaults, demo: true)
        let ui = BoardUIState()
        let row = makeRow()
        board.selection = row.id
        ui.tab = .history

        ExplainMenuAction.perform(row, model: board, ui: ui, explain: controller)

        XCTAssertEqual(ui.tab, .overview)
        XCTAssertEqual(board.selection, row.id)
        await wait { model.serviceCount == 1 }
    }

    func testChoosingItAnswersFromTheAnswerKeptForThatServiceWhenOneExists() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let board = BoardModel(preferences: defaults, demo: true)
        let ui = BoardUIState()
        let row = makeRow()
        ExplainMenuAction.perform(row, model: board, ui: ui, explain: controller)
        await wait { model.serviceCount == 1 }
        model.yield(ServiceExplanationDraft(identity: "Sync Studio 앱의 동기화 도우미로 보입니다", stateMeaning: "마지막 종료 코드가 78입니다.",
                                            caution: "지우면 앱의 동기화가 멈출 수 있습니다.", unknowns: ["왜 종료됐는지"], confidence: .medium))
        model.finish()
        await wait { !controller.isRunning(row.id) }
        let kept = controller.state(for: row.id, fingerprint: row.explainFacts.stateFingerprint)
        XCTAssertEqual(kept.phase, .ready)
        XCTAssertFalse(kept.explanation?.isEmpty ?? true)
        XCTAssertTrue(ExplainMenuAction.isEnabled(row, ui: ui, explain: controller), "it can be asked again, like ‘다시 설명’")
    }

    func testAnUnavailableModelMakesTheActionDoNothing() {
        let model = ScriptedExplainModel(.appleIntelligenceOff)
        let controller = makeController(model)
        let board = BoardModel(preferences: defaults, demo: true)
        let ui = BoardUIState()
        ui.inspectorShown = false
        board.selection = "local|gui/501/dev.example.unrelated"
        let row = makeRow()

        ExplainMenuAction.perform(row, model: board, ui: ui, explain: controller)

        XCTAssertEqual(board.selection, "local|gui/501/dev.example.unrelated", "a disabled item does not even move the selection")
        XCTAssertFalse(ui.inspectorShown)
        XCTAssertEqual(model.serviceCount, 0)
        XCTAssertEqual(controller.state(for: row.id, fingerprint: "x").phase, .idle, "no failure message is left behind either")
    }

    func testRemoteServiceIsExplainedFromItsSnapshotOnly() async throws {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let board = BoardModel(preferences: defaults, demo: true)
        let ui = BoardUIState()
        let row = makeRow("dev.example.remote", local: false, current: false)

        ExplainMenuAction.perform(row, model: board, ui: ui, explain: controller)

        await wait { model.serviceCount == 1 }
        let prompt = try XCTUnwrap(model.serviceRequests.first).prompt
        XCTAssertTrue(prompt.contains("dev.example.remote"))
        XCTAssertTrue(prompt.contains("지난 관측"), "a last-seen remote service is said to be possibly out of date")
        XCTAssertFalse(prompt.contains("studio.example.invalid"))
    }
}
