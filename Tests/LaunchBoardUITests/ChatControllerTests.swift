import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// A chat model that answers when the test says so, so sending, streaming, cancelling and failing can be observed step by step.
/// No Apple Intelligence call is made anywhere in this file.
final class ScriptedChatModel: ChatModel, @unchecked Sendable {
    private let lock = NSLock()
    private var _availability: ExplainAvailability
    private var _requests: [ChatRequest] = []
    private var continuations: [AsyncThrowingStream<String, Error>.Continuation] = []
    private var _terminations = 0

    init(_ availability: ExplainAvailability = .available) { _availability = availability }
    var state: ExplainAvailability {
        get { lock.withLock { _availability } }
        set { lock.withLock { _availability = newValue } }
    }
    func availability() -> ExplainAvailability { state }
    func reply(to request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { _requests.append(request); continuations.append(continuation) }
            continuation.onTermination = { [weak self] reason in if case .cancelled = reason { self?.lock.withLock { self?._terminations += 1 } } }
        }
    }
    var requests: [ChatRequest] { lock.withLock { _requests } }
    var terminations: Int { lock.withLock { _terminations } }
    func yield(_ text: String, at index: Int? = nil) { _ = lock.withLock { continuations[index ?? continuations.count - 1] }.yield(text) }
    func finish(at index: Int? = nil, throwing error: Error? = nil) { lock.withLock { continuations[index ?? continuations.count - 1] }.finish(throwing: error) }
}

/// A model whose stream does not react to cancellation: its `next()` waits on a continuation only the test resumes, so cancelling the task
/// that reads it frees nothing (a model or a synchronous lookup that never comes back looks like this to the controller).
final class StuckChatModel: ChatModel, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [UnsafeContinuation<String?, Never>] = []
    private var _requests = 0
    func availability() -> ExplainAvailability { .available }
    var requests: Int { lock.withLock { _requests } }
    func reply(to request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        lock.withLock { _requests += 1 }
        return AsyncThrowingStream(unfolding: { [self] in
            await withUnsafeContinuation { (continuation: UnsafeContinuation<String?, Never>) in lock.withLock { waiting.append(continuation) } }
        })
    }
    /// Lets the stuck `next()` return `text` (or end the stream with nil).
    func release(_ text: String?) {
        let pending = lock.withLock { () -> [UnsafeContinuation<String?, Never>] in defer { waiting = [] }; return waiting }
        for continuation in pending { continuation.resume(returning: text) }
    }
}

@MainActor
final class ChatControllerTests: XCTestCase {
    func facts(_ label: String = "dev.example.sync") -> ExplainFacts {
        ExplainFacts(label: label, domain: "gui/501", sourceKind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio",
                     state: .failed, termination: .exitCode(78), hasPID: false)
    }

    func context(selected: ExplainFacts? = nil) -> ChatContext {
        let candidates = [AttentionCandidate(id: "local|gui/501/dev.example.sync", label: "dev.example.sync", state: .failed, termination: .exitCode(78), sourceKind: .appInstalled)]
        return ChatContext(board: ChatBoardSnapshot(scopeName: "이 Mac", serviceCount: 12, sourceCounts: [.launched: 5, .appInstalled: 4, .macOS: 2, .unclassified: 1],
                                                    attention: AttentionSelector.select(candidates)),
                           selected: selected, entries: [ChatLookupEntry(id: "local|gui/501/dev.example.sync", label: "dev.example.sync", name: "Sync", server: "이 Mac", facts: facts())])
    }

    /// Polls the main actor until `condition` holds, so a test never sleeps a fixed time.
    func wait(_ message: String = "", timeout: TimeInterval = 5, _ condition: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        var satisfied = condition()
        while !satisfied && Date() < end {
            try? await Task.sleep(for: .milliseconds(5))
            satisfied = condition()
        }
        XCTAssertTrue(satisfied, message)
    }

    func makeController(_ model: ScriptedChatModel, timeout: Duration = .seconds(30)) -> ChatController {
        ChatController(model: model, observesSystem: false, timeout: timeout)
    }

