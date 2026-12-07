import XCTest
@testable import LaunchBoardCore

/// Pure logic of the Apple Intelligence chat: what a person types, the instructions built from board facts, the history that is cut to
/// fit the 4k window, the service lookup behind the model's tool, and the check on what the model answers.
/// Every name, path and token here is invented. No model is called.
final class ChatCoreTests: XCTestCase {
    let home = "/Users/example"

    func facts(label: String = "dev.example.sync", kind: ServiceSourceKind = .appInstalled, state: RunState = .failed, termination: Termination? = .exitCode(78),
               evidence: String = "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: String? = "Sync Studio", current: Bool = true) -> ExplainFacts {
        ExplainFacts(label: label, domain: "gui/501", sourceKind: kind, evidence: evidence, appName: appName, signature: .thirdParty, state: state,
                     termination: termination, hasPID: state == .running, scheduled: false, current: current, tcpPorts: [8080])
    }

    func attention(_ count: Int, labelLength: Int = 20) -> AttentionSelection {
        AttentionSelector.select((0..<count).map { index in
            let label = String("dev.example.fail\(index).".padding(toLength: labelLength, withPad: "x", startingAt: 0))
            return AttentionCandidate(id: "local|gui/501/\(label)", label: label, state: .failed, termination: .exitCode(78), sourceKind: .appInstalled)
        })
    }

    func board(total: Int = 120, attentionCount: Int = 3, labelLength: Int = 20, scope: String = "전체 서버") -> ChatBoardSnapshot {
        ChatBoardSnapshot(scopeName: scope, serviceCount: total,
                          sourceCounts: [.launched: 40, .appInstalled: 30, .macOS: 45, .unclassified: 5], attention: attention(attentionCount, labelLength: labelLength))
    }

    // MARK: Input

    func testInputKeepsLineBreaksAndRedactsEnvironmentValuesAndHomePath() {
        let input = ChatInputSanitizer.clean("이 서비스 뭐야?\n  API_KEY=hunter2   /Users/example/Library/run.sh  ", home: home)
        XCTAssertEqual(input.text, "이 서비스 뭐야?\n[비밀값 생략] ~/Library/run.sh")
        XCTAssertTrue(input.changed)
        XCTAssertFalse(input.text.contains("hunter2"))
    }

    func testInputThatOnlyHadExtraSpacesIsNotMarkedChanged() {
        let input = ChatInputSanitizer.clean("  주의가 필요한 서비스가   뭐야?  ", home: home)
        XCTAssertEqual(input.text, "주의가 필요한 서비스가 뭐야?")
        XCTAssertFalse(input.changed)
        XCTAssertFalse(input.truncated)
    }

    func testInputCollapsesBlankLinesAndIsEmptyWhenBlank() {
        XCTAssertEqual(ChatInputSanitizer.clean("가\n\n\n\n나", home: home).text, "가\n\n나")
        XCTAssertTrue(ChatInputSanitizer.clean(" \n \t \n", home: home).text.isEmpty)
        XCTAssertEqual(ChatInputSanitizer.clean("가\u{0}나", home: home).text, "가 나")
    }

    func testInputIsCappedAndSaysSo() {
        let input = ChatInputSanitizer.clean(String(repeating: "가", count: 900), home: home)
        XCTAssertLessThanOrEqual(input.text.count, ChatInputSanitizer.maxCharacters)
        XCTAssertTrue(input.text.hasSuffix("…"))
        XCTAssertTrue(input.truncated)
        let lines = ChatInputSanitizer.clean((0..<40).map { "질문 줄 번호 \($0) 입니다" }.joined(separator: "\n"), home: home)
        XCTAssertLessThanOrEqual(lines.text.count, ChatInputSanitizer.maxCharacters)
        XCTAssertTrue(lines.truncated)
    }

    // MARK: Output

