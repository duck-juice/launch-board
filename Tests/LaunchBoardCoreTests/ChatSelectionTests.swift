import XCTest
@testable import LaunchBoardCore

/// What the chat knows about the board's current selection ("이것", "이 서비스"): the instructions' selection clause, its place in the
/// 1,800-character budget, and the chip text above the conversation. Every name and path is invented; no model is called.
final class ChatSelectionTests: XCTestCase {
    let home = "/Users/example"

    func item(_ label: String, name: String? = nil, kind: ServiceSourceKind = .launched, state: RunState = .running, current: Bool = true) -> ChatSelection.Item {
        ChatSelection.Item(label: label, name: name ?? label, sourceKind: kind, state: state, current: current)
    }

    func facts(label: String = "dev.example.sync", state: RunState = .failed) -> ExplainFacts {
        ExplainFacts(label: label, domain: "gui/501", sourceKind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio",
                     signature: .thirdParty, state: state, termination: .exitCode(78), hasPID: false, scheduled: false, current: true, tcpPorts: [8080])
    }

    func issues(_ count: Int) -> ChatDefinitionIssues {
        ChatDefinitionIssues(local: (0..<count).map { DefinitionIssue(kind: .duplicateLabel, path: "/Users/example/Library/LaunchAgents/dev.example.dup\($0).plist", serviceID: "dev.example.dup\($0)") })
    }

    func attention(_ count: Int, labelLength: Int = 20) -> AttentionSelection {
        AttentionSelector.select((0..<count).map { index in
            let label = String("dev.example.fail\(index).".padding(toLength: labelLength, withPad: "x", startingAt: 0))
            return AttentionCandidate(id: "local|gui/501/\(label)", label: label, state: .failed, termination: .exitCode(78), sourceKind: .appInstalled)
        })
    }

    func board(selection: ChatSelection = ChatSelection(), attentionCount: Int = 3, issueCount: Int = 0, labelLength: Int = 20) -> ChatBoardSnapshot {
        ChatBoardSnapshot(scopeName: "이 Mac", serviceCount: 120, sourceCounts: [.launched: 40, .appInstalled: 30, .macOS: 45, .unclassified: 5],
                          attention: attention(attentionCount, labelLength: labelLength), definitionIssues: issues(issueCount), selection: selection)
    }

    func selection(_ count: Int, nameLength: Int = 24) -> ChatSelection {
        ChatSelection(items: (0..<min(count, ChatSelection.maxItems)).map { index in
            let label = String("dev.example.pick\(index).".padding(toLength: nameLength, withPad: "q", startingAt: 0))
            return item(label, kind: .launched, state: .running)
        }, total: count)
    }

    // MARK: Chip

    func testTheChipNamesOneServiceCountsSeveralAndNamesAServer() {
        XCTAssertEqual(ChatSelection(items: [item("dev.example.omlx", name: "oMLX")]).chipText, "선택: oMLX")
        XCTAssertEqual(selection(3).chipText, "선택: 3개")
        XCTAssertEqual(selection(9).chipText, "선택: 9개", "the chip counts what is selected, not the five the model sees")
        XCTAssertEqual(ChatSelection(serverName: "Studio").chipText, "선택: Studio (서버)")
        XCTAssertEqual(ChatSelection().chipText, "선택한 항목 없음")
    }

    func testAnItemIsNeverMoreThanFiveAndTheTotalKeepsTheRealCount() {
        let many = ChatSelection(items: (0..<9).map { item("dev.example.s\($0)") }, total: 9)
        XCTAssertEqual(many.items.count, ChatSelection.maxItems)
        XCTAssertEqual(many.total, 9)
        XCTAssertEqual(ChatSelection(items: [item("a"), item("b")]).total, 2, "without a total the items are all there is")
    }

    // MARK: Clause

    func testOneSelectedServiceKeepsTheDetailedLineAndSaysItIsWhatThisMeans() {
        let text = ChatInstructionsBuilder.instructions(board: board(selection: ChatSelection(items: [item("dev.example.sync")])), selected: facts(), home: home)
        XCTAssertTrue(text.contains("종료 코드 78"), "the facts of the one selected service are in")
        XCTAssertTrue(text.contains("이것"))
    }

