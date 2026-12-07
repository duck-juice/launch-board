import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// D-0025 on the board's side: the sheet's state and the run behind it, with a scripted model and invented services. The model here is a
/// fake that records what it was asked and whether it was cancelled; nothing calls Apple Intelligence, reads this Mac's definitions or its
/// settings, or writes anywhere but a temporary folder.
final class FakeSetupModel: SetupAssistantModel, @unchecked Sendable {
    typealias Behavior = @Sendable (Int, SetupBatchRequest) async throws -> [SetupSuggestionDraft]
    private let lock = NSLock()
    private var _requests: [SetupBatchRequest] = []
    private var _cancelled = 0
    private var _state: ExplainAvailability
    private let behavior: Behavior

    init(_ state: ExplainAvailability = .available, behavior: @escaping Behavior = FakeSetupModel.answerByCode(.unsure)) { _state = state; self.behavior = behavior }

    /// Answers every code of the request with the same suggestion and a short Korean sentence.
    static func answerByCode(_ suggestion: SetupSuggestion) -> Behavior {
        { _, request in
            request.codes.keys.sorted { (Int($0.dropFirst()) ?? 0) < (Int($1.dropFirst()) ?? 0) }.map {
                SetupSuggestionDraft(serviceID: $0, explanation: "\($0)는 직접 올린 프로그램으로 보입니다.", suggestion: suggestion, reason: "경로가 근거")
            }
        }
    }

    var state: ExplainAvailability {
        get { lock.withLock { _state } }
        set { lock.withLock { _state = newValue } }
    }
    func availability() -> ExplainAvailability { state }
    var requests: [SetupBatchRequest] { lock.withLock { _requests } }
    var cancelled: Int { lock.withLock { _cancelled } }

    func suggestions(for request: SetupBatchRequest) async throws -> [SetupSuggestionDraft] {
        let index = lock.withLock { () -> Int in _requests.append(request); return _requests.count - 1 }
        do { return try await behavior(index, request) } catch is CancellationError {
            lock.withLock { _cancelled += 1 }
            throw CancellationError()
        }
    }
}

/// What is mine and dismissed, as a store would hold it, and every change the sheet asked to save.
final class FakeCollections: @unchecked Sendable {
    private let lock = NSLock()
    private var _mine: Set<String>
    private var _dismissed: Set<String>
    private var _changes: [SetupChange] = []
    var failWith: String?
    init(mine: Set<String> = [], dismissed: Set<String> = []) { _mine = mine; _dismissed = dismissed }
    var mine: Set<String> { lock.withLock { _mine } }
    var dismissed: Set<String> { lock.withLock { _dismissed } }
    var changes: [SetupChange] { lock.withLock { _changes } }
    func apply(_ change: SetupChange) -> String? {
        lock.withLock {
            if let failWith { return failWith }
            _changes.append(change)
            _mine.formUnion(change.add); _dismissed.subtract(change.add); _dismissed.subtract(change.revive); _dismissed.formUnion(change.dismiss); _dismissed.subtract(_mine)
            return nil
        }
    }
}

@MainActor
final class SetupAssistantControllerTests: XCTestCase {
    func wait(_ message: String = "", timeout: TimeInterval = 5, _ condition: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        var satisfied = condition()
        while !satisfied && Date() < end {
            try? await Task.sleep(for: .milliseconds(5))
            satisfied = condition()
        }
        XCTAssertTrue(satisfied, message)
    }

    func candidate(_ label: String, kind: ServiceSourceKind = .launched, current: Bool = true, local: Bool = true) -> SetupCandidate {
        SetupCandidate(key: (local ? "local" : "studio") + "|gui/501/" + label, label: label, serverName: local ? "이 Mac" : "Studio", isLocalServer: local, kind: kind, state: .running,
                       hasPID: true, current: current, definitionPath: local ? "/nonexistent/\(label).plist" : nil)
    }