    /// Sends `text` and lets the scripted model answer with `reply`, finishing the turn.
    func ask(_ controller: ChatController, _ model: ScriptedChatModel, _ text: String, reply: String) async {
        let before = model.requests.count
        controller.draft = text
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == before + 1 }
        model.yield(reply)
        model.finish()
        await wait { !controller.isResponding }
    }

    // MARK: Availability

    func testSendingIsRefusedWithTheStatusSentenceForEveryUnavailableReason() {
        let model = ScriptedChatModel(.appleIntelligenceOff)
        let controller = makeController(model)
        for (state, text) in [(ExplainAvailability.appleIntelligenceOff, "Apple Intelligence가 꺼져 있습니다 — 시스템 설정에서 켜세요"), (.preparing, "모델을 준비하는 중입니다"),
                              (.deviceUnsupported, "이 Mac에서는 지원되지 않습니다"), (.languageUnsupported, "이 Mac의 기기 내 모델이 한국어를 지원하지 않습니다")] {
            model.state = state
            controller.refreshAvailability()
            controller.draft = "질문"
            XCTAssertFalse(controller.canSend)
            XCTAssertFalse(controller.send { context() })
            XCTAssertEqual(controller.availability.statusText, text)
            XCTAssertEqual(controller.notice, ChatController.Notice(text: text, isError: true))
            XCTAssertTrue(controller.messages.isEmpty)
            XCTAssertEqual(controller.draft, "질문", "the question stays in the box")
        }
        XCTAssertTrue(model.requests.isEmpty, "the model is not asked while unavailable")
        model.state = .available
        controller.refreshAvailability()
        XCTAssertTrue(controller.canSend)
    }

    func testAvailabilityIsReadAgainWhenTheSystemChanges() async {
        let model = ScriptedChatModel(.preparing)
        let controller = ChatController(model: model, observesSystem: true)
        XCTAssertEqual(controller.availability, .preparing)
        model.state = .available
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        await wait("availability refreshes on app activation") { controller.availability == .available }
    }

    func testABlankQuestionIsNotSent() {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "  \n \t "
        XCTAssertFalse(controller.canSend)
        XCTAssertFalse(controller.send { context() })
        XCTAssertTrue(model.requests.isEmpty)
        XCTAssertTrue(controller.messages.isEmpty)
    }

    // MARK: Request

    func testTheRequestCarriesInstructionsWithBoardFactsAndTheSelectedService() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "이 서비스 뭐야?"
        XCTAssertTrue(controller.send { context(selected: facts()) })
        await wait { model.requests.count == 1 }
        let request = model.requests[0]
        XCTAssertEqual(request.prompt, "이 서비스 뭐야?")
        XCTAssertTrue(request.history.isEmpty)
        XCTAssertTrue(request.instructions.contains("서비스 총 12개"))
        XCTAssertTrue(request.instructions.contains("S1 dev.example.sync"))
        XCTAssertTrue(request.instructions.contains("현재 선택한 서비스: dev.example.sync"))
        XCTAssertLessThanOrEqual(request.instructions.count, ChatInstructionsBuilder.maxCharacters)
        XCTAssertEqual(request.lookup.entries.map(\.label), ["dev.example.sync"])
        XCTAssertEqual(controller.draft, "", "an accepted question leaves the box")
        controller.cancel()
    }

    func testWhatIsTypedIsCleanedBeforeItIsShownAndSent() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "API_KEY=hunter2 와 /Users/someone/secret 이 뭐야?"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        for text in [model.requests[0].prompt, controller.messages[0].text] {
            XCTAssertFalse(text.contains("hunter2"))
            XCTAssertFalse(text.contains("/Users/"))
        }
        XCTAssertEqual(controller.notice?.isError, false, "the person is told something was hidden")
        XCTAssertTrue(controller.notice?.text.contains("가려") == true)
        controller.cancel()
    }

    // MARK: Streaming and the result

    func testTheAnswerStreamsIntoTheListThenStays() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "첫 질문"
        XCTAssertTrue(controller.send { context() })
        XCTAssertTrue(controller.isResponding)
        XCTAssertEqual(controller.messages.map(\.role), [.user, .assistant])
        XCTAssertTrue(controller.messages[1].streaming)
        await wait { model.requests.count == 1 }
        model.yield("동기화 도우미")
        await wait("partial text appears while streaming") { controller.messages.last?.text == "동기화 도우미" }
        model.yield("동기화 도우미로 보입니다.")
        model.finish()
        await wait { !controller.isResponding }
        XCTAssertEqual(controller.messages.last?.text, "동기화 도우미로 보입니다.")
        XCTAssertEqual(controller.messages.last?.streaming, false)
        XCTAssertEqual(controller.answers, 1)
        XCTAssertNil(controller.notice)
    }

    func testAHealthClaimInTheAnswerIsReplacedAndSaidSo() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        await ask(controller, model, "괜찮아?", reply: "이 서비스는 정상적으로 작동합니다. 로그를 확인해 보세요.")
        XCTAssertEqual(controller.messages.last?.text, "건강 상태는 확인되지 않았습니다. 로그를 확인해 보세요.")
        XCTAssertEqual(controller.messages.last?.rewritten, true)
    }

    func testAnInternalCodeTheModelEchoesIsReplacedByTheServiceName() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        await ask(controller, model, "뭐가 문제야?", reply: "S1 dev.example.sync 서비스가 실패했습니다.")
        XCTAssertEqual(controller.messages.last?.text, "dev.example.sync 서비스가 실패했습니다.")
    }

    func testAnAnswerThatIsNotKoreanIsNotShown() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        model.yield("This service is a sync helper that runs in the background of the Mac.")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.messages.last?.text, "", "no English text while it streams")
        model.finish()
        await wait { !controller.isResponding }
        XCTAssertEqual(controller.notice, ChatController.Notice(text: ChatFailureText.message(for: .notKorean), isError: true))
        XCTAssertEqual(controller.messages.count, 0, "nothing answered, so the question is taken back")
        XCTAssertEqual(controller.draft, "질문")
    }

    func testAnEmptyAnswerIsAFailureNotABlankBubble() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        model.finish()
        await wait { !controller.isResponding }
        XCTAssertEqual(controller.notice?.text, ChatFailureText.message(for: .other))
        XCTAssertTrue(controller.messages.isEmpty)
    }

    // MARK: Several turns

    func testTheNextQuestionCarriesTheEarlierTurns() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        await ask(controller, model, "첫 질문", reply: "첫 답변입니다.")
        await ask(controller, model, "둘째 질문", reply: "둘째 답변입니다.")
        controller.draft = "셋째 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 3 }
        XCTAssertEqual(model.requests[1].history, [ChatTurn(user: "첫 질문", assistant: "첫 답변입니다.")])
        XCTAssertEqual(model.requests[2].history, [ChatTurn(user: "첫 질문", assistant: "첫 답변입니다."), ChatTurn(user: "둘째 질문", assistant: "둘째 답변입니다.")])
        controller.cancel()
    }

    func testOldTurnsAreCutWithoutSummaryAndTheListSaysSo() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        let long = String(repeating: "가나다라 ", count: 100).trimmingCharacters(in: .whitespaces)
        for index in 0..<6 { await ask(controller, model, "질문 \(index)", reply: long + "입니다.") }
        controller.draft = "마지막 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 7 }
        let request = model.requests[6]
        let budget = ChatBudget.historyCharacters(instructionsLength: request.instructions.count)
        XCTAssertLessThan(request.history.count, 6, "the oldest turns were left out")
        XCTAssertLessThanOrEqual(request.history.reduce(0) { $0 + $1.user.count + $1.assistant.count }, budget)
        XCTAssertEqual(request.history.last?.user, "질문 5", "the newest turns are the ones kept")
        XCTAssertTrue(controller.truncatedHistory)
        XCTAssertEqual(controller.messages.count, 14, "the list itself still shows everything: six turns, the new question and its waiting bubble")
        controller.cancel()
    }

    /// The characters of three such turns fit the character budget, but Korean costs more of the window per character than the budget
    /// assumes for Latin: the controller also holds the history to its estimated-token budget (`ChatBudget.maxHistoryTokens`).
    func testTheHistoryIsAlsoHeldToItsTokenBudgetNotOnlyItsCharacters() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        let answer = String(String(repeating: "이 서비스는 앱이 설치한 동기화 도우미입니다 ", count: 40).prefix(600))
        for index in 0..<5 { await ask(controller, model, "질문 \(index)", reply: answer) }
        controller.draft = "마지막 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 6 }
        let request = model.requests[5]
        let characters = ChatBudget.historyCharacters(instructionsLength: request.instructions.count)
        let byCharacters = ChatHistory.trim((0..<5).map { ChatTurn(user: "질문 \($0)", assistant: ChatReply.compose(answer).text) }, budget: characters).kept.count
        XCTAssertGreaterThan(byCharacters, request.history.count, "by characters alone more turns would have been kept (\(byCharacters))")
        XCTAssertLessThanOrEqual(request.history.reduce(0) { $0 + $1.tokens }, ChatBudget.maxHistoryTokens)
        XCTAssertFalse(request.history.isEmpty, "a full turn always fits")
        XCTAssertEqual(request.history.last?.user, "질문 4")
        XCTAssertTrue(controller.truncatedHistory)
        controller.cancel()
    }

    // MARK: One at a time

    func testASecondQuestionWhileOneIsRunningIsIgnored() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "첫 질문"
        XCTAssertTrue(controller.send { context() })
        controller.draft = "성급한 둘째 질문"
        XCTAssertFalse(controller.canSend)
        XCTAssertFalse(controller.send { context() })
        await wait { model.requests.count == 1 }
        XCTAssertEqual(model.requests.count, 1)
        XCTAssertEqual(controller.messages.count, 2)
        XCTAssertEqual(controller.draft, "성급한 둘째 질문", "what was typed meanwhile is kept")
        controller.cancel()
    }

    // MARK: Cancel

    func testCancelKeepsWhatHadStreamedAndMarksItInterrupted() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        model.yield("동기화 도우미로")
        await wait { controller.messages.last?.text == "동기화 도우미로" }
        controller.cancel()
        XCTAssertFalse(controller.isResponding)
        XCTAssertEqual(controller.messages.count, 2)
        XCTAssertEqual(controller.messages.last?.text, "동기화 도우미로")
        XCTAssertEqual(controller.messages.last?.interrupted, true)
        XCTAssertEqual(controller.messages.last?.streaming, false)
        XCTAssertNil(controller.notice, "a cancel is the person's own doing and is silent")
        await wait("the model's stream is told to stop") { model.terminations == 1 }
    }

    func testCancelBeforeAnyTextTakesTheQuestionBack() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        controller.cancel()
        XCTAssertTrue(controller.messages.isEmpty)
        XCTAssertEqual(controller.draft, "질문")
        XCTAssertNil(controller.notice)
    }

    func testALateAnswerAfterCancelIsIgnoredAndAskingAgainWorks() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "첫 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        controller.cancel()
        model.yield("늦게 도착한 답변입니다.", at: 0)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(controller.messages.isEmpty)
        await ask(controller, model, "둘째 질문", reply: "둘째 답변입니다.")
        XCTAssertEqual(controller.messages.map(\.text), ["둘째 질문", "둘째 답변입니다."])
    }

    // MARK: What the model is shown again

    func testAnAnswerThatWasCancelledIsNotHandedBackAsAFinishedOne() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "첫 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        model.yield("동기화 도우미로")
        await wait { controller.messages.last?.text == "동기화 도우미로" }
        controller.cancel()
        XCTAssertEqual(controller.messages.last?.interrupted, true)
        await ask(controller, model, "둘째 질문", reply: "둘째 답변입니다.")
        XCTAssertTrue(model.requests[1].history.isEmpty, "half an answer is not a turn the model gave")
        controller.draft = "셋째 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 3 }
        XCTAssertEqual(model.requests[2].history, [ChatTurn(user: "둘째 질문", assistant: "둘째 답변입니다.")], "only the finished turn comes back")
        controller.cancel()
    }

    func testAnAnswerThatFailedAfterSomeTextIsLeftOutToo() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "첫 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        model.yield("동기화 도우미로 보이")
        await wait { controller.messages.last?.text == "동기화 도우미로 보이" }
        model.finish(throwing: ExplainFailure.refused)
        await wait { !controller.isResponding }
        XCTAssertEqual(controller.messages.last?.interrupted, true)
        controller.dismissNotice()
        controller.draft = "다시 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 2 }
        XCTAssertTrue(model.requests[1].history.isEmpty)
        controller.cancel()
    }

    // MARK: The limit

    func testTheLimitFreesTheControllerEvenWhenTheModelNeverReturns() async {
        let model = StuckChatModel()
        let controller = ChatController(model: model, observesSystem: false, timeout: .milliseconds(80))
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait("the limit gives the controller back without waiting for the model") { !controller.isResponding }
        XCTAssertEqual(controller.notice, ChatController.Notice(text: ChatFailureText.message(for: .timedOut), isError: true))
        XCTAssertTrue(controller.messages.isEmpty, "nothing was answered, so the question is taken back")
        XCTAssertEqual(controller.draft, "질문")
        XCTAssertTrue(controller.canSend)
        XCTAssertTrue(controller.send { context() }, "and a new question is accepted at once")
        controller.cancel()
        model.release(nil)
    }

    func testAnAnswerThatComesBackAfterTheLimitIsDropped() async {
        let model = StuckChatModel()
        let controller = ChatController(model: model, observesSystem: false, timeout: .milliseconds(80))
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait { !controller.isResponding }
        model.release("늦게 돌아온 답변입니다.")
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(controller.messages.isEmpty, "a late answer is not added to a conversation that moved on")
        XCTAssertEqual(controller.answers, 0)
        XCTAssertFalse(controller.isResponding)
        model.release(nil)
    }

    func testALateAnswerNeverLandsInTheNextQuestionsBubble() async {
        let model = StuckChatModel()
        let controller = ChatController(model: model, observesSystem: false, timeout: .milliseconds(80))
        controller.draft = "첫 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { !controller.isResponding }
        controller.dismissNotice()
        controller.draft = "둘째 질문"
        XCTAssertTrue(controller.send { context() })
        model.release("첫 질문의 늦은 답변입니다.")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.messages.last?.text ?? "", "", "the new question's bubble is still waiting; the first question's late answer is not in it")
        controller.cancel()
        model.release(nil)
    }

    // MARK: Failures

    func testEveryFailureIsOneSentenceAndTheControllerKeepsWorking() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        let failures: [ExplainFailure] = [.refused, .unsupportedLanguage, .rateLimited, .decoding, .other]
        for (index, failure) in failures.enumerated() {
            controller.draft = "질문"
            XCTAssertTrue(controller.send { context() })
            await wait { model.requests.count == index + 1 }
            model.finish(throwing: failure)
            await wait { !controller.isResponding }
            XCTAssertEqual(controller.notice, ChatController.Notice(text: ChatFailureText.message(for: failure), isError: true))
            XCTAssertTrue(controller.messages.isEmpty, "\(failure): the unanswered question is taken back")
            XCTAssertEqual(controller.draft, "질문")
            controller.draft = ""
            controller.dismissNotice()
        }
        await ask(controller, model, "다시 질문", reply: "이제 답합니다.")
        XCTAssertEqual(controller.messages.last?.text, "이제 답합니다.")
    }

    func testAFailureAfterSomeTextKeepsTheTextAndSaysWhy() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        model.yield("동기화 도우미로 보이")
        await wait { controller.messages.last?.text == "동기화 도우미로 보이" }
        model.finish(throwing: ExplainFailure.refused)
        await wait { !controller.isResponding }
        XCTAssertEqual(controller.messages.last?.text, "동기화 도우미로 보이")
        XCTAssertEqual(controller.messages.last?.interrupted, true)
        XCTAssertEqual(controller.notice?.text, ChatFailureText.message(for: .refused))
    }

    func testAFrameworkErrorNeverReachesTheScreenAsText() async {
        struct Quoting: Error, LocalizedError { var errorDescription: String? { "secret prompt text API_KEY=hunter2" } }
        let model = ScriptedChatModel()
        let controller = makeController(model)
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 1 }
        model.finish(throwing: Quoting())
        await wait { !controller.isResponding }
        XCTAssertEqual(controller.notice?.text, ChatFailureText.message(for: .other))
        XCTAssertFalse(controller.notice?.text.contains("hunter2") ?? true)
    }

    func testAnOverlongConversationShrinksTheHistoryForTheNextQuestions() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        let long = String(repeating: "가나다라 ", count: 200)   // longer than one answer may be, so it is shown cut at the cap
        await ask(controller, model, "질문 0", reply: long)
        await ask(controller, model, "질문 1", reply: long)
        controller.draft = "질문 2"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 3 }
        let before = model.requests[2].history.count
        model.finish(throwing: ExplainFailure.contextTooLong)
        await wait { !controller.isResponding }
        XCTAssertEqual(controller.notice?.text, ChatFailureText.message(for: .contextTooLong))
        XCTAssertTrue(controller.truncatedHistory)
        controller.dismissNotice()
        controller.draft = "질문 2"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 4 }
        XCTAssertLessThan(model.requests[3].history.count, before, "the retry carries less of the earlier talk")
        controller.cancel()
    }

    func testAStalledModelIsStoppedWithTheTimeoutSentence() async {
        let model = ScriptedChatModel()
        let controller = makeController(model, timeout: .milliseconds(80))
        controller.draft = "질문"
        XCTAssertTrue(controller.send { context() })
        await wait("the timeout fires") { !controller.isResponding }
        XCTAssertEqual(controller.notice?.text, ChatFailureText.message(for: .timedOut))
        XCTAssertTrue(controller.messages.isEmpty)
        await wait("the stalled stream is cancelled") { model.terminations == 1 }
    }

    // MARK: New conversation

    func testANewConversationForgetsEverythingAndStopsARunningAnswer() async {
        let model = ScriptedChatModel()
        let controller = makeController(model)
        await ask(controller, model, "첫 질문", reply: "첫 답변입니다.")
        controller.draft = "둘째 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 2 }
        controller.draft = "쓰던 글"
        controller.newConversation()
        XCTAssertFalse(controller.isResponding)
        XCTAssertTrue(controller.messages.isEmpty)
        XCTAssertNil(controller.notice)
        XCTAssertFalse(controller.truncatedHistory)
        XCTAssertEqual(controller.draft, "쓰던 글", "what is being typed is not thrown away")
        await wait { model.terminations == 1 }
        controller.draft = "새 질문"
        XCTAssertTrue(controller.send { context() })
        await wait { model.requests.count == 3 }
        XCTAssertTrue(model.requests[2].history.isEmpty, "the new conversation starts from nothing")
        controller.cancel()
    }
}