    func testReplySoftensHealthAndRemovalClaimsPerLineAndKeepsLineBreaks() {
        let reply = ChatReply.compose("이 서비스는 정상적으로 작동합니다. 로그를 확인해 보세요.\n- 지워도 됩니다\n- 둘째 줄", home: home)
        XCTAssertEqual(reply.text, ExplainOutputGuard.healthReplacement + " 로그를 확인해 보세요.\n- " + ExplainOutputGuard.removalReplacement + "\n- 둘째 줄")
        XCTAssertTrue(reply.rewritten)
        XCTAssertEqual(reply.language, .korean)
    }

    func testReplyKeepsANegatedClaimBecauseItSaysTheOpposite() {
        let reply = ChatReply.compose("이 서비스는 정상적으로 작동하지 않습니다.", home: home)
        XCTAssertEqual(reply.text, "이 서비스는 정상적으로 작동하지 않습니다.")
        XCTAssertFalse(reply.rewritten)
    }

    func testReplyJudgesTheLanguageBeforeAnyReplacement() {
        XCTAssertEqual(ChatReply.compose("This service is running and everything looks fine to me.", home: home).language, .notKorean)
        XCTAssertEqual(ChatReply.compose("", home: home).language, .undecided)
    }

    func testReplyRedactsPathsAndSecretsTheModelEchoes() {
        let reply = ChatReply.compose("실행 파일은 /Users/example/bin/run 이고 API_KEY=hunter2 로 설정돼 있습니다.", home: home)
        XCTAssertFalse(reply.text.contains("/Users/"))
        XCTAssertFalse(reply.text.contains("hunter2"))
        XCTAssertTrue(reply.text.contains("~/bin/run"))
    }

    func testReplyPutsTheLabelWhereTheModelEchoedAnInternalCode() {
        let codes = ["S1": "dev.example.fail0", "S2": "dev.example.fail1"]
        func compose(_ text: String) -> String { ChatReply.compose(text, codes: codes, home: home).text }
        XCTAssertEqual(compose("S1 dev.example.fail0 서비스는 실패했습니다."), "dev.example.fail0 서비스는 실패했습니다.", "a code that heads its own label is just dropped")
        XCTAssertEqual(compose("먼저 S2 서비스를 보세요."), "먼저 dev.example.fail1 서비스를 보세요.")
        XCTAssertEqual(compose("S1, S2를 보세요."), "dev.example.fail0, dev.example.fail1를 보세요.")
        XCTAssertEqual(compose("(S2)가 실패했습니다."), "(dev.example.fail1)가 실패했습니다.")
        XCTAssertEqual(compose("S99 서비스는 알 수 없습니다."), "서비스는 알 수 없습니다.", "a code the list never had is dropped")
        XCTAssertEqual(compose("OS11과 S1A와 AS1은 코드가 아닙니다."), "OS11과 S1A와 AS1은 코드가 아닙니다.", "only a whole token S plus digits is a code")
        XCTAssertEqual(ChatReply.compose("AWS S3 버킷이 있습니다.", codes: [:], home: home).text, "AWS S3 버킷이 있습니다.", "with no list there are no codes to hide")
    }

    func testAProductNameThatLooksLikeACodeIsLeftAlone() {
        let codes = ["S1": "dev.example.fail0", "S3": "dev.example.fail2"]
        func compose(_ text: String) -> String { ChatReply.compose(text, codes: codes, home: home).text }
        for plain in ["AWS S3 버킷을 쓰는 서비스입니다.", "Amazon S3에 올립니다.", "S3 bucket 설정을 확인하세요.", "S3 Glacier 같은 이름입니다.", "aws s3 sync 를 씁니다."] {
            XCTAssertEqual(compose(plain), plain, "‘\(plain)’ names a product, not a listed service")
        }
        XCTAssertEqual(compose("먼저 S3 서비스를 보세요."), "먼저 dev.example.fail2 서비스를 보세요.", "a code in a Korean sentence is still replaced")
        XCTAssertEqual(compose("S3, S1을 보세요."), "dev.example.fail2, dev.example.fail0을 보세요.")
        XCTAssertEqual(compose("1. S1 dev.example.fail0 실패"), "1. dev.example.fail0 실패", "a code in front of its own label is dropped")
        XCTAssertEqual(compose("S3 fail2 서비스"), "dev.example.fail2 fail2 서비스", "a shortened label after the code still counts as the code's own")
    }

