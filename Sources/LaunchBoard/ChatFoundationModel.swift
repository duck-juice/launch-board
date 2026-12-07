import Foundation
import FoundationModels
import LaunchBoardCore

// The Apple Intelligence (Foundation Models) side of the chat. Everything the model sees comes from `ChatRequest` in LaunchBoardCore;
// this file turns that request into a session and the stream back into text. On-device only: the framework runs the system model
// locally and this app makes no network call for it.

/// The first of the model's two tools: it looks services up on the board and returns facts. It reads and reports; nothing in it can
/// start, stop or change a service, a file or a setting.
struct ChatServiceTool: Tool {
    let name = "lookupService"
    let description = "보드에 있는 launchd 서비스를 이름이나 label의 일부로 찾아 출처·상태·최근 종료·서명·시작 조건·포트·사용량을 돌려줍니다. 조회만 하며 서비스를 바꾸지 않습니다."
    let lookup: ChatServiceLookup
    /// Reads the signature and start conditions of a local service's definition; replaced in tests so no file is touched.
    let inspect: @Sendable (String) -> ExplainLocalDetails

    @Generable
    struct Arguments {
        @Guide(description: "찾을 서비스의 이름이나 label의 일부. 예: sync")
        var query: String
        @Guide(description: "서버 이름이나 ID 앞 8자리. 같은 label이 여러 서버에 있을 때만")
        var server: String?
    }

    init(lookup: ChatServiceLookup, inspect: @escaping @Sendable (String) -> ExplainLocalDetails = { ExplainLocalInspector.inspect(definitionPath: $0) }) {
        self.lookup = lookup
        self.inspect = inspect
    }

    func call(arguments: Arguments) async throws -> String {
        var result = lookup.search(arguments.query, server: arguments.server)
        // A match on this Mac gets the signature and start conditions of its definition, as "이 서비스 설명" does; a remote one has none.
        for index in result.matches.indices {
            guard let path = result.matches[index].definitionPath else { continue }
            let details = inspect(path)
            result.matches[index].facts.definition = details.definition
            result.matches[index].facts.signature = details.signature
        }
        return lookup.render(result, query: arguments.query, server: arguments.server)
    }
}

/// The second tool: it lists the definition-file problems the banner counts ("정의 확인 필요 N개 · 빈 정의 파일 M개"), by kind, folder and
/// file name, with the app's own message for each kind. It reports and nothing else; it never gives a full path and cannot touch a file.
/// Both arguments are optional, so the model may call it with none.
struct ChatDefinitionIssuesTool: Tool {
    let name = "lookupDefinitionIssues"
    let description = "정의 확인 필요·빈 정의 파일로 센 launchd 정의 파일 문제를 종류, 폴더, 파일 이름, 서비스 ID와 안내 문구로 돌려줍니다. 조회만 하며 파일이나 서비스를 바꾸지 않습니다."
    let lookup: ChatDefinitionIssueLookup

    @Generable
    struct Arguments {
        @Guide(description: "문제 종류 이름의 일부. 예: 중복, 읽기, 빈 정의, 확인 필요. 비워 두면 모든 종류")
        var kind: String?
        @Guide(description: "파일 이름이나 서비스 ID의 일부. 비워 두면 전체")
        var query: String?
    }

    func call(arguments: Arguments) async throws -> String {
        lookup.render(lookup.search(kind: arguments.kind, query: arguments.query), kind: arguments.kind, query: arguments.query)
    }
}

struct SystemChatModel: ChatModel {
    /// Low temperature and a short answer: the answer restates given facts, so variety only adds room for invention.
    static let options = GenerationOptions(temperature: 0.3, maximumResponseTokens: 420)

    func availability() -> ExplainAvailability { SystemExplainModel().availability() }

    /// The two lookups of a request, bound to the board as it was when the question was asked.
    static func tools(for request: ChatRequest) -> [any Tool] {
        [ChatServiceTool(lookup: request.lookup), ChatDefinitionIssuesTool(lookup: request.issueLookup)]
    }