/// The board's rows turned into what the chat is given when a question is sent.
@MainActor
final class ChatContextTests: XCTestCase {
    func row(_ label: String, local: Bool = true, exit: Int? = 78, pid: Int? = nil, current: Bool = true, path: String? = nil) -> BoardRow {
        let server = ServerRef(descriptorID: UUID(), name: local ? "Mac" : "Studio", isLocal: local, serverID: local ? nil : ServerID(UUID()), host: local ? nil : "studio.example.invalid")
        let service = Service(label: label, domain: "gui/501", path: path, runtime: exit.map { RuntimeEntry(pid: pid, exit: $0) })
        return BoardRow(id: "\(local ? "local" : "remote")|gui/501/\(label)", server: server, service: service, metrics: nil, observedAt: local ? nil : Date(), current: current)
    }

    func testCountsTheRowsBySourceAndPicksTheAttentionList() {
        let rows = [row("dev.example.a", exit: 78), row("dev.example.b", exit: 0, pid: 5), row("dev.example.c", exit: 78)]
        let context = ChatContext.make(rows: rows, scopeName: "이 Mac", selected: nil)
        XCTAssertEqual(context.board.scopeName, "이 Mac")
        XCTAssertEqual(context.board.serviceCount, 3)
        XCTAssertEqual(context.board.sourceCounts.values.reduce(0, +), 3, "every row falls in exactly one of the four sources")
        XCTAssertEqual(context.board.attention.candidateCount, AttentionSelector.select(rows.map(\.attentionCandidate)).candidateCount)
        XCTAssertGreaterThanOrEqual(context.board.attention.candidateCount, 2, "the two failed services need attention")
        XCTAssertNil(context.selected)
    }