    /// 25 offered services (so three batches), plus what must never be offered or sent.
    func rows(_ count: Int = 25) -> [SetupCandidate] {
        (0..<count).map { candidate(String(format: "dev.example.job%02d", $0), kind: [.launched, .appInstalled, .unclassified][$0 % 3]) }
            + [candidate("com.apple.system", kind: .macOS), candidate("dev.example.gone", current: false, local: false)]
    }

    func makeController(_ model: FakeSetupModel, rows: [SetupCandidate]? = nil, collections: FakeCollections = FakeCollections(), timeout: Duration = .seconds(30),
                        loading: @escaping () -> Bool = { false }) -> SetupAssistantController {
        let all = rows ?? self.rows()
        return SetupAssistantController(model: model, rows: { all }, collections: { (collections.mine, collections.dismissed) }, loading: loading,
                                        commit: { collections.apply($0) }, enrich: { _ in SetupLocalFacts(program: "worker", programRoot: "~", programDepth: 1, definitionFolder: "~/Library/LaunchAgents") },
                                        batchTimeout: timeout)
    }

    // MARK: The run

    func testTheRunAsksTenAtATimeInTheOrderOfTheSheetAndNeverAboutMacOSOrAServerThatIsNotConnected() async throws {
        let model = FakeSetupModel()
        let controller = makeController(model)
        controller.start()
        await wait("the run finishes") { controller.phase == .finished }
        XCTAssertEqual(model.requests.map { $0.keys.count }, [10, 10, 5])
        let asked = model.requests.flatMap(\.keys)
        XCTAssertEqual(asked, controller.offered.map(\.key), "the order the sheet lists them in")
        XCTAssertEqual(asked.count, 25)
        XCTAssertFalse(asked.contains("local|gui/501/com.apple.system"))
        XCTAssertFalse(asked.contains("studio|gui/501/dev.example.gone"))
        XCTAssertEqual(controller.disconnected.map(\.label), ["dev.example.gone"], "listed, with the note, but not asked about")
        XCTAssertEqual(controller.notes.count, 25)
        XCTAssertEqual(controller.progress, .init(done: 25, total: 25))
    }

    func testEachBatchIsOneRequestWithItsOwnCodesAndNamesTheDefinitionFolderButNoPath() async throws {
        let model = FakeSetupModel()
        let controller = makeController(model)
        controller.start()
        await wait { controller.phase == .finished }
        let first = try XCTUnwrap(model.requests.first)
        XCTAssertEqual(Set(first.codes.keys), Set((1...10).map { "C\($0)" }))
        XCTAssertTrue(first.prompt.contains("사용자 LaunchAgents"))
        XCTAssertTrue(first.prompt.contains("worker"))
        XCTAssertFalse(first.prompt.contains("/nonexistent"), "the definition's path is not in what the model sees")
        XCTAssertEqual(Set(model.requests.flatMap { $0.codes.values }).count, 25, "every service is in exactly one batch")
    }

    func testProgressCountsTheServicesAnsweredAndTheTextSaysSo() async throws {
        let gate = Gate()
        let blocking = FakeSetupModel(behavior: { index, request in
            if index == 1 { try await gate.waitCancellable() }
            return try await FakeSetupModel.answerByCode(.unsure)(index, request)
        })
        let controller = makeController(blocking)
        controller.start()
        await wait("the second batch is in flight") { blocking.requests.count == 2 }
        XCTAssertEqual(controller.phase, .running)
        XCTAssertEqual(controller.progress, .init(done: 10, total: 25))
        XCTAssertEqual(controller.progressText, "10/25 확인 중")
        await gate.open()
        await wait { controller.phase == .finished }
        controller.cancel()
    }

    func testSuggestionsBecomeNotesAndNothingIsCheckedForThePerson() async throws {
        let model = FakeSetupModel(behavior: FakeSetupModel.answerByCode(.mine))
        let controller = makeController(model)
        controller.start()
        await wait { controller.phase == .finished }
        XCTAssertEqual(controller.notes.values.filter { $0.suggestion == .mine }.count, 25)
        XCTAssertTrue(controller.checked.isEmpty, "a suggestion is a badge, never a check")
        XCTAssertEqual(controller.suggestedMine.count, 25)
        controller.selectSuggested()
        XCTAssertEqual(controller.checked.count, 25, "only the person's click on ‘제안 모두 선택’ checks them")
        XCTAssertTrue(controller.suggestedMine.isEmpty)
    }