    /// The transcript the session starts from: the instructions (with the tools' definitions), then each earlier turn as a prompt and a
    /// response. The new question is not in it; it is what the session is asked.
    static func transcriptEntries(for request: ChatRequest, tools: [any Tool]) -> [Transcript.Entry] {
        func segments(_ text: String) -> [Transcript.Segment] { [.text(Transcript.TextSegment(content: text))] }
        var entries: [Transcript.Entry] = [.instructions(Transcript.Instructions(segments: segments(request.instructions), toolDefinitions: tools.map { Transcript.ToolDefinition(tool: $0) }))]
        for turn in request.history {
            entries.append(.prompt(Transcript.Prompt(segments: segments(turn.user))))
            entries.append(.response(Transcript.Response(assetIDs: [], segments: segments(turn.assistant))))
        }
        return entries
    }

    /// One fresh session per question, seeded with the history the controller kept (already cut to the window), so no state hides in
    /// a long-lived session: a cancelled or failed answer leaves nothing behind.
    func reply(to request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let tools = Self.tools(for: request)
                    let entries = Self.transcriptEntries(for: request, tools: tools)
                    try await Self.checkFits(entries, prompt: request.prompt)
                    let session = LanguageModelSession(tools: tools, transcript: Transcript(entries: entries))
                    // Each snapshot holds the whole answer so far, not the newest piece.
                    for try await snapshot in session.streamResponse(to: request.prompt, options: Self.options) {
                        try Task.checkCancellation()
                        continuation.yield(snapshot.content)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.failure(from: error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// What lookup answers can add to the window. The model may call both tools in one turn, so this is the sum of their largest
    /// answers, measured (service lookup 652 + definition problems 407 = 1,059 tokens) and rounded up.
    static let toolOutputReserveTokens = 1_060

    /// Whether the transcript, the question, the longest answer and the lookups' reserve fit in the window.
    static func fits(used: Int, asked: Int, answer: Int, window: Int) -> Bool {
        used + asked + answer + toolOutputReserveTokens <= window
    }

    /// Where the framework can count tokens (macOS 26.4 and later), says so before generating when the instructions, history and
    /// question plus the longest answer and a lookup result would not fit, instead of waiting for the framework to refuse.
    static func checkFits(_ entries: [Transcript.Entry], prompt: String) async throws {
        guard #available(macOS 26.4, *) else { return }
        let model = SystemLanguageModel.default
        guard let used = try? await model.tokenCount(for: entries), let asked = try? await model.tokenCount(for: prompt) else { return }
        if !fits(used: used, asked: asked, answer: options.maximumResponseTokens ?? 0, window: model.contextSize) { throw ExplainFailure.contextTooLong }
    }

    /// With a tool in the session this system reports an over-long input as a `GenerativeError` whose text counts the tokens, not as
    /// `LanguageModelError` (observed on macOS 27.0.1; the SDK does not document it). That error has no case for it, so its words are
    /// the only sign, and they are trusted from that type alone: another error that merely quotes them is not an overflow. The text is
    /// only classified here, never shown. Where the words differ (an OS this was not seen on) the error stays a plain failure and the
    /// history is not cut; from macOS 26.4 `checkFits` catches the overflow before the framework is asked.
    private static let tokenOverflow = try! NSRegularExpression(pattern: #"Provided [0-9,]+ tokens, but the maximum allowed is [0-9,]+"#)

    static func isContextOverflow(_ error: Error) -> Bool {
        guard String(describing: type(of: error)).contains("GenerativeError") else { return false }
        let text = String(describing: error) + " " + error.localizedDescription
        return tokenOverflow.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Maps framework errors to `ExplainFailure`, as the explanation does, typed errors first. A tool that throws arrives wrapped in
    /// `ToolCallError`, whose text can quote the tool's arguments, so it is never shown or read for an overflow.
    static func failure(from error: Error) -> Error {
        if error is LanguageModelSession.ToolCallError { return ExplainFailure.other }
        let mapped = SystemExplainModel.failure(from: error)
        if let failure = mapped as? ExplainFailure, failure == .other, isContextOverflow(error) { return ExplainFailure.contextTooLong }
        return mapped
    }
}
