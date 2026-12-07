import XCTest
@testable import LaunchBoardCore

/// The token budgets of the chat: what a text is estimated to take of the 4,096-token window whatever it is written in, and the places that
/// use the estimate (the instructions, the history, the question, the tools' answers). The weights come from `tokenCount` measurements
/// (the opt-in `testRealTokenEstimateIsNotBelowTheCountForTheTextsTheAppBuilds`), so these tests pin the behaviour, not the model.
/// Names and paths are invented. No model is called.
final class ChatTokenBudgetTests: XCTestCase {
    let home = "/Users/example"

    func repeated(_ unit: String, _ length: Int) -> String {
        var out = ""
        while out.count < length { out += unit }
        return String(out.prefix(length))
    }

    // MARK: The estimate

    func testEachScriptHasItsOwnWeightAndEveryTextCarriesTheStartMarker() {
        let overhead = ChatTokenEstimate.overhead
        XCTAssertEqual(ChatTokenEstimate.tokens(""), overhead)
        XCTAssertEqual(ChatTokenEstimate.tokens(repeated("0123456789", 100)) - overhead, 100, "a digit is a token")
        XCTAssertEqual(ChatTokenEstimate.tokens(repeated("a", 100)) - overhead, 45, "Latin letters cost under half a token")
        XCTAssertEqual(ChatTokenEstimate.tokens(repeated("가", 100)) - overhead, 75, "Hangul syllables less than one")
        XCTAssertEqual(ChatTokenEstimate.tokens(repeated("同", 100)) - overhead, 100, "Chinese characters, kana and accented letters one each")
        XCTAssertEqual(ChatTokenEstimate.tokens(repeated("🔧", 10)) - overhead, 20, "beyond the BMP two each")
        XCTAssertEqual(ChatTokenEstimate.tokens(repeated(" ", 100)) - overhead, 30, "a space is nearly free")
    }

    func testTheSameNumberOfCharactersCostsVeryDifferentlyByScript() {
        let latin = ChatTokenEstimate.tokens(repeated("dev.example.service-", 1_000))
        let hangul = ChatTokenEstimate.tokens(repeated("동기화 도우미 ", 1_000))
        let chinese = ChatTokenEstimate.tokens(repeated("同期化補助程", 1_000))
        XCTAssertLessThan(latin, hangul)
        XCTAssertLessThan(hangul, chinese)
        XCTAssertGreaterThan(chinese, 2 * latin, "1,000 characters of Chinese take more than twice what 1,000 of Latin take")
    }

    func testACapStaysWithinItsLimitMarksTheCutAndLeavesAShortTextAlone() {
        let text = repeated("서비스 관리자 ", 2_000)
        for limit in [10, 100, 280, 700] {
            let capped = ChatTokenEstimate.cap(text, tokens: limit)
            XCTAssertTrue(capped.cut)
            XCTAssertLessThanOrEqual(ChatTokenEstimate.tokens(capped.text), limit, "limit \(limit)")
            XCTAssertTrue(capped.text.hasSuffix("…"))
        }
        let short = ChatTokenEstimate.cap("짧은 글", tokens: 700)
        XCTAssertEqual(short.text, "짧은 글")
        XCTAssertFalse(short.cut)
        XCTAssertLessThanOrEqual(ChatTokenEstimate.tokens(ChatTokenEstimate.cap("가", tokens: 0).text), 3, "a zero limit leaves next to nothing and does not trap")
    }

    func testACapNeverSplitsACharacter() {
        let flags = String(repeating: "👨‍👩‍👧‍👦", count: 200)
        let capped = ChatTokenEstimate.cap(flags, tokens: 50).text
        XCTAssertTrue(capped.hasSuffix("…"))
        XCTAssertEqual(capped.dropLast().unicodeScalars.filter { $0.value == 0x1F468 }.count, capped.dropLast().unicodeScalars.filter { $0.value == 0x1F466 }.count,
                       "a family is kept whole or not at all")
    }

    // MARK: The question

    func testAQuestionIsCutToItsTokenLimitAfterTheCharacterLimit() {
        let chinese = ChatInputSanitizer.clean(repeated("同期化補助程", 500), home: home)
        XCTAssertLessThanOrEqual(ChatTokenEstimate.tokens(chinese.text), ChatBudget.questionTokens)
        XCTAssertTrue(chinese.truncated, "the person is told it was cut")
        XCTAssertLessThan(chinese.text.count, 500)
        let latin = ChatInputSanitizer.clean("dev.example.sync 서비스가 뭐고 왜 실패했는지 알려 주세요.", home: home)
        XCTAssertFalse(latin.truncated, "an ordinary question is not touched")
        XCTAssertEqual(latin.text, "dev.example.sync 서비스가 뭐고 왜 실패했는지 알려 주세요.")
    }