    func testOnlyALocalServiceCarriesItsDefinitionPathForTheTool() {
        let local = row("dev.example.local", path: "/Users/example/Library/LaunchAgents/dev.example.local.plist")
        let remote = row("dev.example.remote", local: false, path: "/never/used.plist")
        let context = ChatContext.make(rows: [local, remote], scopeName: "전체 서버", selected: nil)
        XCTAssertEqual(context.entries.map(\.label), ["dev.example.local", "dev.example.remote"])
        XCTAssertEqual(context.entries[0].definitionPath, "/Users/example/Library/LaunchAgents/dev.example.local.plist")
        XCTAssertNil(context.entries[1].definitionPath, "a remote row has no definition on this Mac")
        XCTAssertEqual(context.entries.map(\.server), ["이 Mac", "Studio"], "this Mac is ‘이 Mac’ in the lookup as in the selection, so the model can match them")
    }

    func testTheSelectedServiceGivesItsFactsAndAStaleOneIsMarked() {
        let selected = row("dev.example.sync", current: false)
        let context = ChatContext.make(rows: [selected], scopeName: "이 Mac", selected: selected)
        XCTAssertEqual(context.selected?.label, "dev.example.sync")
        XCTAssertEqual(context.selected?.current, false)
        XCTAssertEqual(context.entries[0].facts.current, false)
    }
}
