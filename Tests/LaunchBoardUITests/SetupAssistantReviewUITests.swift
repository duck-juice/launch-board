import XCTest
import SwiftUI
@testable import LaunchBoard
import LaunchBoardCore

/// D-0025, second round (the independent review, Medium 2·3·4·5 and the button that dismisses): the sheet's run when the window cannot take
/// a batch, a service that changes while or after it is explained, an empty list that cannot be told from "nothing more to find", servers of
/// one name, and the label of the dismiss button. A scripted model and invented services; nothing calls Apple Intelligence.
@MainActor
final class SetupAssistantReviewUITests: XCTestCase {
    func wait(_ message: String = "", timeout: TimeInterval = 5, _ condition: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        var satisfied = condition()
        while !satisfied && Date() < end {
            try? await Task.sleep(for: .milliseconds(5))
            satisfied = condition()
        }
        XCTAssertTrue(satisfied, message)
    }

    /// The rows the sheet reads, which a test can change under it.
    final class Rows: @unchecked Sendable {
        private let lock = NSLock()
        private var _rows: [SetupCandidate]
        private var _observation = SetupObservation()
        private var _reads: [String: Int] = [:]
        init(_ rows: [SetupCandidate]) { _rows = rows }
        var rows: [SetupCandidate] {
            get { lock.withLock { _rows } }
            set { lock.withLock { _rows = newValue } }
        }
        var observation: SetupObservation {
            get { lock.withLock { _observation } }
            set { lock.withLock { _observation = newValue } }
        }
        /// How many times the definition of a service was read (the facts cache).
        func reads(_ key: String) -> Int { lock.withLock { _reads[key, default: 0] } }
        func read(_ key: String) { lock.withLock { _reads[key, default: 0] += 1 } }
        func update(_ key: String, _ change: (inout SetupCandidate) -> Void) {
            lock.withLock {
                guard let index = _rows.firstIndex(where: { $0.key == key }) else { return }
                change(&_rows[index])
            }
        }
    }

    func service(_ label: String, kind: ServiceSourceKind = .launched, server: String = "이 Mac", token: String = "local", domain: String = "gui/501",
                 state: RunState = .running, current: Bool = true) -> SetupCandidate {
        SetupCandidate(key: token + "|" + domain + "/" + label, label: label, domain: domain, serverName: server, isLocalServer: token == "local", kind: kind, state: state,
                       hasPID: state == .running, current: current, definitionPath: token == "local" ? "/nonexistent/\(label).plist" : nil)
    }

    func makeController(_ model: FakeSetupModel, _ source: Rows, collections: FakeCollections = FakeCollections(), timeout: Duration = .seconds(30)) -> SetupAssistantController {
        SetupAssistantController(model: model, rows: { source.rows }, collections: { (collections.mine, collections.dismissed) }, observation: { source.observation },
                                 commit: { collections.apply($0) },
                                 enrich: { row in source.read(row.key); return SetupLocalFacts(program: "worker", programRoot: "~", programDepth: 1, definitionFolder: "~/Library/LaunchAgents") },
                                 batchTimeout: timeout)
    }

    func rows(_ count: Int) -> [SetupCandidate] { (0..<count).map { service(String(format: "dev.example.job%02d", $0)) } }

    // MARK: A batch the window cannot take (Medium 2)

    func testABatchTheWindowCannotTakeIsAskedAgainInTwoHalvesInOrder() async throws {
        let model = FakeSetupModel(behavior: { index, request in
            if request.keys.count > 5 { throw ExplainFailure.contextTooLong }
            return try await FakeSetupModel.answerByCode(.unsure)(index, request)
        })
        let controller = makeController(model, Rows(rows(25)))
        controller.start()
        await wait("every service is explained") { controller.phase == .finished && controller.notes.count == 25 }
        XCTAssertEqual(model.requests.map { $0.keys.count }, [10, 5, 5, 10, 5, 5, 5], "10 → 5 + 5, twice, then the last five fit")
        let accepted = model.requests.filter { $0.keys.count <= 5 }.flatMap(\.keys)
        XCTAssertEqual(accepted, controller.offered.map(\.key), "the halves keep the order of the sheet")
        XCTAssertTrue(controller.unexplained.isEmpty)
    }

