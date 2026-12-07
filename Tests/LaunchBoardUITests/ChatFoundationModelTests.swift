import XCTest
import FoundationModels
@testable import LaunchBoard
import LaunchBoardCore

/// The Foundation Models side of the chat that can be checked without calling the model: the lookup tool's answer and the transcript a
/// request is turned into. Every name here is invented.
final class ChatFoundationModelTests: XCTestCase {
    func facts(_ label: String, state: RunState = .running, app: String? = nil) -> ExplainFacts {
        ExplainFacts(label: label, domain: "gui/501", sourceKind: .appInstalled, evidence: "실행 파일이 앱 번들 안에 있습니다.", appName: app, state: state,
                     termination: nil, hasPID: state == .running)
    }

    func entry(_ label: String, path: String?) -> ChatLookupEntry {
        ChatLookupEntry(id: "x|\(label)", label: label, name: label, server: path == nil ? "원격 Studio" : "이 Mac", facts: facts(label), definitionPath: path)
    }

    // MARK: Tool

    func testTheToolIsNamedAndDescribedAsReadOnly() {
        let tool = ChatServiceTool(lookup: ChatServiceLookup([]), inspect: { _ in ExplainLocalDetails() })
        XCTAssertEqual(tool.name, "lookupService")
        XCTAssertTrue(tool.description.contains("조회만"))
        XCTAssertTrue(tool.description.contains("바꾸지 않"))
    }

    func testTheToolAnswersWithTheFactsOfTheMatches() async throws {
        let tool = ChatServiceTool(lookup: ChatServiceLookup([entry("dev.example.sync", path: nil), entry("dev.example.printer", path: nil)]), inspect: { _ in ExplainLocalDetails() })
        let answer = try await tool.call(arguments: .init(query: "sync"))
        XCTAssertTrue(answer.contains("dev.example.sync"))
        XCTAssertFalse(answer.contains("dev.example.printer"))
        XCTAssertTrue(answer.contains("일치 1개"))
        XCTAssertTrue(answer.contains("원격 Studio"))
    }

    func testTheToolReadsTheSignatureAndStartConditionsOfLocalMatchesOnly() async throws {
        let inspected = Locked<[String]>([])
        let details = ExplainLocalDetails(definition: ExplainDefinitionSummary(runAtLoad: true), signature: .apple)
        let tool = ChatServiceTool(lookup: ChatServiceLookup([entry("dev.example.local", path: "/Users/example/Library/LaunchAgents/dev.example.local.plist"), entry("dev.example.remote", path: nil)]),
                                   inspect: { path in inspected.mutate { $0.append(path) }; return details })
        let answer = try await tool.call(arguments: .init(query: "dev.example"))
        XCTAssertEqual(inspected.value, ["/Users/example/Library/LaunchAgents/dev.example.local.plist"], "a remote service has no definition to read")
        XCTAssertTrue(answer.contains("Apple 서명"))
        XCTAssertTrue(answer.contains("RunAtLoad: 예"))
        XCTAssertFalse(answer.contains("LaunchAgents"), "the path is read, never handed to the model")
        XCTAssertFalse(answer.contains("/Users/"))
    }

    /// The same label on this Mac and on two servers, with facts long enough that the three together do not fit one answer: a plain lookup
    /// then answers in short lines, and naming a server answers that one in full, with the signature and start conditions read from the
    /// definition on this Mac.
    func testTheToolNarrowsSeveralServicesOfOneLabelToOneServerAndThenGivesAllItsFacts() async throws {
        let inspected = Locked<[String]>([])
        let details = ExplainLocalDetails(definition: ExplainDefinitionSummary(runAtLoad: true), signature: .apple)
        func same(_ server: String, _ id: String, path: String?) -> ChatLookupEntry {
            let long = ExplainFacts(label: "dev.example.atlas", domain: "gui/501", sourceKind: .appInstalled,
                                    evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있고 서드파티 개발자가 서명한 앱의 도우미입니다. 앱을 지우면 함께 사라집니다.",
                                    appName: "Sync Studio", state: .failed, termination: .exitCode(78), hasPID: false)
            return ChatLookupEntry(id: id, label: "dev.example.atlas", name: "Atlas API", server: server, facts: long, definitionPath: path)
        }
        let tool = ChatServiceTool(lookup: ChatServiceLookup([same("이 Mac", "local|gui/501/dev.example.atlas", path: "/Users/example/Library/LaunchAgents/dev.example.atlas.plist"),
                                                              same("Studio (ID 1a2b3c4d)", "1A2B3C4D-0000-4000-8000-000000000001|gui/501/dev.example.atlas", path: nil),
                                                              same("Studio (ID 5e6f7a8b)", "5E6F7A8B-0000-4000-8000-000000000002|gui/501/dev.example.atlas", path: nil)]),
                                   inspect: { path in inspected.mutate { $0.append(path) }; return details })
        let all = try await tool.call(arguments: .init(query: "atlas"))
        XCTAssertTrue(all.contains("일치 3개"), all)
        XCTAssertFalse(all.contains("Apple 서명"), "several matches come back short: \(all)")
        XCTAssertTrue(all.contains("server 인자"), "and say how to get the rest: \(all)")
        let one = try await tool.call(arguments: .init(query: "atlas", server: "이 Mac"))
        XCTAssertTrue(one.contains("일치 1개"), one)
        XCTAssertTrue(one.contains("Apple 서명") && one.contains("RunAtLoad: 예"), "the one match has its signature and start conditions: \(one)")
        XCTAssertFalse(one.contains("/Users/"), "the path is read and never handed to the model")
        let other = try await tool.call(arguments: .init(query: "atlas", server: "5e6f7a8b"))
        XCTAssertTrue(other.contains("서버 Studio (ID 5e6f7a8b)"), other)
        XCTAssertFalse(other.contains("1a2b3c4d"), "the other Studio is not in it")
        XCTAssertFalse(other.contains("서명 "), "a remote service has no definition to read here: \(other)")
        XCTAssertEqual(inspected.value.count, 2, "only the one definition on this Mac is read, by the broad lookup and by the one naming it: \(inspected.value)")
    }