    func testSeveralSelectedServicesAreListedWithSourceAndStateAndTheRestIsCounted() {
        let text = ChatInstructionsBuilder.instructions(board: board(selection: selection(8)), selected: nil, home: home)
        for index in 0..<5 { XCTAssertTrue(text.contains("dev.example.pick\(index)."), "item \(index) is listed") }
        XCTAssertFalse(text.contains("dev.example.pick5."), "never more than five")
        XCTAssertTrue(text.contains("8개"), "the real count")
        XCTAssertTrue(text.contains("외 3개"), "what is not listed is counted")
        XCTAssertTrue(text.contains("직접 띄움"))
        XCTAssertTrue(text.contains("실행 중"))
    }

    func testAnOldObservationOfASelectedServiceIsMarked() {
        let sel = ChatSelection(items: [item("dev.example.one", current: false), item("dev.example.two")])
        let text = ChatInstructionsBuilder.instructions(board: board(selection: sel), selected: nil, home: home)
        XCTAssertTrue(text.contains("지난 관측"))
    }

    func testASelectedServerIsNamedAsAServerNotAService() {
        let text = ChatInstructionsBuilder.instructions(board: board(selection: ChatSelection(serverName: "Studio")), selected: nil, home: home)
        XCTAssertTrue(text.contains("서버 ‘Studio’"))
        XCTAssertTrue(text.contains("서비스가 아니"))
    }

    func testNothingSelectedLeavesTheClauseOutAndTheRuleSaysWhatToAnswer() {
        let text = ChatInstructionsBuilder.instructions(board: board(), selected: nil, home: home)
        XCTAssertFalse(text.contains("현재 선택한 서비스:"), "no clause for an empty selection: a line saying ‘none’ was echoed by the model as the opening of unrelated answers")
        XCTAssertFalse(text.contains("현재 선택한 서비스 "), "no list clause either")
        XCTAssertFalse(ChatInstructionsBuilder.rules.contains("선택이 없"), "the rules do not tell the model to talk about a missing selection: it then did, to unrelated questions")
        XCTAssertFalse(text.hasSuffix("\n"), "no empty line is left where the clause would be")
    }

    func testTheRulesTellThatThisAndThisServiceMeanTheSelection() {
        let rules = ChatInstructionsBuilder.rules
        XCTAssertTrue(rules.contains("‘이것’"))
        XCTAssertTrue(rules.contains("‘이 서비스’"))
        XCTAssertTrue(rules.contains("선택"))
    }

    // MARK: Same label, different service

    func placed(_ label: String, server: String, domain: String, state: RunState = .running) -> ChatSelection.Item {
        ChatSelection.Item(label: label, name: label, sourceKind: .launched, state: state, domain: domain, server: server)
    }

    func testTwoServicesOfTheSameLabelAreToldApartByServerAndDomain() {
        let sel = ChatSelection(items: [placed("dev.example.atlas", server: "이 Mac", domain: "gui/501"),
                                        placed("dev.example.atlas", server: "Studio", domain: "gui/501"),
                                        placed("dev.example.atlas", server: "이 Mac", domain: "system", state: .failed)])
        let text = ChatInstructionsBuilder.instructions(board: board(selection: sel), selected: nil, home: home)
        XCTAssertTrue(text.contains("dev.example.atlas (서버 이 Mac · gui/501 · 직접 띄움, 실행 중)"), "this Mac's user-domain service")
        XCTAssertTrue(text.contains("dev.example.atlas (서버 Studio · gui/501 · 직접 띄움, 실행 중)"), "the same label on another server")
        XCTAssertTrue(text.contains("dev.example.atlas (서버 이 Mac · system · 직접 띄움, 실패)"), "the same label in another domain")
        XCTAssertEqual(sel.chipText, "선택: 3개", "the chip is unchanged")
    }