    func testAHalfThatStillDoesNotFitIsHalvedAgainDownToOneAndOneThatNeverFitsHasNoExplanation() async throws {
        let narrow = FakeSetupModel(behavior: { index, request in
            if request.keys.count > 2 { throw ExplainFailure.contextTooLong }
            return try await FakeSetupModel.answerByCode(.unsure)(index, request)
        })
        let controller = makeController(narrow, Rows(rows(10)))
        controller.start()
        await wait { controller.phase == .finished && controller.notes.count == 10 }
        XCTAssertEqual(narrow.requests.map { $0.keys.count }, [10, 5, 3, 2, 1, 2, 5, 3, 2, 1, 2], "10 → 5 + 5; 5 → 3 + 2; 3 → 2 + 1: a fixed rule, the first half first")

        let never = FakeSetupModel(behavior: { _, _ in throw ExplainFailure.contextTooLong })
        let hopeless = makeController(never, Rows(rows(4)))
        hopeless.start()
        await wait("each service ends alone and without an explanation") { hopeless.phase == .finished && hopeless.unexplained.count == 4 }
        XCTAssertTrue(hopeless.notes.isEmpty)
        XCTAssertEqual(never.requests.map { $0.keys.count }, [4, 2, 1, 1, 2, 1, 1])
    }

    func testAnyOtherFailureDoesNotSplitTheBatch() async throws {
        let model = FakeSetupModel(behavior: { _, _ in throw ExplainFailure.refused })
        let controller = makeController(model, Rows(rows(10)))
        controller.start()
        await wait { controller.phase == .finished }
        XCTAssertEqual(model.requests.map { $0.keys.count }, [10], "a refusal is not a size problem")
        XCTAssertEqual(controller.unexplained.count, 10)
    }

    // MARK: A service that changes (Medium 4)

    func testAServiceThatChangesWhileItIsBeingAskedAboutGetsNoSentenceAndIsNotAskedAgain() async throws {
        let gate = Gate()
        let model = FakeSetupModel(behavior: { index, request in
            try await gate.waitCancellable()
            return try await FakeSetupModel.answerByCode(.mine)(index, request)
        })
        let source = Rows(rows(3))
        let controller = makeController(model, source)
        controller.start()
        await wait("the batch is in flight") { model.requests.count == 1 }
        let key = source.rows[0].key
        source.update(key) { $0.state = .failed; $0.hasPID = false; $0.termination = .exitCode(78); $0.kind = .appInstalled }
        controller.refresh()
        await gate.open()
        await wait { controller.phase == .finished }
        XCTAssertNil(controller.notes[key], "the answer was about a running service launched by the person")
        XCTAssertTrue(controller.changed.contains(key))
        XCTAssertEqual(controller.notes.count, 2, "the two that did not change keep theirs")
        XCTAssertEqual(model.requests.count, 1, "nothing is asked again by itself")
        XCTAssertEqual(controller.unexplainedCount, 1)
        XCTAssertFalse(controller.suggestedMine.contains { $0.key == key })
    }