    func testSelectSuggestedChecksOnlyTheMineSuggestionsAndKeepsWhatWasChecked() async throws {
        let model = FakeSetupModel(behavior: { _, request in
            request.codes.keys.sorted { (Int($0.dropFirst()) ?? 0) < (Int($1.dropFirst()) ?? 0) }.enumerated().map { offset, code in
                SetupSuggestionDraft(serviceID: code, explanation: "한 문장으로 보입니다.", suggestion: [SetupSuggestion.mine, .appHelper, .unsure][offset % 3], reason: "")
            }
        })
        let controller = makeController(model, rows: Array(rows().prefix(10)))
        controller.start()
        await wait { controller.phase == .finished }
        let manual = try XCTUnwrap(controller.offered.first { controller.notes[$0.key]?.suggestion == .unsure })
        controller.setChecked(manual.key, true)
        controller.selectSuggested()
        XCTAssertTrue(controller.checked.contains(manual.key), "what the person checked stays")
        XCTAssertEqual(controller.checked.subtracting([manual.key]).count, 4)
        XCTAssertTrue(controller.checked.subtracting([manual.key]).allSatisfy { controller.notes[$0]?.suggestion == .mine })
    }

    // MARK: A batch that fails, takes too long, or is not answered

    func testABatchThatFailsLeavesItsRowsWithoutAnExplanationAndTheRunGoesOn() async throws {
        let model = FakeSetupModel(behavior: { index, request in
            if index == 1 { throw ExplainFailure.refused }
            return try await FakeSetupModel.answerByCode(.unsure)(index, request)
        })
        let controller = makeController(model)
        controller.start()
        await wait { controller.phase == .finished }
        XCTAssertEqual(model.requests.count, 3, "the third batch was still asked")
        XCTAssertEqual(controller.unexplained, Set(model.requests[1].keys))
        XCTAssertEqual(controller.notes.count, 15)
        XCTAssertEqual(controller.unexplainedCount, 10)
        XCTAssertEqual(controller.progress, .init(done: 25, total: 25))
    }

    func testABatchPastTheTimeoutIsGivenUpAndTheNextOneBegins() async throws {
        let model = FakeSetupModel(behavior: { index, request in
            if index == 0 { try await Task.sleep(for: .seconds(60)) }
            return try await FakeSetupModel.answerByCode(.unsure)(index, request)
        })
        let controller = makeController(model, timeout: .milliseconds(150))
        controller.start()
        await wait("all three batches were asked") { controller.phase == .finished }
        XCTAssertEqual(model.requests.count, 3)
        XCTAssertEqual(controller.unexplained, Set(model.requests[0].keys))
        XCTAssertEqual(controller.notes.count, 15)
        XCTAssertEqual(model.cancelled, 1, "the model's own work for the slow batch was cancelled")
    }

    func testAModelThatIgnoresCancellationDoesNotHoldTheRunUpPastTheTimeout() async throws {
        final class Stuck: @unchecked Sendable { var parked: [UnsafeContinuation<Void, Never>] = [] }
        let stuck = Stuck()
        let model = FakeSetupModel(behavior: { index, request in
            if index == 0 { await withUnsafeContinuation { stuck.parked.append($0) } }
            return try await FakeSetupModel.answerByCode(.unsure)(index, request)
        })
        let controller = makeController(model, timeout: .milliseconds(150))
        controller.start()
        await wait("the run moves on without it") { controller.phase == .finished }
        XCTAssertEqual(controller.unexplained, Set(model.requests[0].keys))
        XCTAssertEqual(controller.notes.count, 15)
    }