    func testTheServerAndTheDomainOfOneSelectedServiceAreInBothFormsOfItsLine() {
        let one = ChatSelection(items: [placed("dev.example.sync", server: "Studio", domain: "gui/501", state: .failed)])
        let detailed = ChatInstructionsBuilder.instructions(board: board(selection: one), selected: facts(), home: home)
        XCTAssertTrue(detailed.contains("서버 Studio"), "the detailed line names the server")
        XCTAssertTrue(detailed.contains("도메인 gui/501"), "and the domain")
        let squeezed = ChatInstructionsBuilder.instructions(board: board(selection: one, attentionCount: 60, issueCount: 80, labelLength: 80), selected: facts(), home: home)
        XCTAssertLessThanOrEqual(squeezed.count, ChatInstructionsBuilder.maxCharacters)
        XCTAssertTrue(squeezed.contains("dev.example.sync (서버 Studio · gui/501"), "even the shortest form keeps what identifies the service: \(squeezed.suffix(200))")
    }

    func testTheShortestFormOfAListKeepsTheServerAndDomainOfItsFirstItem() {
        let many = ChatSelection(items: (0..<5).map { placed("dev.example.pick\($0).", server: "Studio", domain: "gui/501") }, total: 9)
        let text = ChatInstructionsBuilder.instructions(board: board(selection: many, attentionCount: 60, issueCount: 80, labelLength: 80), selected: nil, home: home)
        XCTAssertLessThanOrEqual(text.count, ChatInstructionsBuilder.maxCharacters)
        XCTAssertTrue(text.contains("dev.example.pick0. (서버 Studio · gui/501"))
    }

    func testTheLookupToolShowsServerAndDomainSoTheSameLabelIsNotTakenForOneService() {
        func entry(_ server: String, _ domain: String) -> ChatLookupEntry {
            var f = facts(label: "dev.example.atlas")
            f.domain = domain
            return ChatLookupEntry(id: "\(server)|\(domain)/dev.example.atlas", label: "dev.example.atlas", name: "Atlas API", server: server, facts: f)
        }
        let lookup = ChatServiceLookup([entry("이 Mac", "gui/501"), entry("Studio", "gui/501"), entry("이 Mac", "system")])
        let result = lookup.search("dev.example.atlas", home: home)
        XCTAssertEqual(result.total, 3, "all three are found: none hides another")
        let text = lookup.render(result, query: "dev.example.atlas", home: home)
        let lines = text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(Set(lines.map { line in line.contains("서버 Studio") ? "Studio" : "이 Mac" } + lines.map { $0.contains("도메인 system") ? "system" : "gui" }).count, 4,
                       "the lines differ by server and by domain: \(lines)")
        XCTAssertEqual(Set(lines).count, 3, "no two lines read the same")
    }

    func testAServerSelectionIsNamedByItsLabelWhenItHasOneAndByItsNameWhenItDoesNot() {
        let labelled = ChatInstructionsBuilder.instructions(board: board(selection: ChatSelection(serverName: "Studio", serverLabel: "Studio (ID 1a2b3c4d)")), selected: nil, home: home)
        XCTAssertTrue(labelled.contains("서버 ‘Studio (ID 1a2b3c4d)’"))
        XCTAssertEqual(ChatSelection(serverName: "Studio", serverLabel: "Studio (ID 1a2b3c4d)").chipText, "선택: Studio (서버)", "the chip does not show the label")
        let plain = ChatInstructionsBuilder.instructions(board: board(selection: ChatSelection(serverName: "Studio")), selected: nil, home: home)
        XCTAssertTrue(plain.contains("서버 ‘Studio’"))
        XCTAssertFalse(plain.contains("(ID"))
        let leak = ChatInstructionsBuilder.instructions(board: board(selection: ChatSelection(serverName: "Lab", serverLabel: "Lab TOKEN=abc123456789")), selected: nil, home: home)
        XCTAssertFalse(leak.contains("abc123456789"), "the label is cleaned too")
    }

    // MARK: Leaks

    func testTheServerNameOfAnItemIsCleanedToo() {
        let sel = ChatSelection(items: [placed("dev.example.x", server: "Lab TOKEN=abc123456789", domain: "gui/501"), placed("dev.example.y", server: "/private/tmp/secret", domain: "gui/501")])
        let text = ChatInstructionsBuilder.instructions(board: board(selection: sel), selected: nil, home: home)
        XCTAssertFalse(text.contains("abc123456789"))
        XCTAssertFalse(text.contains("/private/tmp"))
    }