    func testAServiceThatChangesAfterItWasExplainedLosesItsSentenceItsSuggestionAndWhatWasReadFromItsDefinition() async throws {
        let model = FakeSetupModel(behavior: FakeSetupModel.answerByCode(.mine))
        let source = Rows(rows(3))
        let controller = makeController(model, source)
        controller.start()
        await wait { controller.phase == .finished && controller.notes.count == 3 }
        let key = source.rows[1].key
        XCTAssertEqual(source.reads(key), 1)
        XCTAssertNotNil(controller.localFacts[key])
        controller.refresh()
        XCTAssertEqual(controller.notes.count, 3, "a refresh of unchanged services keeps every sentence")

        source.update(key) { $0.ports = [9090] }
        controller.refresh()
        XCTAssertNil(controller.notes[key])
        XCTAssertNil(controller.localFacts[key], "the cache of what was read is dropped with it")
        XCTAssertTrue(controller.changed.contains(key))
        XCTAssertEqual(controller.notes.count, 2)
        XCTAssertTrue(controller.pending.isEmpty, "a changed service is not pending: nothing is asked by itself")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.requests.count, 1)
    }

    func testAChangedRowSaysItHasNoExplanationAndTheButtonAsksAgainOnlyForIt() async throws {
        let model = FakeSetupModel(behavior: FakeSetupModel.answerByCode(.mine))
        let source = Rows(rows(3))
        let controller = makeController(model, source)
        controller.start()
        await wait { controller.phase == .finished && controller.notes.count == 3 }
        let key = source.rows[2].key
        source.update(key) { $0.state = .failed; $0.hasPID = false }
        controller.refresh()
        XCTAssertEqual(controller.unexplainedCount, 1, "the button for ‘설명 다시 요청’ is offered")
        XCTAssertEqual(controller.progress, .init(done: 3, total: 3), "a changed row counts as settled, so the bar does not run on it")
        controller.retryUnexplained()
        await wait("only the changed service is asked") { controller.phase == .finished && controller.notes[key] != nil }
        XCTAssertEqual(model.requests.count, 2)
        XCTAssertEqual(model.requests.last?.keys, [key])
        XCTAssertFalse(controller.changed.contains(key))
        XCTAssertEqual(source.reads(key), 2, "its definition was read again, not taken from the old cache")
    }

    func testAServerThatStopsAnsweringAndComesBackDoesNotKeepItsOldSentencesAndIsNotAskedAgainByItself() async throws {
        let model = FakeSetupModel(behavior: FakeSetupModel.answerByCode(.unsure))
        let source = Rows(rows(2) + [service("dev.example.remote", server: "Studio", token: "studio-1")])
        let controller = makeController(model, source)
        controller.start()
        await wait { controller.phase == .finished && controller.notes.count == 3 }
        let key = "studio-1|gui/501/dev.example.remote"
        source.update(key) { $0.current = false }
        controller.refresh()
        XCTAssertNil(controller.notes[key], "an old observation is not what was explained")
        XCTAssertEqual(controller.disconnected.map(\.key), [key])
        source.update(key) { $0.current = true }
        controller.refresh()
        XCTAssertNil(controller.notes[key])
        XCTAssertTrue(controller.changed.contains(key), "back, it is shown as changed")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.requests.count, 1, "and the request count is still one")
    }

    func testAnAnswerForAServiceThatLeftTheListIsDropped() async throws {
        let gate = Gate()
        let model = FakeSetupModel(behavior: { index, request in
            try await gate.waitCancellable()
            return try await FakeSetupModel.answerByCode(.mine)(index, request)
        })
        let source = Rows(rows(3))
        let controller = makeController(model, source)
        controller.start()
        await wait { model.requests.count == 1 }
        let gone = source.rows[0].key
        source.rows.removeFirst()
        controller.refresh()
        await gate.open()
        await wait { controller.phase == .finished }
        XCTAssertNil(controller.notes[gone])
        XCTAssertEqual(controller.notes.count, 2)
    }

    // MARK: A service interrupted while it is being asked about (the second review, Medium)

    /// A model that holds its answer until the gate opens, then answers every code.
    func heldModel(_ gate: Gate, _ suggestion: SetupSuggestion = .mine) -> FakeSetupModel {
        FakeSetupModel(behavior: { index, request in
            try await gate.waitCancellable()
            return try await FakeSetupModel.answerByCode(suggestion)(index, request)
        })
    }

    func testAServiceThatStopsAnsweringAndComesBackWhileItIsBeingAskedAboutGetsNoSentenceEvenIfItLooksTheSameAgain() async throws {
        let gate = Gate()
        let model = heldModel(gate)
        let source = Rows(rows(2) + [service("dev.example.remote", server: "Studio", token: "studio-1")])
        let controller = makeController(model, source)
        controller.start()
        await wait("the batch is in flight") { model.requests.count == 1 }
        let key = "studio-1|gui/501/dev.example.remote"
        let before = source.rows.first { $0.key == key }?.fingerprint
        source.update(key) { $0.current = false }
        controller.refresh()
        XCTAssertEqual(controller.disconnected.map(\.key), [key], "it stopped answering")
        source.update(key) { $0.current = true }
        controller.refresh()
        XCTAssertEqual(controller.offered.first { $0.key == key }?.fingerprint, before, "and it is back, with the same facts as when it was asked")
        await gate.open()
        await wait { controller.phase == .finished }
        XCTAssertNil(controller.notes[key], "the answer was given about a service that was not there all the while")
        XCTAssertTrue(controller.changed.contains(key))
        XCTAssertEqual(controller.notes.count, 2, "the two that were there all the while keep theirs")
        XCTAssertEqual(model.requests.count, 1, "and nothing is asked again by itself")
        XCTAssertEqual(controller.unexplainedCount, 1)
        XCTAssertNil(controller.localFacts[key], "what was read from it is dropped with the answer")

        controller.retryUnexplained()
        await wait("asking again is the person's, and then the answer is kept") { controller.phase == .finished && controller.notes[key] != nil }
        XCTAssertEqual(model.requests.last?.keys, [key])
        XCTAssertFalse(controller.changed.contains(key))
    }

    func testAServiceThatLeftTheListAndCameBackWhileItWasBeingAskedAboutGetsNoSentenceEither() async throws {
        let gate = Gate()
        let model = heldModel(gate)
        let source = Rows(rows(3))
        let controller = makeController(model, source)
        controller.start()
        await wait { model.requests.count == 1 }
        let gone = source.rows[1]
        source.rows.remove(at: 1)
        controller.refresh()
        source.rows.insert(gone, at: 1)
        controller.refresh()
        await gate.open()
        await wait { controller.phase == .finished }
        XCTAssertNil(controller.notes[gone.key])
        XCTAssertTrue(controller.changed.contains(gone.key))
        XCTAssertEqual(controller.notes.count, 2)
    }

    func testAServiceThatChangedAndChangedBackWhileItWasBeingAskedAboutGetsNoSentence() async throws {
        let gate = Gate()
        let model = heldModel(gate)
        let source = Rows(rows(3))
        let controller = makeController(model, source)
        controller.start()
        await wait { model.requests.count == 1 }
        let key = source.rows[0].key
        source.update(key) { $0.state = .failed; $0.hasPID = false }
        controller.refresh()
        source.update(key) { $0.state = .running; $0.hasPID = true }
        controller.refresh()
        await gate.open()
        await wait { controller.phase == .finished }
        XCTAssertNil(controller.notes[key], "running, then failed, then running again: the answer is about the one that was running at the start only by luck")
        XCTAssertTrue(controller.changed.contains(key))
    }

    func testARefreshThatFindsNothingChangedWhileAServiceIsBeingAskedAboutKeepsTheAnswer() async throws {
        let gate = Gate()
        let model = heldModel(gate)
        let source = Rows(rows(3))
        let controller = makeController(model, source)
        controller.start()
        await wait { model.requests.count == 1 }
        for _ in 0..<3 { controller.refresh() }
        source.update(source.rows[0].key) { $0.evidence = "another sentence"; $0.serverName = "Renamed" }
        controller.refresh()
        await gate.open()
        await wait { controller.phase == .finished && controller.notes.count == 3 }
        XCTAssertTrue(controller.changed.isEmpty, "a refresh is not a change: the generations only move when a service does")
    }

    func testAFailedRequestForAServiceThatWasInterruptedSaysItChangedInsteadOfNoExplanation() async throws {
        let gate = Gate()
        let model = FakeSetupModel(behavior: { _, _ in
            try await gate.waitCancellable()
            throw ExplainFailure.refused
        })
        let source = Rows(rows(2))
        let controller = makeController(model, source)
        controller.start()
        await wait { model.requests.count == 1 }
        let key = source.rows[0].key
        source.update(key) { $0.current = false }
        controller.refresh()
        source.update(key) { $0.current = true }
        controller.refresh()
        await gate.open()
        await wait { controller.phase == .finished }
        XCTAssertTrue(controller.changed.contains(key))
        XCTAssertFalse(controller.unexplained.contains(key))
        XCTAssertTrue(controller.unexplained.contains(source.rows[1].key), "the one that was not interrupted failed with its batch")
    }

    func testTheHalvesOfABatchThatWasTooLongAreAskedAboutTheServicesAsTheyAreNowAndTheirAnswersAreKept() async throws {
        let gate = Gate()
        let model = FakeSetupModel(behavior: { index, request in
            if index == 0 {
                try await gate.waitCancellable()
                throw ExplainFailure.contextTooLong
            }
            return try await FakeSetupModel.answerByCode(.mine)(index, request)
        })
        let source = Rows(rows(6))
        let controller = makeController(model, source)
        controller.start()
        await wait("the whole batch is in flight") { model.requests.count == 1 }
        let key = source.rows[4].key
        source.update(key) { $0.state = .failed; $0.hasPID = false }
        controller.refresh()
        await gate.open()
        await wait { controller.phase == .finished }
        XCTAssertEqual(model.requests.map { $0.keys.count }, [6, 3, 3])
        let line = try XCTUnwrap(model.requests[2].prompt.components(separatedBy: "\n").first { $0.hasPrefix("C2 |") })
        XCTAssertTrue(line.contains("실패"), "the second half was asked about the service as it is now: \(line)")
        XCTAssertEqual(controller.notes.count, 6, "a service that changed before its half began is asked about as it is, and its answer is kept")
        XCTAssertTrue(controller.changed.isEmpty)
    }

    /// The recorder of the opt-in split test (`SetupAssistantRealModelTests`) is what keeps that test from passing on a half that failed, so its
    /// own distinction is checked here, with no model: answered, refused for size, and failed some other way are three outcomes.
    func testTheRecorderOfTheRealSplitTestTellsAFailureFromASizeRefusalFromAnAnswer() async throws {
        typealias Recorder = SetupAssistantRealModelTests.RecordingModel
        let request = SetupAssistantPrompt.request(for: rows(2))
        let answering = Recorder(FakeSetupModel(behavior: FakeSetupModel.answerByCode(.mine)))
        _ = try await answering.suggestions(for: request)
        let tooLong = Recorder(FakeSetupModel(behavior: { _, _ in throw ExplainFailure.contextTooLong }))
        _ = try? await tooLong.suggestions(for: request)
        let refused = Recorder(FakeSetupModel(behavior: { _, _ in throw ExplainFailure.refused }))
        _ = try? await refused.suggestions(for: request)
        let timedOut = Recorder(FakeSetupModel(behavior: { _, _ in throw ExplainFailure.timedOut }))
        _ = try? await timedOut.suggestions(for: request)
        XCTAssertEqual(answering.calls.map(\.outcome), [.answered])
        XCTAssertEqual(tooLong.calls.map(\.outcome), [.tooLong])
        XCTAssertNotEqual(refused.calls.first?.outcome, .tooLong, "a refusal is not a size refusal")
        guard case .failed? = refused.calls.first?.outcome, case .failed? = timedOut.calls.first?.outcome else { return XCTFail("other failures are recorded as failures") }
        XCTAssertNotEqual(refused.calls.first?.outcome, timedOut.calls.first?.outcome, "and the error that was thrown is kept")
        XCTAssertEqual(answering.calls.first?.count, 2)
    }

    // MARK: An empty list that is not "nothing more" (Medium 5)

    func testAnEmptyListIsNothingMoreOnlyWhenTheScopeWasObservedAndCannotObserveWhenAServerDidNotAnswer() async throws {
        let source = Rows([])
        let controller = makeController(FakeSetupModel(.preparing), source)
        controller.start()
        XCTAssertEqual(controller.emptyKind, .nothingLeft(skipped: 0))

        source.observation = SetupObservation(problems: ["Lab (데모): 신뢰 확인 필요 — 서비스 목록을 확인하지 못했습니다"])
        controller.refresh()
        XCTAssertEqual(controller.emptyKind, .cannotObserve(["Lab (데모): 신뢰 확인 필요 — 서비스 목록을 확인하지 못했습니다"]), "an unanswered server is not an empty one")

        source.observation = SetupObservation(loading: true)
        controller.refresh()
        XCTAssertNil(controller.emptyKind, "the first observation is still coming")
        XCTAssertTrue(controller.loading)
    }

    func testRowsAreNotAnEmptyListAndAProblemWithAnotherServerIsStillSaid() async throws {
        let source = Rows(rows(2))
        source.observation = SetupObservation(problems: ["Mini (데모): 연결할 수 없음 — 지난 관측만 있어 현재 목록이 아닐 수 있습니다"])
        let controller = makeController(FakeSetupModel(.preparing), source)
        controller.start()
        XCTAssertNil(controller.emptyKind)
        XCTAssertEqual(controller.observation.problems.count, 1, "the sheet shows the sentence above the list")
    }

    func testWhenEverythingWasSkippedTheSheetSaysSoInsteadOfShowingABlankList() async throws {
        let all = rows(3)
        let collections = FakeCollections(dismissed: Set(all.map(\.key)))
        let controller = makeController(FakeSetupModel(.preparing), Rows(all), collections: collections)
        controller.start()
        XCTAssertEqual(controller.visibleRowCount, 0)
        XCTAssertEqual(controller.emptyKind, .nothingLeft(skipped: 3))
        controller.showsSkipped = true
        XCTAssertNil(controller.emptyKind)
        XCTAssertEqual(controller.visibleRowCount, 3)
    }

    func testTheBoardsObservationNamesTheServersThatDidNotAnswer() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        model.demoCollections = ServiceCollections()

        model.selectServer(.all)
        let all = model.setupObservation
        XCTAssertFalse(all.loading)
        XCTAssertEqual(all.problems.count, 2, "Mini dropped its connection and Lab awaits trust: \(all.problems)")
        XCTAssertTrue(all.problems.contains { $0.hasPrefix("Mini (데모): 연결할 수 없음") && $0.contains("지난 관측") })
        XCTAssertTrue(all.problems.contains { $0.hasPrefix("Lab (데모): 신뢰 확인 필요") && $0.contains("확인하지 못했습니다") })

        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        model.selectServer(.server(studio.id))
        XCTAssertTrue(model.setupObservation.problems.isEmpty, "the scope of one connected server is observed")
        model.selectServer(.server(BoardModel.localDescriptorID))
        XCTAssertEqual(model.setupObservation, SetupObservation(), "so is this Mac's")

        let lab = try XCTUnwrap(model.remotes.first { $0.descriptor.name.hasPrefix("Lab") })
        model.selectServer(.server(lab.id))
        let assistant = SetupAssistantController.board(model, assistantModel: FakeSetupModel(.preparing))
        assistant.start()
        XCTAssertTrue(assistant.offered.isEmpty, "a server that is not trusted shows no rows")
        guard case let .cannotObserve(problems)? = assistant.emptyKind else { return XCTFail("an unobserved server is not ‘nothing more’: \(String(describing: assistant.emptyKind))") }
        XCTAssertTrue(problems.contains { $0.hasPrefix("Lab (데모)") })
    }

    func testALiveBoardThatHasNotObservedYetIsLoadingNotEmpty() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-obs-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let live = BoardModel(preferences: defaults, demo: false, testCollectorRoot: directory.appendingPathComponent("collector", isDirectory: true),
                              collectionStore: ServiceCollectionStore(url: directory.appendingPathComponent("groups.json")))
        XCTAssertTrue(live.setupObservation.loading, "no first observation of this Mac yet")
        let assistant = SetupAssistantController.board(live, assistantModel: FakeSetupModel(.preparing))
        XCTAssertTrue(assistant.loading)
        XCTAssertNil(assistant.emptyKind)
    }

    // MARK: Servers of one name, domains (Medium 3)

    func testTwoServicesOfOneNameAreToldApartByDomainAndByServerNumberInTheNameVoiceOverReads() async throws {
        let rows = [service("same", server: "Studio", token: "A-studio", domain: "gui/501"), service("same", server: "Studio", token: "A-studio", domain: "system"),
                    service("same", server: "Studio", token: "B-studio", domain: "gui/501"), service("same", server: "이 Mac", token: "local", domain: "gui/501")]
        let controller = makeController(FakeSetupModel(.preparing), Rows(rows))
        controller.start()
        let spoken = controller.offered.map(controller.spokenName(for:))
        XCTAssertEqual(Set(spoken).count, 4, "no two rows read the same: \(spoken)")
        XCTAssertTrue(spoken.contains("same, gui/501"), "this Mac's has its domain, and no server")
        XCTAssertTrue(spoken.contains("same, gui/501, Studio (서버 1)"))
        XCTAssertTrue(spoken.contains("same, system, Studio (서버 1)"))
        XCTAssertTrue(spoken.contains("same, gui/501, Studio (서버 2)"))
        XCTAssertFalse(spoken.contains { $0.contains("A-studio") || $0.contains("B-studio") }, "a server's ID is not what tells them apart")
    }

    func testAServerWhoseNameIsUniqueKeepsItsPlainName() async throws {
        let controller = makeController(FakeSetupModel(.preparing), Rows([service("a", server: "Studio", token: "A"), service("b", server: "Mini", token: "B"), service("c")]))
        controller.start()
        XCTAssertEqual(controller.spokenName(for: controller.offered.first { $0.label == "a" }!), "a, gui/501, Studio")
        XCTAssertEqual(controller.serverTitle(of: controller.offered.first { $0.label == "b" }!), "Mini")
        XCTAssertEqual(controller.spokenName(for: controller.offered.first { $0.label == "c" }!), "c, gui/501")
    }

    // MARK: The button that dismisses

    func testTheDismissButtonSaysHowManyItTakesAndTheCountIsEveryUncheckedCandidateNotTheBatch() async throws {
        let collections = FakeCollections()
        let controller = makeController(FakeSetupModel(.preparing), Rows(rows(25)), collections: collections)
        controller.start()
        XCTAssertEqual(controller.dismissTitle, "나머지 25개는 다음에 묻지 않기", "all 25, though a batch is ten and the list scrolls")
        controller.setChecked(controller.offered[0].key, true)
        controller.setChecked(controller.offered[1].key, true)
        XCTAssertEqual(controller.dismissTitle, "나머지 23개는 다음에 묻지 않기")
        controller.dismissUnchecked()
        XCTAssertEqual(collections.dismissed.count, 23, "the button does what its label says")
        XCTAssertEqual(controller.dismissTitle, "나머지는 다음에 묻지 않기", "nothing is left to dismiss: no number")
    }
}