    func testTheToolsArgumentsNameTheServerAsOptional() {
        // The call without a server is still valid: the model may leave it out.
        let withoutServer = ChatServiceTool.Arguments(query: "sync")
        XCTAssertNil(withoutServer.server)
    }

    func testTheToolSaysSoWhenNothingMatches() async throws {
        let tool = ChatServiceTool(lookup: ChatServiceLookup([entry("dev.example.sync", path: nil)]), inspect: { _ in ExplainLocalDetails() })
        let answer = try await tool.call(arguments: .init(query: "no-such-service"))
        XCTAssertTrue(answer.contains("일치하는 서비스가 없습니다"))
    }

    func testTheToolReadsAtMostFiveDefinitions() async throws {
        let inspected = Locked(0)
        let entries = (0..<9).map { entry("dev.example.job\($0)", path: "/p/\($0).plist") }
        let tool = ChatServiceTool(lookup: ChatServiceLookup(entries), inspect: { _ in inspected.mutate { $0 += 1 }; return ExplainLocalDetails() })
        _ = try await tool.call(arguments: .init(query: "job"))
        XCTAssertEqual(inspected.value, ChatServiceLookup.limit)
    }

    // MARK: Transcript

    func testTheTranscriptIsInstructionsThenEveryEarlierTurnThenNothingElse() throws {
        let request = ChatRequest(instructions: "규칙과 보드 사실", history: [ChatTurn(user: "첫 질문", assistant: "첫 답"), ChatTurn(user: "둘째 질문", assistant: "둘째 답")],
                                  prompt: "셋째 질문", lookup: ChatServiceLookup([]))
        let entries = SystemChatModel.transcriptEntries(for: request, tools: SystemChatModel.tools(for: request))
        XCTAssertEqual(entries.count, 5)
        func text(_ segments: [Transcript.Segment]) -> String {
            segments.compactMap { if case let .text(segment) = $0 { segment.content } else { nil } }.joined()
        }
        guard case let .instructions(instructions) = entries[0] else { return XCTFail("the first entry is the instructions") }
        XCTAssertEqual(text(instructions.segments), "규칙과 보드 사실")
        XCTAssertEqual(instructions.toolDefinitions.map(\.name), ["lookupService", "lookupDefinitionIssues"])
        guard case let .prompt(first) = entries[1], case let .response(firstAnswer) = entries[2], case let .prompt(second) = entries[3], case let .response(secondAnswer) = entries[4] else {
            return XCTFail("prompt and response alternate")
        }
        XCTAssertEqual([text(first.segments), text(firstAnswer.segments), text(second.segments), text(secondAnswer.segments)], ["첫 질문", "첫 답", "둘째 질문", "둘째 답"])
        XCTAssertFalse(entries.contains { entry in if case let .prompt(prompt) = entry { text(prompt.segments) == "셋째 질문" } else { false } }, "the new question is sent, not part of the history")
    }