    func testReplyIsCappedAndAStreamedFragmentIsStillComposed() {
        let long = ChatReply.compose(String(repeating: "문장입니다. ", count: 400), home: home)
        XCTAssertLessThanOrEqual(long.text.count, ChatReply.maxCharacters)
        XCTAssertTrue(long.text.hasSuffix("…"))
        XCTAssertEqual(ChatReply.compose("이 서비스는", home: home).text, "이 서비스는")
    }

    // MARK: History

    func turns(_ sizes: [Int]) -> [ChatTurn] {
        sizes.enumerated().map { ChatTurn(user: "\($0.offset)" + String(repeating: "가", count: $0.element / 2 - 1), assistant: String(repeating: "나", count: $0.element / 2)) }
    }

    func testTrimKeepsEverythingThatFits() {
        let result = ChatHistory.trim(turns([100, 100]), budget: 200)
        XCTAssertEqual(result.kept.count, 2)
        XCTAssertEqual(result.dropped, 0)
    }

    func testTrimDropsTheOldestWholeTurnsFirstAndKeepsOrder() {
        let all = turns([100, 100, 100, 100])
        let result = ChatHistory.trim(all, budget: 250)
        XCTAssertEqual(result.kept, Array(all.suffix(2)))
        XCTAssertEqual(result.dropped, 2)
    }

    func testTrimNeverKeepsATurnThatAloneIsOverBudget() {
        let result = ChatHistory.trim(turns([400]), budget: 100)
        XCTAssertTrue(result.kept.isEmpty)
        XCTAssertEqual(result.dropped, 1)
    }

    func testHistoryBudgetShrinksWithTheInstructionsButNeverBelowOneFullTurn() {
        let small = ChatBudget.historyCharacters(instructionsLength: 600)
        let large = ChatBudget.historyCharacters(instructionsLength: ChatInstructionsBuilder.maxCharacters)
        XCTAssertGreaterThan(small, large)
        let oneFullTurn = ChatInputSanitizer.maxCharacters + ChatReply.maxCharacters
        XCTAssertGreaterThanOrEqual(large, oneFullTurn, "the newest turn must always fit, so a follow-up question keeps its context")
        XCTAssertLessThanOrEqual(small, ChatBudget.maxHistoryCharacters)
    }

    // MARK: Instructions

    func testInstructionsCarryTheRulesAndTheBoardFacts() {
        let text = ChatInstructionsBuilder.instructions(board: board(), selected: facts(), home: home)
        for rule in ["한국어", "단정", "모른다", "Mac 밖", "서비스 조회 도구"] { XCTAssertTrue(text.contains(rule), "rule ‘\(rule)’ missing") }
        XCTAssertTrue(text.contains("전체 서버"))
        XCTAssertTrue(text.contains("120"))
        for (kind, count) in [(ServiceSourceKind.launched, 40), (.appInstalled, 30), (.macOS, 45), (.unclassified, 5)] {
            XCTAssertTrue(text.contains("\(kind.title) \(count)"), "\(kind.title) \(count) missing")
        }
        XCTAssertTrue(text.contains("S1"))
        XCTAssertTrue(text.contains("dev.example.fail0"))
        XCTAssertTrue(text.contains("dev.example.sync"), "the selected service's facts are in")
        XCTAssertTrue(text.contains("종료 코드 78"))
        XCTAssertTrue(text.contains("건강 상태는 확인되지 않았"))
    }

