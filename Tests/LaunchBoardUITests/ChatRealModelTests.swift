import XCTest
import FoundationModels
@testable import LaunchBoard
import LaunchBoardCore

/// Opt-in: `LAUNCH_BOARD_FM_TEST=1 scripts/test.sh`. These call the real on-device Apple Intelligence model with synthetic facts only
/// (invented labels, no definition files, nothing read from this Mac's services). They are skipped by default so the normal suite never
/// depends on the model, the setting or the machine. Output is printed so a run leaves evidence.
final class ChatRealModelTests: XCTestCase {
    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["LAUNCH_BOARD_FM_TEST"] == "1" else {
            throw XCTSkip("Opt-in: calls the on-device Apple Intelligence model (set LAUNCH_BOARD_FM_TEST=1)")
        }
        guard SystemChatModel().availability().isAvailable else {
            throw XCTSkip("Apple Intelligence is not available here: \(String(describing: SystemChatModel().availability()))")
        }
    }

    /// stderr is unbuffered, so the evidence survives however the runner ends the process.
    func log(_ items: Any...) { FileHandle.standardError.write(Data((items.map { "\($0)" }.joined(separator: " ") + "\n").utf8)) }

    let failedSync = ExplainFacts(label: "dev.example.sync", domain: "gui/501", sourceKind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.",
                                  appName: "Sync Studio", signature: .thirdParty, state: .failed, termination: .exitCode(78), hasPID: false,
                                  definition: ExplainDefinitionSummary(runAtLoad: true, keepAlive: .conditional(["SuccessfulExit"])), tcpPorts: nil)
    let runningPrinter = ExplainFacts(label: "dev.example.printer", domain: "gui/501", sourceKind: .launched, evidence: "사용자 경로의 스크립트를 직접 실행합니다.", signature: .adHoc,
                                      state: .running, termination: .success, hasPID: true, tcpPorts: [631], cpuPercent: 0.4, rssBytes: 30 * 1_048_576)

    var entries: [ChatLookupEntry] {
        [ChatLookupEntry(id: "local|gui/501/dev.example.sync", label: "dev.example.sync", name: "Sync Helper", server: "이 Mac", facts: failedSync),
         ChatLookupEntry(id: "local|gui/501/dev.example.printer", label: "dev.example.printer", name: "Printer Bridge", server: "이 Mac", facts: runningPrinter)]
    }

    var board: ChatBoardSnapshot {
        let selection = AttentionSelector.select([AttentionCandidate(id: "local|gui/501/dev.example.sync", label: "dev.example.sync", displayName: "Sync Helper", state: .failed,
                                                                      termination: .exitCode(78), sourceKind: .appInstalled)])
        return ChatBoardSnapshot(scopeName: "이 Mac", serviceCount: 12, sourceCounts: [.launched: 5, .appInstalled: 4, .macOS: 2, .unclassified: 1], attention: selection)
    }

    func request(_ prompt: String, history: [ChatTurn] = [], selected: ExplainFacts? = nil) -> ChatRequest {
        ChatRequest(instructions: ChatInstructionsBuilder.instructions(board: board, selected: selected), history: history, prompt: prompt, lookup: ChatServiceLookup(entries))
    }

    func collect(_ request: ChatRequest) async throws -> (text: String, snapshots: Int, seconds: Double) {
        let start = Date()
        var last = ""
        var snapshots = 0
        for try await text in SystemChatModel().reply(to: request) { last = text; snapshots += 1 }
        return (last, snapshots, Date().timeIntervalSince(start))
    }

    func testRealAnswerStreamsKoreanAndPassesTheOutputCheck() async throws {
        let result = try await collect(request("지금 주의가 필요한 서비스가 뭐가 있어?"))
        let reply = ChatReply.compose(result.text)
        log("FM chat answer (\(String(format: "%.1f", result.seconds))s, \(result.snapshots) snapshots, rewritten=\(reply.rewritten), language=\(reply.language)):")
        log(reply.text)
        XCTAssertFalse(reply.isEmpty)
        XCTAssertEqual(reply.language, .korean)
        XCTAssertGreaterThan(result.snapshots, 1, "the answer streams in more than one piece")
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(reply.text))
        XCTAssertFalse(reply.text.contains("/Users/"))
    }

    func testRealModelCallsTheLookupToolForAServiceQuestion() async throws {
        let ask = request("dev.example.printer 서비스는 뭐고 지금 어떤 상태야?")
        let tools = SystemChatModel.tools(for: ask)
        let session = LanguageModelSession(tools: tools, transcript: Transcript(entries: SystemChatModel.transcriptEntries(for: ask, tools: tools)))
        let response = try await session.respond(to: ask.prompt, options: SystemChatModel.options)
        var calls: [String] = []
        var outputs: [String] = []
        for entry in session.transcript {
            switch entry {
            case let .toolCalls(toolCalls): calls += toolCalls.map { "\($0.toolName)(\($0.arguments))" }
            case let .toolOutput(output): outputs.append(output.segments.compactMap { if case let .text(text) = $0 { text.content } else { nil } }.joined())
            default: break
            }
        }
        log("FM tool calls:", calls)
        log("FM tool output:", outputs.joined(separator: " | "))
        log("FM answer after the tool:", ChatReply.compose(response.content).text)
        XCTAssertFalse(calls.isEmpty, "a question about a named service makes the model look it up")
        XCTAssertTrue(calls.allSatisfy { $0.hasPrefix("lookupService") })
        XCTAssertTrue(outputs.joined().contains("dev.example.printer"))
    }

    // MARK: Definition-file problems (D-0023)

    /// The banner's numbers from the report: 정의 확인 필요 5개 · 빈 정의 파일 2개, with invented files in the folders the board scans.
    var definitionIssues: ChatDefinitionIssues {
        let agents = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents").path
        return ChatDefinitionIssues(local: [
            DefinitionIssue(kind: .invalidPlist, path: agents + "/dev.example.broken.plist"),
            DefinitionIssue(kind: .permissionDenied, path: "/Library/LaunchDaemons/dev.example.locked.plist"),
            DefinitionIssue(kind: .duplicateLabel, path: agents + "/dev.example.sync.plist", serviceID: "gui/501/dev.example.sync"),
            DefinitionIssue(kind: .duplicateLabel, path: "/Library/LaunchAgents/dev.example.sync.plist", serviceID: "gui/501/dev.example.sync"),
            DefinitionIssue(kind: .unreadableDefinition, path: agents + "/dev.example.halfwritten.plist"),
            DefinitionIssue(kind: .emptyDefinition, path: agents + "/dev.example.empty.plist"),
            DefinitionIssue(kind: .emptyDefinition, path: "/Library/LaunchAgents/dev.example.cleared.plist")])
    }

    func issueRequest(_ prompt: String, shown: Bool = true) -> ChatRequest {
        let selection = AttentionSelector.select([AttentionCandidate(id: "local|gui/501/dev.example.sync", label: "dev.example.sync", displayName: "Sync Helper", state: .failed,
                                                                      termination: .exitCode(78), sourceKind: .appInstalled)])
        let snapshot = ChatBoardSnapshot(scopeName: "이 Mac", serviceCount: 12, sourceCounts: [.launched: 5, .appInstalled: 4, .macOS: 2, .unclassified: 1], attention: selection,
                                         definitionIssues: shown ? definitionIssues : ChatDefinitionIssues(local: Array(definitionIssues.local!.filter(\.isWarning).prefix(0))))
        return ChatRequest(instructions: ChatInstructionsBuilder.instructions(board: snapshot, selected: nil), history: [], prompt: prompt, lookup: ChatServiceLookup(entries),
                           issueLookup: ChatDefinitionIssueLookup(definitionIssues))
    }

    /// Runs one question through a session built like the app's, and returns the answer with the tool calls and tool outputs of the turn.
    func runWithTools(_ ask: ChatRequest) async throws -> (answer: String, calls: [String], outputs: [String]) {
        let tools = SystemChatModel.tools(for: ask)
        let session = LanguageModelSession(tools: tools, transcript: Transcript(entries: SystemChatModel.transcriptEntries(for: ask, tools: tools)))
        let response = try await session.respond(to: ask.prompt, options: SystemChatModel.options)
        var calls: [String] = []
        var outputs: [String] = []
        for entry in session.transcript {
            switch entry {
            case let .toolCalls(toolCalls): calls += toolCalls.map { "\($0.toolName)(\($0.arguments))" }
            case let .toolOutput(output): outputs.append(output.segments.compactMap { if case let .text(text) = $0 { text.content } else { nil } }.joined())
            default: break
            }
        }
        return (ChatReply.compose(response.content).text, calls, outputs)
    }

    func testRealQuestionAboutTheDefinitionProblemCountIsAnsweredFromTheFacts() async throws {
        let ask = issueRequest("정의확인 필요 5개는 뭐야?")
        log("FM instructions (\(ask.instructions.count) chars):\n" + ask.instructions)
        let result = try await runWithTools(ask)
        log("FM definition question — tool calls:", result.calls)
        log("FM definition question — tool outputs:", result.outputs.joined(separator: " | "))
        log("FM definition question — answer:", result.answer)
        XCTAssertFalse(result.answer.contains("없습니다") && !result.answer.contains("5"), "it must not say there are none")
        XCTAssertTrue(result.answer.contains("5") || result.answer.contains("다섯") || !result.outputs.isEmpty, "the count is stated, or the tool was asked")
        XCTAssertFalse(result.answer.contains("/Users/"))
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(result.answer))
    }

    func testRealQuestionAboutWhichFilesCallsTheDefinitionTool() async throws {
        let ask = issueRequest("정의 확인 필요 파일이 어떤 건지 목록으로 알려 줘.")
        let result = try await runWithTools(ask)
        log("FM definition files — tool calls:", result.calls)
        log("FM definition files — tool outputs:", result.outputs.joined(separator: " | "))
        log("FM definition files — answer:", result.answer)
        XCTAssertFalse(result.answer.contains("/Users/"))
        XCTAssertTrue(result.answer.contains("dev.example") || !result.calls.isEmpty, "the answer names files, or the tool was used")
    }

    func testRealQuestionAboutADuplicateKindNarrowsTheTool() async throws {
        let ask = issueRequest("같은 Label이 중복된 정의 파일은 어느 것들이야?")
        let result = try await runWithTools(ask)
        log("FM duplicate question — tool calls:", result.calls)
        log("FM duplicate question — tool outputs:", result.outputs.joined(separator: " | "))
        log("FM duplicate question — answer:", result.answer)
        XCTAssertFalse(result.answer.contains("/Users/"))
        XCTAssertTrue(result.answer.contains("sync") || result.outputs.joined().contains("sync"), "the duplicates are the two definitions of the sync service: the answer names them, or the narrowed tool result did")
    }

    func testRealSecondTurnSeesTheFirst() async throws {
        let first = try await collect(request("dev.example.sync 서비스가 뭐야?"))
        let firstReply = ChatReply.compose(first.text)
        log("FM turn 1:", firstReply.text)
        let second = try await collect(request("그 서비스는 마지막에 어떻게 종료됐어?", history: [ChatTurn(user: "dev.example.sync 서비스가 뭐야?", assistant: firstReply.text)]))
        let secondReply = ChatReply.compose(second.text)
        log("FM turn 2 (\(String(format: "%.1f", second.seconds))s):", secondReply.text)
        XCTAssertEqual(secondReply.language, .korean)
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(secondReply.text))
        XCTAssertTrue(secondReply.text.contains("78"), "the follow-up refers to ‘that service’: it needs the earlier turn (and the lookup) to find the exit code")
    }

    // MARK: Selection (D-0024)

    func selectionRequest(_ prompt: String, selection: ChatSelection, selected: ExplainFacts? = nil) -> ChatRequest {
        let attention = AttentionSelector.select([AttentionCandidate(id: "local|gui/501/dev.example.sync", label: "dev.example.sync", displayName: "Sync Helper", state: .failed,
                                                                     termination: .exitCode(78), sourceKind: .appInstalled)])
        let snapshot = ChatBoardSnapshot(scopeName: "이 Mac", serviceCount: 12, sourceCounts: [.launched: 5, .appInstalled: 4, .macOS: 2, .unclassified: 1], attention: attention, selection: selection)
        return ChatRequest(instructions: ChatInstructionsBuilder.instructions(board: snapshot, selected: selected), history: [], prompt: prompt, lookup: ChatServiceLookup(entries))
    }

    /// One service is selected and the person asks "이거 뭐야?": the answer must be about that service. Three runs, since the model's answers vary;
    /// the output of each is printed.
    func testRealThisQuestionAnswersAboutTheSelectedService() async throws {
        let selection = ChatSelection(items: [ChatSelection.Item(label: "dev.example.printer", name: "Printer Bridge", sourceKind: .launched, state: .running)])
        let ask = selectionRequest("이거 뭐야?", selection: selection, selected: runningPrinter)
        log("FM selection instructions (\(ask.instructions.count) chars):\n" + ask.instructions)
        var hits = 0
        for run in 1...3 {
            let result = try await runWithTools(ask)
            // About the selection: it is named, or one of its own facts is stated (its port, its signature, its CPU and memory use); the model often
            // describes the service without naming it.
            let named = ["Printer", "printer", "프린터", "631", "ad-hoc", "임시", "0.4%", "30.0 MB"].contains { result.answer.contains($0) }
            if named { hits += 1 }
            log("FM ‘이거 뭐야?’ run \(run) — tool calls:", result.calls, "— named the selected service:", named)
            log("FM ‘이거 뭐야?’ run \(run) — answer:", result.answer)
            XCTAssertFalse(result.answer.contains("/Users/"))
            XCTAssertFalse(ExplainOutputGuard.containsAssertion(result.answer))
        }
        XCTAssertGreaterThanOrEqual(hits, 2, "‘이거’ is the selected service in at least two of three answers")
    }

    func testRealQuestionAboutSeveralSelectedServicesNamesThem() async throws {
        let selection = ChatSelection(items: [ChatSelection.Item(label: "dev.example.sync", name: "Sync Helper", sourceKind: .appInstalled, state: .failed),
                                              ChatSelection.Item(label: "dev.example.printer", name: "Printer Bridge", sourceKind: .launched, state: .running)])
        let result = try await runWithTools(selectionRequest("내가 고른 것들 중에 실패한 게 있어?", selection: selection))
        log("FM several selected — tool calls:", result.calls)
        log("FM several selected — answer:", result.answer)
        XCTAssertTrue(result.answer.contains("sync") || result.answer.contains("Sync"), "the failed one of the two selected is named")
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(result.answer))
    }

    func testRealThisQuestionWithAServerSelectedIsAboutTheServer() async throws {
        let result = try await runWithTools(selectionRequest("이거 뭐야?", selection: ChatSelection(serverName: "Studio")))
        log("FM server selected — tool calls:", result.calls)
        log("FM server selected — answer:", result.answer)
        XCTAssertTrue(result.answer.contains("Studio") || result.answer.contains("서버"), "the answer is about the selected server")
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(result.answer))
    }

    /// Tokens per character by script, as the framework counts them, against `ChatTokenEstimate`. The estimate budgets the instructions,
    /// the history, the question and the tools' answers, so for every text the app builds from names, labels, file names and Korean
    /// sentences it must not be below the count. The two kinds it does not cover (Hangul run together, rare characters) are measured and
    /// reported, and the test checks they really are below: if they ever are not, the estimate has been tightened past what it claims.
    func testRealTokenEstimateIsNotBelowTheCountForTheTextsTheAppBuilds() async throws {
        guard #available(macOS 26.4, *) else { throw XCTSkip("tokenCount needs macOS 26.4") }
        let model = SystemLanguageModel.default
        func repeated(_ unit: String, _ length: Int) -> String { var out = ""; while out.count < length { out += unit }; return String(out.prefix(length)) }
        // (name, text, covered by the estimate)
        let samples: [(String, String, Bool)] = [
            ("latin label", repeated("dev.example.service-with-a-long-label-", 1_000), true),
            ("latin prose", repeated("This service starts a helper process at login and keeps it alive. ", 1_000), true),
            ("digits", repeated("0123456789", 1_000), true),
            ("punctuation", repeated("-._/:;()[]{}=+", 1_000), true),
            ("path-like", repeated("gui/501/com.vendor.product.agent-", 1_000), true),
            ("hangul prose", repeated("이 서비스는 앱이 설치한 동기화 도우미로 보이며 최근 종료 코드가 78입니다. ", 1_000), true),
            ("hangul words with spaces", Flavor.hangulSpaced.text(1_000), true),
            ("kana", repeated("さーびすのどうきほじょぷろぐらむ", 1_000), true),
            ("hanzi", Flavor.cjk.text(1_000), true),
            ("emoji", repeated("🔧🚀📦🍎", 1_000), true),
            ("mixed with emoji", Flavor.mixed.text(1_000), true),
            ("spaces", String(repeating: " ", count: 1_000), true),
            ("accented latin", repeated("éàüñçøåß", 1_000), true),
            ("fullwidth", repeated("ＡＢＣ１２３", 1_000), true),
            ("hangul run together", Flavor.hangul.text(1_000), false),
            ("rare hangul", repeated("뷁쀍꿿쌰퉤뙗돐쏅", 1_000), false),
            ("rare hanzi", repeated("鬱驫龘靐齉爨籲", 1_000), false),
        ]
        for (name, text, covered) in samples {
            let real = try await model.tokenCount(for: text)
            let estimate = ChatTokenEstimate.tokens(text)
            log("FM tokens [\(name)]: \(real) counted for \(text.count) characters (\(String(format: "%.3f", Double(real) / Double(text.count))) each), estimated \(estimate) → \(estimate >= real ? "covered" : "BELOW the count")")
            if covered { XCTAssertGreaterThanOrEqual(estimate, real, "the estimate must not be below the count for ‘\(name)’") }
            else { XCTAssertLessThan(estimate, real, "‘\(name)’ is documented as not covered; if it is covered now, the documentation is out of date") }
        }
        // What the tools really answer: the banner's seven problems with the app's explanation of each kind (Korean sentences all through),
        // and the lookup of the two services of this suite. Both must come out whole under the token limit, and the estimate must hold.
        let issueTool = ChatDefinitionIssueLookup(definitionIssues)
        let typical: [(String, String)] = [("issue lookup, seven problems", issueTool.render(issueTool.search(kind: nil, query: nil), kind: nil, query: nil)),
                                           ("service lookup, two services", ChatServiceLookup(entries).render(ChatServiceLookup(entries).search("dev.example"), query: "dev.example"))]
        for (name, text) in typical {
            let real = try await model.tokenCount(for: text)
            let estimate = ChatTokenEstimate.tokens(text)
            log("FM tokens [\(name)]: \(real) counted for \(text.count) characters, estimated \(estimate) (limits \(ChatBudget.serviceToolOutputTokens) and \(ChatBudget.issueToolOutputTokens))")
            XCTAssertGreaterThanOrEqual(estimate, real, name)
            XCTAssertLessThanOrEqual(estimate, max(ChatBudget.serviceToolOutputTokens, ChatBudget.issueToolOutputTokens), "a typical answer is not cut by the token limit: \(name)")
        }
        // The fixed rules: their real size is what the instruction budget adds to.
        let rules = try await model.tokenCount(for: Instructions(ChatInstructionsBuilder.rules))
        log("FM fixed rules: \(rules) tokens counted (\(ChatInstructionsBuilder.rules.count) characters), estimated \(ChatTokenEstimate.tokens(ChatInstructionsBuilder.rules))")
        XCTAssertLessThanOrEqual(rules, 480, "the budgets assume the fixed rules take about 430 tokens")
    }

    /// What the long names, labels, file names and questions are made of. Tokens per character differ a lot between scripts, so the worst
    /// case is measured with each: Latin letters (about half a token per character), Hangul, Chinese characters, and a mix with emoji.
    enum Flavor: String, CaseIterable {
        /// Latin letters; Korean words with spaces (a name like "동기화 도우미 서비스"); and the three stress cases, which are not what names look
        /// like: Hangul run together without spaces, Chinese characters, a mix with emoji. The first two are the measured scope.
        case latin, hangulSpaced, hangul, cjk, mixed
        var inScope: Bool { self == .latin || self == .hangulSpaced }

        func text(_ length: Int, salt: Int = 0) -> String {
            let units: [String]
            switch self {
            case .latin: units = ["service-with-a-long-label-", "dev.example.", "helper-", "x9."]
            case .hangul, .hangulSpaced: units = ["동기화", "도우미", "서비스", "관리자", "설정값", "백업본", "작업기", "정의서", "수집기", "모니터"]
            case .cjk: units = ["同期化", "補助程", "服務器", "管理者", "設定値", "備份本", "作業機", "定義書", "收集器", "監視者"]
            case .mixed: units = ["🔧서비스", "同期", "a1-", "🚀도우미", "管理", "_x9", "📦"]
            }
            var out = ""
            var index = salt
            while out.count < length { out += units[index % units.count] + (self == .hangulSpaced ? " " : ""); index += 1 }
            return String(out.prefix(length))
        }
    }

    /// The worst case the app builds, measured by the framework: instructions at the cap (with the definition problems at their largest),
    /// a history at its budget, a question at its cap, both tools' definitions and the biggest answer of each lookup, and room for the
    /// longest answer. All of it must fit in the window, even if the model called both tools in one turn, and must leave a margin: the
    /// measured configurations below (each script × three selections) are what the margin is a statement about.
    func testRealWorstCaseStaysInsideTheWindow() async throws {
        guard #available(macOS 26.4, *) else { throw XCTSkip("tokenCount needs macOS 26.4") }
        for flavor in Flavor.allCases {
            let one = ChatSelection.Item(label: flavor.text(60, salt: 0), name: flavor.text(50, salt: 1), sourceKind: .unclassified, state: .failed, current: false,
                                         domain: "gui/501", server: flavor.text(30, salt: 2))
            let five = (0..<5).map { ChatSelection.Item(label: flavor.text(60, salt: $0), name: flavor.text(50, salt: $0 + 1), sourceKind: .unclassified, state: .failed, current: false,
                                                        domain: "gui/501", server: flavor.text(30, salt: $0 + 2)) }
            var facts = failedSync
            facts.label = one.label
            facts.evidence = flavor.text(300)
            facts.appName = flavor.text(60)
            // One long-named service selected (the detailed line), five of twelve selected (the list), and a server selected.
            let variants: [(String, ChatSelection, ExplainFacts?)] = [
                ("one service", ChatSelection(items: [one]), facts),
                ("five of twelve", ChatSelection(items: five, total: 12), nil),
                ("a server", ChatSelection(serverName: flavor.text(40)), nil),
            ]
            for (name, selection, selected) in variants {
                try await measureWorstCase(name: "\(flavor.rawValue) · \(name)", flavor: flavor, selected: facts, selection: selection, facts: selected)
            }
        }
    }

    /// The least room, in tokens, the worst case may leave when the model calls both tools in one turn.
    static let requiredHeadroom = 150

    func measureWorstCase(name: String, flavor: Flavor, selected: ExplainFacts, selection: ChatSelection, facts: ExplainFacts?) async throws {
        guard #available(macOS 26.4, *) else { throw XCTSkip("tokenCount needs macOS 26.4") }
        let model = SystemLanguageModel.default
        let items = (0..<60).map { AttentionCandidate(id: "local|gui/501/\(flavor.text(80, salt: $0))", label: flavor.text(80, salt: $0), displayName: flavor.text(40, salt: $0 + 3), state: .failed, termination: .signal(9), sourceKind: .unclassified) }
        let agents = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents").path
        let kinds = DefinitionIssue.Kind.allCases
        let problems = (0..<60).map { DefinitionIssue(kind: kinds[$0 % kinds.count], path: agents + "/" + flavor.text(90, salt: $0) + ".plist", serviceID: "gui/501/" + flavor.text(80, salt: $0 + 5)) }
        let remotes = [ChatDefinitionIssues.Remote(name: flavor.text(30), warnings: 99, empty: 99)]
        let definitionIssues = ChatDefinitionIssues(local: problems, remotes: remotes, unknownRemotes: 2)
        let snapshot = ChatBoardSnapshot(scopeName: flavor.text(60), serviceCount: 9_999, sourceCounts: [.launched: 4_000, .appInstalled: 3_000, .macOS: 2_900, .unclassified: 99],
                                         attention: AttentionSelector.select(items), definitionIssues: definitionIssues, selection: selection)
        let instructions = ChatInstructionsBuilder.instructions(board: snapshot, selected: facts)
        XCTAssertLessThanOrEqual(instructions.count, ChatInstructionsBuilder.maxCharacters)
        let budget = ChatBudget.historyCharacters(instructionsLength: instructions.count)
        let oneAnswer = flavor == .latin ? String(String(repeating: "이 서비스는 앱이 설치한 동기화 도우미로 보이며 최근 종료 코드가 78입니다. ", count: 20).prefix(ChatReply.maxCharacters)) : flavor.text(ChatReply.maxCharacters, salt: 4)
        // The question and the history are cut the way the app cuts them: the sanitizer (characters, then estimated tokens) and the trimmer.
        let typed = flavor == .latin ? String(repeating: "dev.example.sync 서비스가 뭐고 왜 실패했는지 알려 주세요. ", count: 20) : flavor.text(2_000, salt: 6)
        let oneQuestion = ChatInputSanitizer.clean(typed).text
        let turns = Array(repeating: ChatTurn(user: oneQuestion, assistant: oneAnswer), count: 6)
        let kept = ChatHistory.trim(turns, budget: budget, tokenBudget: ChatBudget.maxHistoryTokens).kept
        let lookupEntries = (0..<9).map { index -> ChatLookupEntry in
            var entryFacts = selected
            entryFacts.label = flavor.text(60, salt: index)
            entryFacts.evidence = flavor.text(300, salt: index)
            entryFacts.appName = flavor.text(60, salt: index + 1)
            return ChatLookupEntry(id: "x\(index)", label: flavor.text(60, salt: index), name: flavor.text(40, salt: index + 2), server: flavor.text(30, salt: index + 3), facts: entryFacts)
        }
        let ask = ChatRequest(instructions: instructions, history: kept, prompt: oneQuestion, lookup: ChatServiceLookup(lookupEntries), issueLookup: ChatDefinitionIssueLookup(definitionIssues))
        let tools = SystemChatModel.tools(for: ask)
        let transcript = SystemChatModel.transcriptEntries(for: ask, tools: tools)
        // The biggest answer the service lookup can give. It depends on how many services match: one gets its whole line, two or three of one
        // label on different servers get whole lines if they fit the limit and compact ones if not, and many matches are all compact.
        // Each shape is measured and the largest counts.
        func sameLabel(_ count: Int) -> [ChatLookupEntry] {
            (0..<count).map { index in
                var entryFacts = selected
                entryFacts.label = flavor.text(60)
                entryFacts.evidence = flavor.text(300, salt: index)
                entryFacts.appName = flavor.text(60, salt: index + 1)
                return ChatLookupEntry(id: "y\(index)", label: flavor.text(60), name: flavor.text(40, salt: index + 2), server: flavor.text(30, salt: index + 3), facts: entryFacts)
            }
        }
        func answer(_ entries: [ChatLookupEntry], server: String? = nil) -> String {
            let lookup = ChatServiceLookup(entries)
            let query = flavor.text(6)
            return lookup.render(lookup.search(query, server: server), query: query, server: server)
        }
        let shapes = [("many matches", answer(lookupEntries)), ("one match", answer(sameLabel(1))), ("two of one label", answer(sameLabel(2))), ("three of one label", answer(sameLabel(3)))]
        let toolText = try await shapes.asyncMax { try await model.tokenCount(for: $0.1) }.1
        let issueLookup = ChatDefinitionIssueLookup(definitionIssues)
        let issueText = issueLookup.render(issueLookup.search(kind: nil, query: nil), kind: nil, query: nil)

        let instructionTokens = try await model.tokenCount(for: Instructions(instructions))
        let toolTokens = try await model.tokenCount(for: tools)
        let historyTokens = try await model.tokenCount(for: transcript.dropFirst())
        let questionTokens = try await model.tokenCount(for: ask.prompt)
        let serviceOutputTokens = try await model.tokenCount(for: toolText)
        let issueOutputTokens = try await model.tokenCount(for: issueText)
        let answerTokens = SystemChatModel.options.maximumResponseTokens ?? 0
        let fixed = instructionTokens + toolTokens + historyTokens + questionTokens + answerTokens
        let oneTool = fixed + max(serviceOutputTokens, issueOutputTokens)
        let bothTools = fixed + serviceOutputTokens + issueOutputTokens
        log("FM worst case tokens [\(name)]: instructions=\(instructionTokens) (\(instructions.count) chars) tools=\(toolTokens) history=\(historyTokens) (\(kept.count) turns, budget \(budget) chars) question=\(questionTokens) serviceLookup=\(serviceOutputTokens) (\(toolText.count) chars) issueLookup=\(issueOutputTokens) (\(issueText.count) chars) answer≤\(answerTokens) → one tool=\(oneTool) both tools=\(bothTools) headroom=\(model.contextSize - bothTools) window=\(model.contextSize)")
        // The measured scope (Latin names, Korean names with spaces) must fit with a margin; the stress cases are only measured and reported:
        // they are the reason the pre-check and the error path exist, not something the budgets promise.
        guard flavor.inScope else { log("FM stress case [\(name)] is outside the measured scope: both tools = \(bothTools) of \(model.contextSize)"); return }
        XCTAssertLessThan(oneTool, model.contextSize, "everything the app can send plus the longest answer fits in the window [\(name)]")
        XCTAssertLessThan(bothTools, model.contextSize, "even when the model calls both lookups in one turn [\(name)]")
        XCTAssertGreaterThanOrEqual(model.contextSize - bothTools, Self.requiredHeadroom, "a margin of at least \(Self.requiredHeadroom) tokens with both tools [\(name)]")
        XCTAssertLessThanOrEqual(serviceOutputTokens + issueOutputTokens, SystemChatModel.toolOutputReserveTokens, "the reserve holds both lookups' largest answers at once [\(name)]")

        // The check the app makes before asking: the worst case passes it, and the same conversation with three times the history is
        // refused as too long (the controller then keeps half the history, as ChatControllerTests shows).
        try await SystemChatModel.checkFits(transcript, prompt: ask.prompt)
        let bloated = ChatRequest(instructions: instructions, history: kept + kept + kept + kept, prompt: ask.prompt, lookup: ask.lookup, issueLookup: ask.issueLookup)
        do {
            try await SystemChatModel.checkFits(SystemChatModel.transcriptEntries(for: bloated, tools: tools), prompt: ask.prompt)
            XCTFail("four times the history must not fit [\(name)]")
        } catch let failure as ExplainFailure {
            XCTAssertEqual(failure, .contextTooLong)
        }
    }

    func testRealOversizedHistoryMapsToAPlainFailure() async throws {
        let huge = Array(repeating: ChatTurn(user: String(repeating: "서비스 사실 문장입니다. ", count: 300), assistant: String(repeating: "서비스 답변 문장입니다. ", count: 300)), count: 20)
        do {
            _ = try await collect(request("질문", history: huge))
            XCTFail("a history far over the window must not succeed")
        } catch let failure as ExplainFailure {
            log("FM oversized history →", failure)
            XCTAssertEqual(failure, .contextTooLong)
        } catch {
            XCTFail("the framework error must be mapped, got \(type(of: error)): \(error)")
        }
    }

    func testRealCancellationStopsTheStreamAndANewQuestionWorks() async throws {
        let ask = request("dev.example.sync 서비스에 대해 자세히 설명해 줘.")
        let task = Task { () -> Int in
            var seen = 0
            for try await _ in SystemChatModel().reply(to: ask) { seen += 1; if seen == 1 { break } }
            return seen
        }
        let seen = try await task.value
        XCTAssertEqual(seen, 1)
        let again = try await collect(request("주의가 필요한 서비스는 몇 개야?"))
        log("FM after cancel:", ChatReply.compose(again.text).text)
        XCTAssertFalse(again.text.isEmpty)
    }
}

private extension Array {
    /// The element with the largest value of an async measure.
    func asyncMax(_ measure: (Element) async throws -> Int) async rethrows -> Element {
        var best = self[0], bestValue = try await measure(self[0])
        for element in dropFirst() {
            let value = try await measure(element)
            if value > bestValue { best = element; bestValue = value }
        }
        return best
    }
}