    /// The model may call both lookups in one turn, so the window is checked with both of their largest answers reserved (measured:
    /// 652 + 407 = 1,059 tokens, see `ChatRealModelTests.testRealWorstCaseStaysInsideTheWindow`, which also pins the measured sizes to this).
    func testTheReserveHoldsTheLargestAnswersOfBothLookupsAndDecidesTheFit() {
        XCTAssertGreaterThanOrEqual(SystemChatModel.toolOutputReserveTokens, 652 + 407)
        XCTAssertGreaterThanOrEqual(SystemChatModel.toolOutputReserveTokens, ChatBudget.serviceToolOutputTokens + ChatBudget.issueToolOutputTokens,
                                    "the token limits of the two answers add up to what the pre-check sets aside")
        let window = 4_096, answer = 420
        let reserve = SystemChatModel.toolOutputReserveTokens
        let room = window - answer - reserve
        XCTAssertTrue(SystemChatModel.fits(used: room - 300, asked: 300, answer: answer, window: window), "exactly full still fits")
        XCTAssertFalse(SystemChatModel.fits(used: room - 299, asked: 300, answer: answer, window: window), "one token over does not")
        XCTAssertFalse(SystemChatModel.fits(used: 2_600, asked: 200, answer: answer, window: window), "2,600 + 200 + 420 = 3,220 fit with the old 700 reserve (3,920) but not with both lookups reserved (4,320)")
        XCTAssertTrue(SystemChatModel.fits(used: 2_300, asked: 200, answer: answer, window: window))
        // A refusal is a context overflow, which the controller answers by halving the history it keeps (ChatControllerTests).
        XCTAssertEqual(ChatFailureText.message(for: .contextTooLong), "대화가 모델의 처리 한도를 넘어 답하지 못했습니다(오래된 대화를 줄였으니 다시 질문해 주세요).")
    }

    func testFrameworkErrorsMapToTheChatFailures() {
        XCTAssertTrue(SystemChatModel.failure(from: CancellationError()) is CancellationError, "a cancellation stays a cancellation")
        XCTAssertEqual(SystemChatModel.failure(from: ExplainFailure.refused) as? ExplainFailure, .refused)
        XCTAssertEqual(SystemChatModel.failure(from: URLError(.cancelled)) as? ExplainFailure, .other)
        // With a tool in the session this system reports an over-long input as a `GenerativeError` whose text counts tokens, not as a
        // `LanguageModelError`; the text is only classified, never shown.
        XCTAssertEqual(SystemChatModel.failure(from: GenerativeError(description: "Provided 72,558 tokens, but the maximum allowed is 4,096.")) as? ExplainFailure, .contextTooLong)
        XCTAssertEqual(SystemChatModel.failure(from: GenerativeError(description: "Provided tokens are fine, nothing else")) as? ExplainFailure, .other)
        // A tool that throws is reported by the framework wrapped in ToolCallError; its text can quote the arguments, so it is not shown.
        let tool = ChatServiceTool(lookup: ChatServiceLookup([]), inspect: { _ in ExplainLocalDetails() })
        let wrapped = LanguageModelSession.ToolCallError(tool: tool, underlyingError: URLError(.badURL))
        XCTAssertEqual(SystemChatModel.failure(from: wrapped) as? ExplainFailure, .other)
    }

    /// The one error type this system throws for an over-long input from a session with a tool (observed, not documented) says so only in
    /// words. Those words are trusted from that type alone: any other error that merely quotes them (a tool's error, a log line) is not
    /// a reason to cut the history, and the typed errors of the framework always win over the words.
    func testTheTokenCountPhraseIsOnlyTrustedFromTheErrorTypeThatCarriesIt() {
        struct Quoting: Error, CustomStringConvertible { var description: String }
        let phrase = "Provided 72,558 tokens, but the maximum allowed is 4,096."
        XCTAssertEqual(SystemChatModel.failure(from: Quoting(description: phrase)) as? ExplainFailure, .other, "another type quoting the phrase is not a context overflow")
        XCTAssertEqual(SystemChatModel.failure(from: URLError(.badURL, userInfo: [NSLocalizedDescriptionKey: phrase])) as? ExplainFailure, .other)
        let tool = ChatServiceTool(lookup: ChatServiceLookup([]), inspect: { _ in ExplainLocalDetails() })
        XCTAssertEqual(SystemChatModel.failure(from: LanguageModelSession.ToolCallError(tool: tool, underlyingError: GenerativeError(description: phrase))) as? ExplainFailure, .other,
                       "a tool's failure is never read as a window overflow, whatever it quotes")
        XCTAssertEqual(SystemChatModel.failure(from: GenerativeError(description: "inferenceFailed")) as? ExplainFailure, .other, "a GenerativeError without the phrase stays a plain failure")
        XCTAssertEqual(SystemChatModel.failure(from: GenerativeError(description: "provided 9 TOKENS but nothing")) as? ExplainFailure, .other)
    }
}

/// Stands in for the framework's `GenerativeError`, which a session with a tool throws for an over-long input; only its type name and text matter.
struct GenerativeError: Error, CustomStringConvertible { var description: String }

/// A box a `@Sendable` closure can write to.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