    func testInstructionsSendBoardQuestionsToTheFactsAndKeepCodesOutOfTheAnswer() {
        let text = ChatInstructionsBuilder.instructions(board: board(), selected: nil, home: home)
        XCTAssertTrue(text.contains("도구 없이 바로"), "counts and the attention list are answered from the facts; a model with a tool otherwise says ‘none’")
        XCTAssertTrue(text.contains("번호 표시"), "the S1 codes are handles, not words for the reader")
    }

    func testInstructionsLeaveOutTheSelectionClauseWhenNothingIsSelectedAndSayWhenNothingNeedsAttention() {
        let text = ChatInstructionsBuilder.instructions(board: board(attentionCount: 0), selected: nil, home: home)
        XCTAssertFalse(text.contains("현재 선택한 서비스:"), "nothing selected: no selection clause at all (a line saying so was echoed as an opening of unrelated answers)")
        XCTAssertTrue(text.contains("주의가 필요한 서비스 없음"))
        XCTAssertFalse(text.contains("  S1 "), "no list line when nothing needs attention")
    }

    func testInstructionsNeverExceedTheLimitEvenForTheWorstCase() {
        let long = String(repeating: "아주 긴 근거 문장입니다. ", count: 30)
        let selected = facts(label: "dev.example." + String(repeating: "very-long-label-", count: 6), evidence: long, appName: String(repeating: "앱이름", count: 40))
        let text = ChatInstructionsBuilder.instructions(board: board(total: 99_999, attentionCount: 60, labelLength: 80, scope: String(repeating: "서버이름", count: 30)), selected: selected, home: home)
        XCTAssertLessThanOrEqual(text.count, ChatInstructionsBuilder.maxCharacters)
        XCTAssertEqual(ChatInstructionsBuilder.maxCharacters, 1_800)
        XCTAssertTrue(text.contains("99999") || text.contains("99,999") || text.contains("99_999"), "the total survives the squeeze")
        XCTAssertTrue(text.contains("한국어"), "the rules survive the squeeze")
        XCTAssertTrue(text.contains("직접 띄움"), "the four source counts survive the squeeze")
    }

    func testAttentionItemsAreDroppedFromTheEndFirstAndTheCutIsStated() {
        let text = ChatInstructionsBuilder.instructions(board: board(attentionCount: 60, labelLength: 80), selected: facts(), home: home)
        XCTAssertTrue(text.contains("  S1 "))
        XCTAssertFalse(text.contains("  S21 "), "never more than 20 codes")
        let kept = (1...20).filter { text.contains("  S\($0) ") }.count
        XCTAssertGreaterThan(kept, 0)
        if kept < 20 { XCTAssertTrue(text.contains("상위 \(kept)개만"), "says how many of the list are shown") }
        XCTAssertTrue(text.contains("60"), "the real count of services needing attention is still there")
    }

    func testInstructionsRedactHomePathsAndSecretsInLabelsAndEvidence() {
        let selected = facts(label: "dev.example.sync", evidence: "정의: /Users/example/Library/x.plist API_KEY=hunter2")
        let text = ChatInstructionsBuilder.instructions(board: board(), selected: selected, home: home)
        XCTAssertFalse(text.contains("/Users/"))
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertFalse(text.contains("API_KEY"))
    }

    func testAStaleSelectedServiceIsMarkedAsAnOldObservation() {
        let text = ChatInstructionsBuilder.instructions(board: board(), selected: facts(current: false), home: home)
        XCTAssertTrue(text.contains("지난 관측"))
    }

    // MARK: Lookup

    func entry(_ label: String, name: String? = nil, server: String = "이 Mac", kind: ServiceSourceKind = .launched, appName: String? = nil, state: RunState = .running,
               current: Bool = true) -> ChatLookupEntry {
        ChatLookupEntry(id: "local|gui/501/\(label)", label: label, name: name ?? label, server: server,
                        facts: facts(label: label, kind: kind, state: state, termination: nil, appName: appName, current: current))
    }