    /// The longest question the box takes is 500 characters, and a question of ordinary Korean sentences of that length is not cut by the
    /// token limit: it was, at 280.
    func testAQuestionOfFiveHundredKoreanCharactersIsSentWhole() {
        let sentence = "서비스가 왜 실패했는지, 최근에 어떤 종료 코드로 끝났는지 알려 주세요. "
        let typed = String(repeated(sentence, 520).prefix(500))
        XCTAssertEqual(typed.count, 500)
        let question = ChatInputSanitizer.clean(typed, home: home)
        XCTAssertEqual(question.text, typed.trimmingCharacters(in: .whitespaces), "the whole question reaches the model")
        XCTAssertFalse(question.truncated, "and the person is not told it was cut")
        XCTAssertLessThanOrEqual(ChatTokenEstimate.tokens(question.text), ChatBudget.questionTokens)
        XCTAssertGreaterThan(ChatTokenEstimate.tokens(question.text), 300, "this is a question of the size the old limit of 280 cut")
    }

    func testAQuestionOfFiveHundredLatinCharactersAndOfMixedKoreanAndLatinIsSentWhole() {
        for unit in ["Why did dev.example.sync fail, and what was its last exit code? ", "dev.example.sync 서비스가 왜 실패했고 포트 8080은 누가 쓰는지 알려 주세요. "] {
            let typed = String(repeated(unit, 520).prefix(500))
            let question = ChatInputSanitizer.clean(typed, home: home)
            XCTAssertFalse(question.truncated, String(unit.prefix(12)))
            XCTAssertEqual(question.text, typed.trimmingCharacters(in: .whitespaces))
        }
    }

    func testAQuestionPastTheCharacterLimitIsStillCutByCharactersFirst() {
        let question = ChatInputSanitizer.clean(repeated("서비스가 왜 실패했는지 알려 주세요. ", 900), home: home)
        XCTAssertLessThanOrEqual(question.text.count, ChatInputSanitizer.maxCharacters)
        XCTAssertTrue(question.truncated)
    }

    // MARK: The history

    func testTheHistoryIsTrimmedByTokensWhenTheCharactersFitButTheWindowDoesNot() {
        // 4 turns of 450 Chinese characters: 1,800 characters (inside a 2,400-character budget), 1,800 estimated tokens.
        let turns = (0..<4).map { _ in ChatTurn(user: repeated("同", 150), assistant: repeated("期", 300)) }
        XCTAssertEqual(ChatHistory.trim(turns, budget: 2_400).kept.count, 4, "by characters alone all four fit")
        let byTokens = ChatHistory.trim(turns, budget: 2_400, tokenBudget: ChatBudget.maxHistoryTokens)
        XCTAssertLessThan(byTokens.kept.count, 4)
        XCTAssertLessThanOrEqual(byTokens.kept.reduce(0) { $0 + $1.tokens }, ChatBudget.maxHistoryTokens)
        XCTAssertEqual(byTokens.dropped, 4 - byTokens.kept.count)
    }

    func testTheTokenBudgetLeavesOrdinaryKoreanTurnsAlone() {
        let turn = ChatTurn(user: "dev.example.sync 서비스가 뭐고 왜 실패했는지 알려 주세요.", assistant: "이 서비스는 앱이 설치한 동기화 도우미로 보이며 최근 종료 코드가 78입니다. 건강 상태는 확인되지 않았습니다.")
        let kept = ChatHistory.trim([turn, turn, turn], budget: ChatBudget.maxHistoryCharacters, tokenBudget: ChatBudget.maxHistoryTokens)
        XCTAssertEqual(kept.kept.count, 3)
        XCTAssertEqual(kept.dropped, 0)
    }

    func testOneFullTurnFitsTheHistoryTokenBudget() {
        // The turn the character budget always makes room for: the longest question (cut to its token limit) and the longest answer the
        // model can give (420 tokens: about 740 Korean characters).
        let question = ChatInputSanitizer.clean(repeated("서비스가 왜 실패했는지 알려 주세요 ", 100), home: home).text
        let answer = repeated("이 서비스는 앱이 설치한 동기화 도우미로 보입니다 ", 740)
        let kept = ChatHistory.trim([ChatTurn(user: question, assistant: answer)], budget: ChatBudget.maxHistoryCharacters, tokenBudget: ChatBudget.maxHistoryTokens)
        XCTAssertEqual(kept.kept.count, 1, "a full Korean turn is kept")
    }