    func testTheSelectionIsCleanedOfSecretsAndPaths() {
        let sel = ChatSelection(items: [item("dev.example.x API_KEY=hunter2", name: "run /Users/example/Library/x.sh"), item("dev.example.y", name: "/private/tmp/secret/tool")])
        let text = ChatInstructionsBuilder.instructions(board: board(selection: sel), selected: nil, home: home)
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertFalse(text.contains("API_KEY"))
        XCTAssertFalse(text.contains("/Users/"))
        XCTAssertFalse(text.contains("/private/tmp"))
        let server = ChatInstructionsBuilder.instructions(board: board(selection: ChatSelection(serverName: "Lab TOKEN=abc123456789")), selected: nil, home: home)
        XCTAssertFalse(server.contains("abc123456789"))
    }

    // MARK: Budget

    func testTheLimitHoldsForTheWorstSelectionOnTheBusiestBoard() {
        let long = ChatSelection(items: (0..<5).map { item("dev.example.pick\($0)." + String(repeating: "아주긴이름", count: 12), name: String(repeating: "이름", count: 40), state: .failed, current: false) }, total: 12)
        let text = ChatInstructionsBuilder.instructions(board: board(selection: long, attentionCount: 60, issueCount: 80, labelLength: 80), selected: nil, home: home)
        XCTAssertLessThanOrEqual(text.count, ChatInstructionsBuilder.maxCharacters)
        XCTAssertEqual(ChatInstructionsBuilder.maxCharacters, 1_800, "the selection fits inside the budget; the budget does not grow")
        XCTAssertTrue(text.contains("한국어"))
        XCTAssertTrue(text.contains("정의 확인 필요"), "the definition problem count line still survives")
    }

    /// The order the brief asks for: the selection shrinks before the definition-problem items and the attention list, and never below one
    /// item, so "이거 뭐야?" can still be answered on a busy board.
    func testTheSelectionShrinksBeforeIssuesAndAttentionItemsAndNeverBelowOne() {
        for attentionCount in [0, 12, 60] {
            for issueCount in [0, 3, 9, 80] {
                for labelLength in [10, 40, 80] {
                    let sel = selection(5, nameLength: 30)
                    let text = ChatInstructionsBuilder.instructions(board: board(selection: sel, attentionCount: attentionCount, issueCount: issueCount, labelLength: labelLength), selected: nil, home: home)
                    let shown = sel.items.filter { text.contains($0.label) }.count
                    let issueItems = text.components(separatedBy: "\n").filter { $0.hasPrefix("  ") && $0.contains("같은 Label 중복") && !$0.contains(" S") }.count
                    let attentionItems = (1...20).filter { text.contains("  S\($0) ") }.count
                    let configuration = "attention \(attentionCount), issues \(issueCount), label \(labelLength)"
                    XCTAssertGreaterThanOrEqual(shown, 1, "never below one selected item (\(configuration))")
                    XCTAssertLessThanOrEqual(text.count, ChatInstructionsBuilder.maxCharacters, configuration)
                    if issueItems < min(issueCount, ChatDefinitionIssues.maxInstructionItems) {
                        XCTAssertEqual(shown, 1, "an issue item was cut while the selection still had room (\(configuration))")
                    }
                    if attentionItems < min(attentionCount, AttentionSelector.limit) {
                        XCTAssertEqual(shown, 1, "an attention item was cut while the selection still had room (\(configuration))")
                    }
                }
            }
        }
    }

    func testTheDetailedLineOfOneSelectedServiceGivesWayBeforeAnythingElseDoes() {
        // A busy board: the detail of the single selected service must shrink to a compact form before issues or attention items go.
        for issueCount in [0, 9, 80] {
            let text = ChatInstructionsBuilder.instructions(board: board(selection: ChatSelection(items: [item("dev.example.sync")]), attentionCount: 60, issueCount: issueCount, labelLength: 80),
                                                           selected: facts(), home: home)
            XCTAssertLessThanOrEqual(text.count, ChatInstructionsBuilder.maxCharacters)
            XCTAssertTrue(text.contains("dev.example.sync"), "the selected service is still named (issues \(issueCount))")
        }
    }
}