    func testEntriesForCodesNotInTheBatchAreIgnoredAndTheRowsTheyMissedHaveNoExplanation() async throws {
        let model = FakeSetupModel(behavior: { _, request in
            [SetupSuggestionDraft(serviceID: "C1", explanation: "첫 서비스로 보입니다.", suggestion: .mine, reason: ""),
             SetupSuggestionDraft(serviceID: "C77", explanation: "없는 서비스입니다.", suggestion: .mine, reason: ""),
             SetupSuggestionDraft(serviceID: "dev.example.job03", explanation: "이름으로 답했습니다.", suggestion: .mine, reason: "")]
        })
        let controller = makeController(model, rows: Array(rows().prefix(4)))
        controller.start()
        await wait { controller.phase == .finished }
        XCTAssertEqual(controller.notes.keys.sorted(), [controller.offered[0].key])
        XCTAssertEqual(controller.unexplained.count, 3)
    }

    func testRetryAsksAgainOnlyForWhatFailed() async throws {
        let model = FakeSetupModel(behavior: { index, request in
            if index == 0 { throw ExplainFailure.other }
            return try await FakeSetupModel.answerByCode(.unsure)(index, request)
        })
        let controller = makeController(model, rows: Array(rows().prefix(10)))
        controller.start()
        await wait { controller.phase == .finished }
        XCTAssertEqual(controller.unexplainedCount, 10)
        controller.retryUnexplained()
        await wait { controller.phase == .finished && controller.notes.count == 10 }
        XCTAssertEqual(model.requests.count, 2)
        XCTAssertEqual(controller.unexplainedCount, 0)
    }

    // MARK: Closing the sheet

    func testClosingTheSheetCancelsTheRequestInFlightAndAsksNothingMore() async throws {
        let model = FakeSetupModel(behavior: { index, request in
            if index == 0 { try await Task.sleep(for: .seconds(60)) }
            return try await FakeSetupModel.answerByCode(.unsure)(index, request)
        })
        let controller = makeController(model)
        controller.start()
        await wait("the first batch is in flight") { model.requests.count == 1 }
        controller.cancel()
        await wait("the model was told to stop") { model.cancelled == 1 }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(model.requests.count, 1, "no later batch was asked")
        XCTAssertTrue(controller.notes.isEmpty)
        XCTAssertNotEqual(controller.phase, .running)
    }

    func testAnAnswerThatArrivesAfterCancelIsNotKept() async throws {
        let model = FakeSetupModel(behavior: { index, request in
            try? await Task.sleep(for: .milliseconds(100))
            return try await FakeSetupModel.answerByCode(.mine)(index, request)
        })
        let controller = makeController(model)
        controller.start()
        await wait { model.requests.count == 1 }
        controller.cancel()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(controller.notes.isEmpty)
        XCTAssertEqual(model.requests.count, 1)
    }

    // MARK: Without the model

    func testWithoutTheModelTheSheetIsTheSameListWithOneLineAndNoRequest() async throws {
        for state in [ExplainAvailability.appleIntelligenceOff, .preparing, .deviceUnsupported, .languageUnsupported, .unavailable] {
            let model = FakeSetupModel(state)
            let collections = FakeCollections()
            let controller = makeController(model, collections: collections)
            controller.start()
            XCTAssertEqual(controller.phase, .unavailable)
            XCTAssertFalse(controller.explains)
            XCTAssertTrue(try XCTUnwrap(controller.fallbackLine).hasPrefix("이 Mac에서는 Apple Intelligence를 쓸 수 없어 설명 없이 목록만 보입니다"))
            XCTAssertEqual(model.requests.count, 0, "nothing was sent")
            XCTAssertEqual(controller.offered.count, 25)
            XCTAssertTrue(controller.notes.isEmpty)
            let key = controller.offered[0].key
            controller.setChecked(key, true)
            controller.addChecked()
            XCTAssertEqual(collections.mine, [key], "checking and adding work as they do with the model")
        }
    }

    func testTheModelComingBackWhileTheSheetIsOpenStartsTheRun() async throws {
        let model = FakeSetupModel(.preparing)
        let controller = makeController(model, rows: Array(rows().prefix(10)))
        controller.start()
        XCTAssertEqual(controller.phase, .unavailable)
        model.state = .available
        controller.refresh()
        await wait { controller.phase == .finished }
        XCTAssertEqual(controller.notes.count, 10)
        XCTAssertNil(controller.fallbackLine)
    }