    // MARK: The instructions

    func attention(_ count: Int, labels: (Int) -> String) -> AttentionSelection {
        AttentionSelector.select((0..<count).map { index in
            AttentionCandidate(id: "local|gui/501/\(labels(index))", label: labels(index), displayName: nil, state: .failed, termination: .exitCode(78), sourceKind: .appInstalled)
        })
    }

    func issues(_ count: Int, name: (Int) -> String) -> ChatDefinitionIssues {
        let agents = home + "/Library/LaunchAgents"
        return ChatDefinitionIssues(local: (0..<count).map { DefinitionIssue(kind: .duplicateLabel, path: agents + "/" + name($0) + ".plist", serviceID: "gui/501/" + name($0)) })
    }

    /// Whatever the names are written in, the facts after the fixed rules stay within the token budget, and what must survive does.
    func testTheFactsOfTheInstructionsStayInsideTheTokenBudgetForEveryScript() {
        let units: [(String, String)] = [("latin", "service-with-a-long-label-"), ("hangul with spaces", "동기화 도우미 서비스 "), ("chinese", "同期化補助程服務器"),
                                         ("mixed with emoji", "🔧서비스同期a1-🚀도우미"), ("digits", "0123456789")]
        for (name, unit) in units {
            let label = { (index: Int) in String(self.repeated(unit, 80 + index).prefix(80)) }
            let board = ChatBoardSnapshot(scopeName: repeated(unit, 60), serviceCount: 9_999, sourceCounts: [.launched: 4_000, .appInstalled: 3_000, .macOS: 2_900, .unclassified: 99],
                                          attention: attention(60, labels: label), definitionIssues: issues(60, name: label),
                                          selection: ChatSelection(items: (0..<5).map { ChatSelection.Item(label: label($0), name: repeated(unit, 50), sourceKind: .launched, state: .failed, domain: "gui/501", server: repeated(unit, 30)) }, total: 12))
            let text = ChatInstructionsBuilder.instructions(board: board, selected: nil, home: home)
            XCTAssertLessThanOrEqual(text.count, ChatInstructionsBuilder.maxCharacters, name)
            XCTAssertLessThanOrEqual(ChatInstructionsBuilder.variableTokens(text), ChatBudget.instructionVariableTokens, "\(name): the facts take no more than their token budget")
            XCTAssertTrue(text.hasPrefix(ChatInstructionsBuilder.rules), "\(name): the fixed rules stay whole")
            XCTAssertTrue(text.contains("정의 확인 필요 60개"), "\(name): the counts of definition problems survive")
            XCTAssertTrue(text.contains("직접 띄움 4000"), "\(name): the four source counts survive")
        }
    }

    func testAnOrdinaryBoardIsNotTouchedByTheTokenBudget() {
        let board = ChatBoardSnapshot(scopeName: "이 Mac", serviceCount: 120, sourceCounts: [.launched: 40, .appInstalled: 30, .macOS: 45, .unclassified: 5],
                                      attention: attention(6, labels: { "dev.example.fail\($0)" }), definitionIssues: issues(3, name: { "dev.example.dup\($0)" }),
                                      selection: ChatSelection(items: (0..<3).map { ChatSelection.Item(label: "dev.example.pick\($0)", name: "Pick \($0)", sourceKind: .launched, state: .running, domain: "gui/501", server: "이 Mac") }))
        let text = ChatInstructionsBuilder.instructions(board: board, selected: nil, home: home)
        XCTAssertTrue(text.contains("dev.example.fail5"), "all six attention items are listed")
        XCTAssertTrue(text.contains("dev.example.pick2"), "all three selected services are listed")
        XCTAssertFalse(text.contains("외 "), "nothing was left out")
        XCTAssertLessThanOrEqual(ChatInstructionsBuilder.variableTokens(text), ChatBudget.instructionVariableTokens)
    }

    // MARK: The tools' answers