    func testLookupMatchesLabelAndNamePartsIgnoringCaseAndRanksTheClosestFirst() {
        let lookup = ChatServiceLookup([entry("dev.example.sync.helper"), entry("dev.example.sync"), entry("dev.other.backup", name: "Nightly Sync Backup"), entry("dev.example.printer")])
        let result = lookup.search("SYNC")
        XCTAssertEqual(result.matches.map(\.label), ["dev.example.sync", "dev.example.sync.helper", "dev.other.backup"])
        XCTAssertEqual(result.total, 3)
        XCTAssertEqual(lookup.search("dev.example.sync").matches.first?.label, "dev.example.sync", "an exact label comes first")
    }

    func testLookupWithSeveralWordsNeedsAllOfThemAndAlsoReadsTheAppName() {
        let lookup = ChatServiceLookup([entry("dev.example.a", appName: "Sync Studio"), entry("dev.example.b", appName: "Other"), entry("dev.sync.c")])
        XCTAssertEqual(lookup.search("sync studio").matches.map(\.label), ["dev.example.a"])
    }

    func testLookupFallsBackToTheLongWordsOfASentenceWhenNoEntryHasThemAll() {
        let lookup = ChatServiceLookup([entry("dev.example.sync"), entry("dev.example.printer")])
        XCTAssertEqual(lookup.search("dev.example.sync 서비스가 뭐야").matches.map(\.label), ["dev.example.sync"])
        XCTAssertTrue(lookup.search("전혀 다른 말").matches.isEmpty)
    }