    // MARK: Choosing

    func testAddingSavesTheCheckedRowsInOneChangeAndTheyLeaveTheList() async throws {
        let collections = FakeCollections()
        let controller = makeController(FakeSetupModel(.preparing), collections: collections)
        controller.start()
        let picked = Array(controller.offered.prefix(3))
        for row in picked { controller.setChecked(row.key, true) }
        XCTAssertEqual(controller.checkedRows.count, 3)
        controller.addChecked()
        XCTAssertEqual(collections.changes, [SetupChange(add: Set(picked.map(\.key)))], "one change, only the checked rows")
        XCTAssertEqual(collections.mine, Set(picked.map(\.key)))
        XCTAssertTrue(controller.checked.isEmpty)
        XCTAssertEqual(controller.offered.count, 22)
        XCTAssertEqual(controller.notice, "3개를 내 서비스에 추가했습니다.")
        XCTAssertNil(controller.failure)
        controller.addChecked()
        XCTAssertEqual(collections.changes.count, 1, "nothing checked, nothing saved")
    }

    func testAFailedSaveKeepsTheChecksAndSaysWhy() async throws {
        let collections = FakeCollections()
        collections.failWith = "다른 창에서 그룹을 저장 중입니다. 다시 시도하세요."
        let controller = makeController(FakeSetupModel(.preparing), collections: collections)
        controller.start()
        let key = controller.offered[0].key
        controller.setChecked(key, true)
        controller.addChecked()
        XCTAssertEqual(controller.failure, "다른 창에서 그룹을 저장 중입니다. 다시 시도하세요.")
        XCTAssertEqual(controller.checked, [key], "the person's choice is still there to try again")
        XCTAssertEqual(controller.offered.count, 25)
        collections.failWith = nil
        controller.addChecked()
        XCTAssertNil(controller.failure)
        XCTAssertEqual(collections.mine, [key])
    }

    func testDismissingTheRestTakesOnlyTheUncheckedOfferedRowsAndNeverTheDisconnectedOnes() async throws {
        let collections = FakeCollections()
        let controller = makeController(FakeSetupModel(.preparing), collections: collections)
        controller.start()
        let keep = Array(controller.offered.prefix(2)).map(\.key)
        for key in keep { controller.setChecked(key, true) }
        controller.dismissUnchecked()
        XCTAssertEqual(collections.dismissed.count, 23)
        XCTAssertTrue(collections.dismissed.isDisjoint(with: keep), "what is checked is not dismissed")
        XCTAssertFalse(collections.dismissed.contains("studio|gui/501/dev.example.gone"))
        XCTAssertTrue(collections.mine.isEmpty, "dismissing does not mark anything")
        XCTAssertEqual(controller.offered.map(\.key), keep, "what is left is what is checked")
        XCTAssertEqual(controller.checked, Set(keep))
    }

    func testTheNextTimeTheSheetOpensTheDismissedAreNotOfferedAndTheToggleBringsThemBack() async throws {
        let collections = FakeCollections()
        let first = makeController(FakeSetupModel(.preparing), collections: collections)
        first.start()
        first.setChecked(first.offered[0].key, true)
        first.dismissUnchecked()
        first.cancel()

        let model = FakeSetupModel()
        let second = makeController(model, collections: collections)
        second.start()
        await wait { second.phase == .finished }
        XCTAssertEqual(second.offered.count, 1)
        XCTAssertEqual(model.requests.flatMap(\.keys).count, 1, "the dismissed are not even sent to the model")
        XCTAssertEqual(second.selection.skipped.count, 24)

        second.showsSkipped = true
        XCTAssertEqual(second.checkable.count, 25)
        await wait("the skipped ones are explained when they are shown") { second.phase == .finished && second.notes.count == 25 }
        XCTAssertEqual(model.requests.flatMap(\.keys).count, 25)
    }