    func testTheServiceLookupAnswerStaysInsideItsTokenLimitAndSaysHowManyItShows() {
        for unit in ["동기화 도우미 서비스 ", "同期化補助程服務器", "service-with-a-long-label-"] {
            let entries = (0..<9).map { index -> ChatLookupEntry in
                var facts = ExplainFacts(label: repeated(unit, 60), domain: "gui/501", sourceKind: .appInstalled, evidence: repeated(unit, 300), appName: repeated(unit, 60), state: .failed,
                                         termination: .exitCode(78), hasPID: false)
                facts.label = repeated(unit, 60 + index)
                return ChatLookupEntry(id: "x\(index)", label: repeated(unit, 60 + index), name: repeated(unit, 40), server: repeated(unit, 30), facts: facts)
            }
            let lookup = ChatServiceLookup(entries)
            let query = String(repeated(unit, 6).prefix(6))
            let result = lookup.search(query, home: home)
            let text = lookup.render(result, query: query, home: home)
            XCTAssertLessThanOrEqual(ChatTokenEstimate.tokens(text), ChatBudget.serviceToolOutputTokens, "\(unit.prefix(4)): \(ChatTokenEstimate.tokens(text))")
            XCTAssertLessThanOrEqual(text.count, ChatServiceLookup.maxOutputCharacters)
            let shown = text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }.count
            XCTAssertGreaterThanOrEqual(shown, 1, "at least one service is always shown")
            if result.total > shown { XCTAssertTrue(text.contains("일치 \(result.total)개 중 \(shown)개만 표시"), "the header says how many are shown: \(text.prefix(90))") }
            XCTAssertTrue(text.contains("건강 상태는 확인되지 않았습니다"), "the closing line survives the cut")
        }
    }

    /// Three services of one label on three servers must all be in the answer: it is how the model tells them apart. When their full lines
    /// do not fit the token limit the lines are made compact (no evidence, signature or start condition) before any match is dropped.
    func testSeveralMatchesOfOneLabelAreKeptWholeInCompactLinesWhenTheirFullLinesDoNotFit() {
        func entry(_ server: String) -> ChatLookupEntry {
            let facts = ExplainFacts(label: "dev.example.atlas", domain: "gui/501", sourceKind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있고 서드파티 개발자 서명입니다.",
                                     appName: "Sync Studio", signature: .thirdParty, state: .failed, termination: .exitCode(78), hasPID: false,
                                     definition: ExplainDefinitionSummary(runAtLoad: true, keepAlive: .conditional(["SuccessfulExit"])))
            return ChatLookupEntry(id: server, label: "dev.example.atlas", name: "Atlas API", server: server, facts: facts)
        }
        let one = ChatServiceLookup([entry("Studio")])
        let single = one.render(one.search("atlas"), query: "atlas")
        XCTAssertTrue(single.contains("근거"), "one match keeps all its facts")
        XCTAssertTrue(single.contains("서명"))

        let three = ChatServiceLookup([entry("이 Mac"), entry("Studio (ID 1a2b3c4d)"), entry("Studio (ID 5e6f7a8b)")])
        let text = three.render(three.search("atlas"), query: "atlas")
        let lines = text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(lines.count, 3, "all three are in the answer")
        XCTAssertTrue(text.contains("일치 3개."), "and the header does not say some were left out: \(text.prefix(40))")
        for server in ["서버 이 Mac", "서버 Studio (ID 1a2b3c4d)", "서버 Studio (ID 5e6f7a8b)"] { XCTAssertTrue(text.contains(server), server) }
        XCTAssertTrue(lines.allSatisfy { $0.contains("도메인 gui/501") && $0.contains("상태") }, "each line keeps what tells the services apart and their state")
        XCTAssertFalse(text.contains("근거"), "the long fields are what was left out")
        XCTAssertLessThanOrEqual(ChatTokenEstimate.tokens(text), ChatBudget.serviceToolOutputTokens)
    }

    func testTheDefinitionProblemAnswerStaysInsideItsTokenLimit() {
        for unit in ["동기화도우미서비스", "同期化補助程服務器", "service-with-a-long-label-"] {
            let tool = ChatDefinitionIssueLookup(issues(60, name: { String(repeated(unit, 90 + $0).prefix(90)) }))
            let text = tool.render(tool.search(kind: nil, query: nil, home: home), kind: nil, query: nil, home: home)
            XCTAssertLessThanOrEqual(ChatTokenEstimate.tokens(text), ChatBudget.issueToolOutputTokens, "\(unit.prefix(4)): \(ChatTokenEstimate.tokens(text))")
            XCTAssertLessThanOrEqual(text.count, ChatDefinitionIssueLookup.maxOutputCharacters)
            XCTAssertTrue(text.contains("정의 확인 필요 60개"), "the counts stay")
        }
    }

    func testTheTwoAnswersTogetherStayWithinTheReserveTheRequestCheckSetsAside() {
        XCTAssertLessThanOrEqual(ChatBudget.serviceToolOutputTokens + ChatBudget.issueToolOutputTokens, 1_060, "the reserve of SystemChatModel.toolOutputReserveTokens")
    }
}