    func testLookupReturnsAtMostFiveAndSaysHowManyMatched() {
        let lookup = ChatServiceLookup((0..<12).map { entry("dev.example.job\($0)") })
        let result = lookup.search("job")
        XCTAssertEqual(result.matches.count, ChatServiceLookup.limit)
        XCTAssertEqual(ChatServiceLookup.limit, 5)
        XCTAssertEqual(result.total, 12)
        // How many of the five are shown also depends on the token limit of the answer (a long line is a lot of the window), so the header
        // says how many it is.
        let text = lookup.render(result, query: "job", home: home)
        let shown = text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }.count
        XCTAssertTrue((1...5).contains(shown), "at least one and at most five services are shown (\(shown))")
        XCTAssertTrue(text.contains("일치 12개 중 \(shown)개만 표시"), "the header counts what is shown: \(text.prefix(80))")
    }

    func testLookupBlankOrUnmatchedQueriesSayTheyFoundNothing() {
        let lookup = ChatServiceLookup([entry("dev.example.sync")])
        XCTAssertTrue(lookup.render(lookup.search("nothing-like-it"), query: "nothing-like-it", home: home).contains("일치하는 서비스가 없습니다"))
        XCTAssertTrue(lookup.render(lookup.search("   "), query: "   ", home: home).contains("검색어가 비어 있습니다"))
        XCTAssertTrue(ChatServiceLookup([]).search("sync").matches.isEmpty)
    }

    func testLookupRenderGivesTheFactsAndNeverAPathOrASecret() {
        let item = ChatLookupEntry(id: "x", label: "dev.example.sync", name: "Sync", server: "이 Mac",
                                   facts: facts(state: .running, evidence: "정의: /Users/example/Library/x.plist API_KEY=hunter2"))
        let lookup = ChatServiceLookup([item])
        let text = lookup.render(lookup.search("sync"), query: "sync", home: home)
        for expected in ["dev.example.sync", "이 Mac", "앱이 설치함", "실행 중", "종료 코드 78", "8080", "서드파티"] {
            XCTAssertTrue(text.contains(expected), "‘\(expected)’ missing from:\n\(text)")
        }
        for forbidden in ["/Users/", "hunter2", "API_KEY"] { XCTAssertFalse(text.contains(forbidden), "\(forbidden) leaked") }
        XCTAssertTrue(text.contains("건강 상태는 확인되지 않았"))
    }

    func testLookupMarksAStaleObservationAndBoundsTheOutput() {
        let stale = ChatServiceLookup([entry("dev.example.sync", current: false)])
        XCTAssertTrue(stale.render(stale.search("sync"), query: "sync", home: home).contains("지난 관측"))
        let big = ChatServiceLookup((0..<9).map { entry("dev.example.job\($0)" + String(repeating: "x", count: 200), name: String(repeating: "이름", count: 100), appName: String(repeating: "앱", count: 300)) })
        let text = big.render(big.search("job"), query: "job", home: home)
        XCTAssertLessThanOrEqual(text.count, ChatServiceLookup.maxOutputCharacters)
    }

    func testLookupQueryIsCleanedBeforeItIsUsedOrShown() {
        let lookup = ChatServiceLookup([entry("dev.example.sync")])
        let text = lookup.render(lookup.search("API_KEY=hunter2 /Users/example/x"), query: "API_KEY=hunter2 /Users/example/x", home: home)
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertFalse(text.contains("/Users/"))
    }

    // MARK: Sanitizing every surface

    /// Text a person might paste or a service might carry, with the pieces that must never reach the model or the screen.
    static let leaks: [(text: String, secrets: [String])] = [
        ("API_KEY = hunter2", ["hunter2"]),
        ("TOKEN=\"abc def ghi\"", ["abc def", "def ghi"]),
        ("my_secret = 'swordfish and more'", ["swordfish", "and more"]),
        ("password: 'p@ss w0rd'", ["p@ss", "w0rd"]),
        ("DB_PASSWORD: s3cretvalue", ["s3cretvalue"]),
        ("run it with --password hunter2 now", ["hunter2"]),
        ("curl --token=abc123XYZ", ["abc123XYZ"]),
        ("Authorization: Bearer abcdefghij", ["abcdefghij"]),
        ("Authorization: Basic dXNlcjpwYXNz", ["dXNlcjpwYXNz"]),
        ("https://user:s3cretpass@host.example.invalid/x", ["s3cretpass"]),
        ("the script is /private/tmp/example/run.sh", ["/private/tmp"]),
        ("see /var/folders/ab/cd/T/session", ["/var/folders"]),
        ("run /opt/homebrew/bin/tool", ["/opt/homebrew"]),
        ("cat /etc/hosts", ["/etc/hosts"]),
        ("saved in /tmp", ["/tmp"]),
        ("a/b /srv/data/db/file", ["/srv/data"]),
        ("file:///Library/Preferences/x.plist", ["Library/Preferences"]),
        ("key A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p end", ["A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p"]),
        ("key A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6 end", ["A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6"]),
        ("\"A1b2C3d4E5f6G7h8\" quoted", ["A1b2C3d4E5f6G7h8"]),
        ("b64 dXNlcjpwYXNzd29yZDEyMzQ1Ng== done", ["dXNlcjpwYXNzd29yZDEyMzQ1Ng"]),
        ("sk-ant-api03-abcdefghijklmnop", ["abcdefghijklmnop"]),
        ("ghp_abcdefghijklmnopqrstuvwx", ["abcdefghijklmnopqrstuvwx"]),
    ]

    /// Ordinary text that must come through as it is, so the cleaning does not eat what a person asked.
    static let harmless = ["TCP/UDP 포트 8080을 씁니다", "도메인은 gui/501입니다", "dev.example.service.with.a.rather.long.label.number.7", "A = B 인가요",
                           "비율은 10/20입니다", "/help 를 입력", "~/Library/Application Support/Tool 폴더", "https://example.invalid/docs/page"]

    func testTheQuestionIsCleanedOfEveryLeakAndOnlyOfLeaks() {
        for leak in Self.leaks {
            let text = ChatInputSanitizer.clean("질문: " + leak.text + " 끝", home: home).text
            for secret in leak.secrets { XCTAssertFalse(text.contains(secret), "‘\(secret)’ survived in the question ‘\(leak.text)’ → \(text)") }
        }
        for plain in Self.harmless {
            XCTAssertEqual(ChatInputSanitizer.clean(plain, home: home).text, plain, "‘\(plain)’ is not a leak")
        }
    }

    func testTheInstructionsAreCleanedOfEveryLeak() {
        for leak in Self.leaks {
            let candidate = AttentionCandidate(id: "local|gui/501/x", label: "dev.example.\(leak.text)", state: .failed, termination: .exitCode(78), sourceKind: .appInstalled)
            let snapshot = ChatBoardSnapshot(scopeName: leak.text, serviceCount: 3, sourceCounts: [.launched: 3], attention: AttentionSelector.select([candidate]))
            let selected = facts(label: "dev.example.\(leak.text)", evidence: leak.text, appName: leak.text)
            let text = ChatInstructionsBuilder.instructions(board: snapshot, selected: selected, home: home)
            for secret in leak.secrets { XCTAssertFalse(text.contains(secret), "‘\(secret)’ survived in the instructions for ‘\(leak.text)’") }
        }
    }

    func testTheToolResultIsCleanedOfEveryLeak() {
        for leak in Self.leaks {
            let item = ChatLookupEntry(id: "x", label: "dev.example.sync", name: leak.text, server: leak.text, facts: facts(evidence: leak.text, appName: leak.text))
            let lookup = ChatServiceLookup([item])
            let query = "sync"
            let text = lookup.render(lookup.search(query, home: home), query: query, home: home)
            for secret in leak.secrets { XCTAssertFalse(text.contains(secret), "‘\(secret)’ survived in the tool result for ‘\(leak.text)’ → \(text)") }
            let echoed = lookup.render(lookup.search(leak.text, home: home), query: leak.text, home: home)
            for secret in leak.secrets { XCTAssertFalse(echoed.contains(secret), "‘\(secret)’ survived in the echoed query ‘\(leak.text)’") }
        }
    }

    func testTheModelsAnswerIsCleanedOfEveryLeak() {
        for leak in Self.leaks {
            let text = ChatReply.compose("설정은 " + leak.text + " 입니다.", home: home).text
            for secret in leak.secrets { XCTAssertFalse(text.contains(secret), "‘\(secret)’ survived in the answer for ‘\(leak.text)’ → \(text)") }
        }
        for plain in Self.harmless {
            XCTAssertEqual(ChatReply.compose(plain, home: home).text, plain, "‘\(plain)’ is not a leak")
        }
    }

    // MARK: Failure sentences

    func testEveryFailureHasOneChatSentenceWithoutFrameworkText() {
        let failures: [ExplainFailure] = [.unavailable(.appleIntelligenceOff), .unavailable(.preparing), .contextTooLong, .refused, .unsupportedLanguage, .notKorean,
                                          .rateLimited, .decoding, .timedOut, .other]
        for failure in failures {
            let text = ChatFailureText.message(for: failure)
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains("\n"), "one sentence, not a paragraph: \(text)")
            XCTAssertEqual(ExplainOutputGuard.sentences(text).count, 1, "\(failure) reads as one sentence: \(text)")
            XCTAssertFalse(text.contains("설명하지"), "these are answers, not explanations: \(text)")
        }
        XCTAssertEqual(ChatFailureText.message(for: .unavailable(.appleIntelligenceOff)), ExplainAvailability.appleIntelligenceOff.statusText)
    }

    func testLookupEntryCarriesADefinitionPathThatIsNeverRendered() {
        var item = entry("dev.example.sync")
        item.definitionPath = "/Users/example/Library/LaunchAgents/dev.example.sync.plist"
        XCTAssertEqual(item.definitionPath, "/Users/example/Library/LaunchAgents/dev.example.sync.plist")
        let lookup = ChatServiceLookup([item])
        let text = lookup.render(lookup.search("sync"), query: "sync", home: home)
        XCTAssertFalse(text.contains("LaunchAgents"))
        XCTAssertFalse(text.contains(".plist"))
    }
}