    func testBringingBackAndMarkingASkippedServiceBothTakeItOffTheSkippedList() async throws {
        let rows = Array(self.rows().prefix(4))
        let collections = FakeCollections(dismissed: Set(rows.map(\.key)))
        let controller = makeController(FakeSetupModel(.preparing), rows: rows, collections: collections)
        controller.start()
        XCTAssertTrue(controller.offered.isEmpty)
        XCTAssertEqual(controller.selection.skipped.count, 4)
        controller.showsSkipped = true
        controller.setChecked(rows[0].key, true)
        controller.setChecked(rows[1].key, true)
        XCTAssertEqual(controller.checkedSkipped.count, 2)
        controller.reviveChecked()
        XCTAssertEqual(collections.dismissed, Set([rows[2].key, rows[3].key]))
        XCTAssertTrue(collections.mine.isEmpty)
        XCTAssertEqual(controller.offered.count, 2)
        controller.setChecked(rows[2].key, true)
        controller.addChecked()
        XCTAssertEqual(collections.mine, [rows[2].key])
        XCTAssertEqual(collections.dismissed, [rows[3].key], "a service that is marked is no longer skipped")
    }

    func testAThingThatIsNotOnTheSheetCannotBeChecked() async throws {
        let controller = makeController(FakeSetupModel(.preparing))
        controller.start()
        controller.setChecked("studio|gui/501/dev.example.gone", true)
        controller.setChecked("local|gui/501/com.apple.system", true)
        controller.setChecked("local|gui/501/never-heard-of-it", true)
        XCTAssertTrue(controller.checked.isEmpty)
    }

    func testWhatChangesUnderTheSheetIsFollowed() async throws {
        final class Rows: @unchecked Sendable { var value: [SetupCandidate] = []; var loading = true }
        let source = Rows()
        let model = FakeSetupModel()
        let controller = SetupAssistantController(model: model, rows: { source.value }, collections: { ([], []) }, loading: { source.loading }, commit: { _ in nil },
                                                  enrich: { _ in nil })
        controller.start()
        XCTAssertTrue(controller.loading, "the first observation is not in: an empty list means nothing yet")
        XCTAssertEqual(model.requests.count, 0)
        source.value = Array(rows().prefix(5)); source.loading = false
        controller.refresh()
        XCTAssertFalse(controller.loading)
        await wait { controller.phase == .finished }
        XCTAssertEqual(controller.notes.count, 5)
        source.value.append(candidate("dev.example.late"))
        controller.refresh()
        await wait("the late service is asked about too") { controller.notes.count == 6 }
        XCTAssertEqual(model.requests.count, 2)
    }

    func testCheckedAndFocusedFallOutWhenTheirServiceLeavesTheList() async throws {
        final class Rows: @unchecked Sendable { var value: [SetupCandidate] = [] }
        let source = Rows()
        source.value = Array(rows().prefix(3))
        let controller = SetupAssistantController(model: FakeSetupModel(.preparing), rows: { source.value }, collections: { ([], []) }, commit: { _ in nil }, enrich: { _ in nil })
        controller.start()
        let gone = source.value[0].key
        controller.setChecked(gone, true)
        controller.focused = gone
        source.value.removeFirst()
        controller.refresh()
        XCTAssertFalse(controller.checked.contains(gone))
        XCTAssertNil(controller.focused)
    }

    // MARK: Facts read for the detail pane

    func testTheDefinitionsOfTheServicesAboutToBeAskedAreReadOffTheMainThreadAndKept() async throws {
        let model = FakeSetupModel()
        let controller = makeController(model, rows: Array(rows().prefix(10)))
        controller.start()
        await wait { controller.phase == .finished }
        XCTAssertEqual(controller.localFacts.count, 10)
        XCTAssertEqual(controller.facts(for: controller.offered[0])?.programLocation, "~/…/worker")
    }
}

/// Lets a test hold a fake model's answer until it opens, with or without reacting to cancellation.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func waitCancellable() async throws {
        while !isOpen { try await Task.sleep(for: .milliseconds(5)) }
    }
    func open() { isOpen = true; waiters.forEach { $0.resume() }; waiters = [] }
}
