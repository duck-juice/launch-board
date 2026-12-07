import XCTest
@testable import LaunchBoardCore

/// D-0023: one rule for "주의 필요" everywhere, and the definition-file problems in the chat. Every name, path and token is invented.
final class AttentionUnifyTests: XCTestCase {
    let home = "/Users/example"
    var agents: String { home + "/Library/LaunchAgents" }

    // MARK: One rule for "주의 필요"

    func candidate(_ id: String, state: RunState = .running, termination: Termination? = nil, kind: ServiceSourceKind = .launched, evidence: String = "", current: Bool = true) -> AttentionCandidate {
        AttentionCandidate(id: id, label: "dev.example." + id, state: state, termination: termination, sourceKind: kind, evidence: evidence, current: current)
    }

    /// One of each: the four groups, a plain running one, a plain waiting one, and the same kinds on a stale feed.
    var mixed: [AttentionCandidate] {
        [candidate("failed", state: .failed, termination: .exitCode(78)),
         candidate("restarted", state: .running, termination: .exitCode(1)),
         candidate("badsig", kind: .unclassified, evidence: "실행 파일 서명이 유효하지 않아 판단하지 않았습니다."),
         candidate("unknown", kind: .unclassified),
         candidate("fine", termination: .success),
         candidate("idle", state: .waiting, kind: .appInstalled),
         candidate("staleFailed", state: .failed, termination: .exitCode(78), current: false),
         candidate("staleUnknown", kind: .unclassified, current: false),
         candidate("staleFine", current: false)]
    }

    func testTheFilterRuleAndTheSelectorAgreeOnEveryCandidate() {
        for item in mixed {
            let selected = AttentionSelector.select([item])
            XCTAssertEqual(AttentionSelector.counts(item), selected.candidateCount == 1, "\(item.id): the filter's yes/no is the selector's count")
            XCTAssertEqual(AttentionSelector.counts(item), item.current && AttentionSelector.group(for: item) != nil)
        }
    }

    func testTheCountOfTheFilterIsTheSumOfTheFourGroups() {
        let counted = mixed.filter(AttentionSelector.counts).count
        let selection = AttentionSelector.select(mixed)
        XCTAssertEqual(counted, 4)
        XCTAssertEqual(counted, selection.candidateCount)
        XCTAssertEqual(counted, AttentionGroup.allCases.map { selection.totals[$0, default: 0] }.reduce(0, +))
    }

    func testAStaleRowIsInNoCountAndTheSummaryReportsHowManyWereLeftOut() {
        let stale = mixed.filter { !$0.current }
        XCTAssertTrue(stale.allSatisfy { !AttentionSelector.counts($0) }, "a last observation is not treated as the present")
        XCTAssertEqual(AttentionSelector.select(mixed).staleExcluded, 2, "stale failed and stale unclassified; the plain stale one was never a candidate")
    }

    func testEveryGroupIsCountedNotOnlyFailures() {
        let selection = AttentionSelector.select(mixed)
        for group in AttentionGroup.allCases { XCTAssertEqual(selection.totals[group], 1, "\(group.title)") }
    }

    func testTheSelectionFingerprintChangesWithTheDefinitionIssueCountsOnly() {
        let base = AttentionSelector.select(mixed)
        let five = AttentionSelector.select(mixed, definitionIssues: DefinitionIssueCounts(warnings: 5, empty: 2))
        let six = AttentionSelector.select(mixed, definitionIssues: DefinitionIssueCounts(warnings: 6, empty: 2))
        XCTAssertNotEqual(base.fingerprint, five.fingerprint)
        XCTAssertNotEqual(five.fingerprint, six.fingerprint)
        XCTAssertEqual(base.candidateCount, five.candidateCount, "definition problems are not services and join no group")
        XCTAssertEqual(base.items, five.items)
    }

    // MARK: Definition issues

    func issue(_ kind: DefinitionIssue.Kind, _ path: String, id: String? = nil) -> DefinitionIssue { DefinitionIssue(kind: kind, path: path, serviceID: id) }

    /// Five warnings and two notes, the numbers the user saw in the banner.
    var five: [DefinitionIssue] {
        [issue(.invalidPlist, agents + "/dev.example.broken.plist"),
         issue(.permissionDenied, "/Library/LaunchDaemons/dev.example.locked.plist"),
         issue(.duplicateLabel, agents + "/dev.example.sync.plist", id: "gui/501/dev.example.sync"),
         issue(.duplicateLabel, "/Library/LaunchAgents/dev.example.sync.plist", id: "gui/501/dev.example.sync"),
         issue(.unreadableDefinition, agents + "/dev.example.half.plist"),
         issue(.emptyDefinition, agents + "/dev.example.empty.plist"),
         issue(.emptyDefinition, "/Library/LaunchAgents/dev.example.cleared.plist")]
    }

    func attention(_ count: Int, labelLength: Int = 20) -> AttentionSelection {
        AttentionSelector.select((0..<count).map { index in
            let label = String("dev.example.fail\(index).".padding(toLength: labelLength, withPad: "x", startingAt: 0))
            return AttentionCandidate(id: "local|gui/501/\(label)", label: label, state: .failed, termination: .exitCode(78), sourceKind: .appInstalled)
        })
    }

    func board(issues: ChatDefinitionIssues, attentionCount: Int = 3, labelLength: Int = 20, scope: String = "이 Mac") -> ChatBoardSnapshot {
        ChatBoardSnapshot(scopeName: scope, serviceCount: 120, sourceCounts: [.launched: 40, .appInstalled: 30, .macOS: 45, .unclassified: 5],
                          attention: attention(attentionCount, labelLength: labelLength), definitionIssues: issues)
    }

    func testThePlaceIsAKnownFolderNameAndTheFileNameNeverAFullPath() {
        func place(_ issue: DefinitionIssue) -> String { ChatDefinitionPlace.text(for: issue, home: home) }
        XCTAssertEqual(place(issue(.invalidPlist, agents + "/dev.example.broken.plist")), "내 LaunchAgents/dev.example.broken.plist")
        XCTAssertEqual(place(issue(.permissionDenied, "/Library/LaunchDaemons/a.plist")), "공용 LaunchDaemons/a.plist")
        XCTAssertEqual(place(issue(.invalidPlist, "/System/Library/LaunchAgents/b.plist")), "macOS 기본 LaunchAgents/b.plist")
        XCTAssertEqual(place(issue(.unreadableFolder, "/Library/LaunchAgents")), "공용 LaunchAgents", "a folder problem names the folder")
        XCTAssertEqual(place(issue(.unreadableFolder, agents)), "내 LaunchAgents")
        let outside = place(issue(.invalidPlist, "/private/tmp/secret-project/deep/x.plist"))
        XCTAssertEqual(outside, "그 밖의 폴더/x.plist", "a folder the board does not scan is not named")
        XCTAssertFalse(place(issue(.invalidPlist, home + "/Documents/private/x.plist")).contains("Documents"), "a folder under home that is not a scanned one is not named")
        XCTAssertFalse(place(issue(.invalidPlist, agents + "/sub/dir/y.plist")).contains("sub"), "only the direct children of a scanned folder are named by it")
    }

    func testTheFiveFolderNamesFollowTheFiveRootsTheBoardScans() {
        let roots = ServiceLoader.standardRoots(domain: "gui/0", home: URL(fileURLWithPath: home, isDirectory: true)).map(\.url.path)
        XCTAssertEqual(roots.count, ChatDefinitionPlace.folderNames.count, "a root added to the scan needs a name here")
        XCTAssertEqual(roots, [agents, "/Library/LaunchAgents", "/Library/LaunchDaemons", "/System/Library/LaunchAgents", "/System/Library/LaunchDaemons"])
        for name in ChatDefinitionPlace.folderNames {
            XCTAssertEqual(ChatSanitizer.clean(name + "/x.plist", home: home), name + "/x.plist", "a folder name must survive the chat's own path hiding")
        }
    }

    func testTheFileNameIsCleanedLikeEverythingElse() {
        let name = place(issue(.invalidPlist, agents + "/API_KEY=hunter2.plist"))
        XCTAssertFalse(name.contains("hunter2"))
        XCTAssertFalse(name.contains("API_KEY"))
        let long = place(issue(.invalidPlist, agents + "/" + String(repeating: "v", count: 200) + ".plist"))
        XCTAssertLessThanOrEqual(long.count, "내 LaunchAgents/".count + 40)
    }

    func place(_ issue: DefinitionIssue) -> String { ChatDefinitionPlace.text(for: issue, home: home) }

    func testTheInstructionsStateTheBannerNumbersTheKindsAndTheFirstItems() {
        let text = ChatInstructionsBuilder.instructions(board: board(issues: ChatDefinitionIssues(local: five)), selected: nil, home: home)
        XCTAssertTrue(text.contains("정의 확인 필요 5개"), "the number the banner shows")
        XCTAssertTrue(text.contains("빈 정의 파일 2개"))
        XCTAssertTrue(text.contains("같은 Label 중복 2"), "kinds are counted, the most frequent first")
        XCTAssertTrue(text.contains("서비스 실행 실패와 별개"))
        XCTAssertTrue(text.contains("(이 Mac만)"), "no remote server counted: it says whose problems these are")
        XCTAssertTrue(text.contains("내 LaunchAgents/dev.example.broken.plist"))
        XCTAssertTrue(text.contains("gui/501/dev.example.sync"), "a duplicate carries the service it concerns")
        XCTAssertFalse(text.contains("/Users/"))
        let warningAt = text.range(of: "dev.example.broken.plist")!.lowerBound, emptyAt = text.range(of: "dev.example.empty.plist")!.lowerBound
        XCTAssertLessThan(warningAt, emptyAt, "warnings come before the notes about empty files")
    }

    func testTheRulesSendDefinitionQuestionsToTheFactsAndToTheToolForFiles() {
        let text = ChatInstructionsBuilder.instructions(board: board(issues: ChatDefinitionIssues(local: five)), selected: nil, home: home)
        XCTAssertTrue(text.contains("정의 파일 문제의 개수와 종류는"))
        XCTAssertTrue(text.contains("도구 없이 바로"))
        XCTAssertTrue(text.contains("정의 문제 조회 도구"))
        XCTAssertTrue(text.contains("따로 셉니다"), "definition problems are not counted among the services needing attention")
    }

    func testNoProblemIsSaidInsteadOfOmitted() {
        let text = ChatInstructionsBuilder.instructions(board: board(issues: ChatDefinitionIssues(local: [])), selected: nil, home: home)
        XCTAssertTrue(text.contains("정의 확인 필요 없음"))
        XCTAssertFalse(text.contains("빈 정의 파일"))
    }

    func testAtMostEightProblemsAreListedAndTheRestIsSaidToBeLeftOut() {
        let many = (0..<30).map { issue(.invalidPlist, agents + "/dev.example.job\($0).plist") }
        let text = ChatInstructionsBuilder.instructions(board: board(issues: ChatDefinitionIssues(local: many), attentionCount: 0), selected: nil, home: home)
        XCTAssertTrue(text.contains("정의 확인 필요 30개"))
        XCTAssertEqual(text.components(separatedBy: "plist 형식 오류 · ").count - 1, ChatDefinitionIssues.maxInstructionItems)
        XCTAssertEqual(ChatDefinitionIssues.maxInstructionItems, 8)
        XCTAssertTrue(text.contains("항목은 8건만 아래에 적었습니다"))
    }

    func testRemoteServersAddCountsOnlyAndAnUnknownOneIsSaidToBeUnknown() {
        let issues = ChatDefinitionIssues(local: five, remotes: [.init(name: "Studio", warnings: 2, empty: 0)], unknownRemotes: 1)
        let text = ChatInstructionsBuilder.instructions(board: board(issues: issues, scope: "전체 서버"), selected: nil, home: home)
        XCTAssertTrue(text.contains("Studio 확인 필요 2개"))
        XCTAssertTrue(text.contains("원격 1대는 확인하지 못함"))
        XCTAssertTrue(text.contains("파일·종류는 이 Mac만 압니다"))
        XCTAssertFalse(text.contains("(이 Mac만)"))
    }

    func testAScopeOfOneRemoteServerHasNoLocalProblemsAtAll() {
        let issues = ChatDefinitionIssues(local: nil, remotes: [.init(name: "Studio", warnings: 2, empty: 1)])
        let text = ChatInstructionsBuilder.instructions(board: board(issues: issues, scope: "Studio"), selected: nil, home: home)
        XCTAssertTrue(text.contains("Studio 확인 필요 2개·빈 정의 파일 1개"))
        XCTAssertFalse(text.contains("정의 확인 필요 없음"), "this Mac's files are not in this scope, so ‘none’ would be a claim about nothing")
        XCTAssertFalse(text.contains("정의 확인 필요 5개"))
    }

    func testTheItemsGiveWayBeforeTheAttentionListAndTheCountsLineAlwaysStays() {
        let many = (0..<40).map { issue(.invalidPlist, agents + "/dev.example.job\($0).plist") }
        let issues = ChatDefinitionIssues(local: many)
        for attentionCount in [0, 3, 12, 60] {
            for labelLength in [20, 56, 80] {
                let withIssues = ChatInstructionsBuilder.instructions(board: board(issues: issues, attentionCount: attentionCount, labelLength: labelLength), selected: nil, home: home)
                XCTAssertLessThanOrEqual(withIssues.count, ChatInstructionsBuilder.maxCharacters)
                XCTAssertTrue(withIssues.contains("정의 확인 필요 40개"), "the counts line stays whatever is squeezed")
                let itemLines = withIssues.components(separatedBy: "\n").filter { $0.hasPrefix("  plist 형식 오류 · ") }.count
                let attentionLines = withIssues.components(separatedBy: "\n").filter { $0.hasPrefix("  S") }.count
                let without = ChatInstructionsBuilder.instructions(board: board(issues: ChatDefinitionIssues(local: []), attentionCount: attentionCount, labelLength: labelLength), selected: nil, home: home)
                let attentionLinesWithout = without.components(separatedBy: "\n").filter { $0.hasPrefix("  S") }.count
                if itemLines > 0 { XCTAssertEqual(attentionLines, attentionLinesWithout, "while any problem is listed, no attention item has been given up for it (\(attentionCount)/\(labelLength))") }
                if attentionLines < attentionLinesWithout { XCTAssertEqual(itemLines, 0, "an attention item was dropped, so the problems were already all dropped (\(attentionCount)/\(labelLength))") }
            }
        }
    }

    func testTheWorstCaseStaysInsideTheLimitWithEveryPartAtItsLargest() {
        let long = String(repeating: "아주 긴 근거 문장입니다. ", count: 30)
        let selected = ExplainFacts(label: "dev.example." + String(repeating: "very-long-label-", count: 6), domain: "gui/501", sourceKind: .appInstalled, evidence: long,
                                    appName: String(repeating: "앱이름", count: 40), signature: .thirdParty, state: .failed, termination: .exitCode(78), hasPID: false, tcpPorts: [8080])
        let many = (0..<80).map { issue(DefinitionIssue.Kind.allCases[$0 % DefinitionIssue.Kind.allCases.count], agents + "/" + String(repeating: "f", count: 90) + "\($0).plist", id: "gui/501/" + String(repeating: "i", count: 80)) }
        let issues = ChatDefinitionIssues(local: many, remotes: (0..<3).map { _ in ChatDefinitionIssues.Remote(name: String(repeating: "서버", count: 30), warnings: 99, empty: 99) }, unknownRemotes: 4)
        let text = ChatInstructionsBuilder.instructions(board: board(issues: issues, attentionCount: 60, labelLength: 80, scope: String(repeating: "서버이름", count: 30)), selected: selected, home: home)
        XCTAssertLessThanOrEqual(text.count, ChatInstructionsBuilder.maxCharacters)
        XCTAssertTrue(text.contains("한국어"))
        XCTAssertTrue(text.contains("직접 띄움"))
        XCTAssertTrue(text.contains("정의 확인 필요 \(many.filter(\.isWarning).count)개"))
    }

    func testManyRemoteServersAreAddedUpAndTheRequiredLinesSurvive() {
        let remotes = (0..<200).map { ChatDefinitionIssues.Remote(name: "원격 서버 이름 \($0) " + String(repeating: "길", count: 30), warnings: 3, empty: 1) }
        let issues = ChatDefinitionIssues(local: five, remotes: remotes, unknownRemotes: 40)
        for attentionCount in [0, 3, 60] {
            let text = ChatInstructionsBuilder.instructions(board: board(issues: issues, attentionCount: attentionCount, labelLength: 80, scope: String(repeating: "서버이름", count: 30)), selected: ExplainFacts(label: "dev.example.sync", domain: "gui/501", sourceKind: .appInstalled, state: .failed), home: home)
            XCTAssertLessThanOrEqual(text.count, ChatInstructionsBuilder.maxCharacters)
            XCTAssertTrue(text.contains("원격 200대 합계 확인 필요 600개·빈 정의 파일 200개"), "many servers are one total, not 200 names")
            XCTAssertTrue(text.contains("정의 확인 필요 5개"), "this Mac's counts survive")
            XCTAssertTrue(text.contains("원격 40대는 확인하지 못함"))
            if attentionCount > 0 { XCTAssertTrue(text.contains("주의 필요 \(attentionCount)개"), "the attention counts line survives (\(attentionCount))") }
            XCTAssertTrue(text.contains("- 현재 선택한 서비스:"), "the line after the facts is not cut off the end")
        }
    }

    func testAFewRemoteServersAreStillNamed() {
        let two = ChatDefinitionIssues(local: five, remotes: [.init(name: "Studio", warnings: 2, empty: 0), .init(name: "Lab", warnings: 0, empty: 4)])
        let text = ChatInstructionsBuilder.instructions(board: board(issues: two, scope: "전체 서버"), selected: nil, home: home)
        XCTAssertTrue(text.contains("Studio 확인 필요 2개·빈 정의 파일 0개, Lab 확인 필요 0개·빈 정의 파일 4개"))
        let three = ChatDefinitionIssues(local: five, remotes: two.remotes + [.init(name: "Mini", warnings: 1, empty: 1)])
        XCTAssertTrue(ChatInstructionsBuilder.instructions(board: board(issues: three, scope: "전체 서버"), selected: nil, home: home).contains("원격 3대 합계 확인 필요 3개·빈 정의 파일 5개"))
    }

    func testTheToolAnswerWithManyRemoteServersStaysBoundedAndKeepsItsCounts() {
        let remotes = (0..<200).map { ChatDefinitionIssues.Remote(name: "서버 \($0)", warnings: 1, empty: 1) }
        let tool = ChatDefinitionIssueLookup(ChatDefinitionIssues(local: five, remotes: remotes, unknownRemotes: 5))
        let text = tool.render(tool.search(kind: nil, query: nil, home: home), kind: nil, query: nil, home: home)
        XCTAssertLessThanOrEqual(text.count, ChatDefinitionIssueLookup.maxOutputCharacters)
        XCTAssertTrue(text.contains("정의 확인 필요 5개 · 빈 정의 파일 2개"))
        XCTAssertTrue(text.contains("원격 200대 합계 확인 필요 200개·빈 정의 파일 200개"))
        let only = ChatDefinitionIssueLookup(ChatDefinitionIssues(local: nil, remotes: remotes))
        XCTAssertTrue(only.render(only.search(kind: nil, query: nil, home: home), kind: nil, query: nil, home: home).contains("원격 200대 합계"))
    }

    func testTheInstructionsNeverCarryAFullPathOrASecretFromAProblem() {
        for leak in ChatCoreTests.leaks {
            // A file name cannot hold a slash, a service ID can hold anything.
            let issues = ChatDefinitionIssues(local: [issue(.invalidPlist, agents + "/" + (leak.text.contains("/") ? "plain" : leak.text) + ".plist", id: "gui/501/" + leak.text)])
            let text = ChatInstructionsBuilder.instructions(board: board(issues: issues), selected: nil, home: home)
            for secret in leak.secrets { XCTAssertFalse(text.contains(secret), "‘\(secret)’ survived in the instructions for a problem named ‘\(leak.text)’") }
            XCTAssertFalse(text.contains("/Users/"))
        }
    }

    // MARK: The tool

    func lookup(_ issues: [DefinitionIssue]) -> ChatDefinitionIssueLookup { ChatDefinitionIssueLookup(ChatDefinitionIssues(local: issues)) }

    func answer(_ issues: [DefinitionIssue], kind: String? = nil, query: String? = nil) -> String {
        let tool = lookup(issues)
        return tool.render(tool.search(kind: kind, query: query, home: home), kind: kind, query: query, home: home)
    }

    func testWithNoArgumentsTheToolListsTheProblemsWithKindFileServiceAndTheAppsOwnMessage() {
        let text = answer(five)
        XCTAssertTrue(text.contains("정의 확인 필요 5개 · 빈 정의 파일 2개"))
        XCTAssertTrue(text.contains("- plist 형식 오류 · 내 LaunchAgents/dev.example.broken.plist"))
        XCTAssertTrue(text.contains("같은 Label 중복 · 공용 LaunchAgents/dev.example.sync.plist · gui/501/dev.example.sync"))
        XCTAssertTrue(text.contains(DefinitionIssue(kind: .invalidPlist, path: "").message), "the message the app shows for that kind")
        XCTAssertTrue(text.contains("조건에 맞는 7개를 모두 표시"))
        XCTAssertTrue(text.contains("고치거나 지우는 기능은 없습니다"))
        XCTAssertFalse(text.contains("/Users/"))
        XCTAssertTrue(text.contains("읽기 권한 부족 · 공용 LaunchDaemons/dev.example.locked.plist"))
        XCTAssertFalse(text.contains("/Library"), "no path, so the answer is not rewritten to ‘[경로 생략]’")
    }

    func testTheToolNarrowsByKindAndByText() {
        let duplicates = answer(five, kind: "중복")
        XCTAssertTrue(duplicates.contains("조건에 맞는 2개"))
        XCTAssertFalse(duplicates.contains("broken.plist"))
        XCTAssertTrue(answer(five, kind: "빈 정의").contains("dev.example.empty.plist"))
        XCTAssertFalse(answer(five, kind: "빈 정의").contains("broken.plist"))
        let warnings = answer(five, kind: "정의 확인 필요")
        XCTAssertTrue(warnings.contains("조건에 맞는 5개"), "the banner's own words pick its group")
        XCTAssertFalse(warnings.contains("empty.plist"))
        let byName = answer(five, query: "LOCKED")
        XCTAssertTrue(byName.contains("조건에 맞는 1개"))
        XCTAssertTrue(byName.contains("dev.example.locked.plist"))
        XCTAssertTrue(answer(five, kind: "중복", query: "gui/501").contains("조건에 맞는 2개"), "the service ID is searched too")
    }

    func testTheToolSaysWhenNothingMatchesWhenTheKindIsUnknownAndWhenThereIsNoProblem() {
        XCTAssertTrue(answer(five, query: "nothing-like-it").contains("조건에 맞는 문제가 없습니다"))
        let unknown = answer(five, kind: "존재하지않는종류")
        XCTAssertTrue(unknown.contains("라는 종류는 없습니다"))
        XCTAssertTrue(unknown.contains("있는 종류:"))
        XCTAssertTrue(unknown.contains("같은 Label 중복"))
        XCTAssertTrue(answer([]).contains("이 Mac에는 정의 파일 문제가 없습니다"))
    }

    func testTheToolReturnsAtMostTenAndSaysHowManyMatched() {
        let many = (0..<25).map { issue(.invalidPlist, agents + "/dev.example.job\($0).plist") }
        let tool = lookup(many)
        let result = tool.search(kind: nil, query: nil, home: home)
        XCTAssertEqual(result.matches.count, 10)
        XCTAssertEqual(ChatDefinitionIssueLookup.limit, 10)
        XCTAssertEqual(result.total, 25)
        XCTAssertTrue(tool.render(result, kind: nil, query: nil, home: home).contains("25개 중"))
    }

    func testTheToolOutputIsBoundedAndNeverCarriesAPathOrASecret() {
        let kinds = DefinitionIssue.Kind.allCases
        let big = (0..<40).map { issue(kinds[$0 % kinds.count], agents + "/" + String(repeating: "f", count: 90) + "\($0).plist", id: "gui/501/" + String(repeating: "i", count: 80)) }
        let text = answer(big)
        XCTAssertLessThanOrEqual(text.count, ChatDefinitionIssueLookup.maxOutputCharacters)
        XCTAssertTrue(text.contains("정의 확인 필요"), "the counts survive the squeeze")
        for leak in ChatCoreTests.leaks {
            let one = [issue(.invalidPlist, agents + "/" + (leak.text.contains("/") ? "plain" : leak.text) + ".plist", id: "gui/501/" + leak.text)]
            let withLeak = answer(one)
            for secret in leak.secrets { XCTAssertFalse(withLeak.contains(secret), "‘\(secret)’ survived in the tool result for ‘\(leak.text)’") }
            let echoed = answer(one, kind: leak.text, query: leak.text)
            for secret in leak.secrets { XCTAssertFalse(echoed.contains(secret), "‘\(secret)’ survived in the echoed arguments ‘\(leak.text)’") }
            XCTAssertFalse(withLeak.contains("/Users/"))
        }
    }

    func testTheToolNamesAFolderOutsideTheScannedOnesOnlyAsOther() {
        let text = answer([issue(.invalidPlist, "/private/tmp/secret-project/x.plist"), issue(.invalidPlist, home + "/Documents/x/y.plist")])
        XCTAssertFalse(text.contains("secret-project"))
        XCTAssertFalse(text.contains("Documents"))
        XCTAssertFalse(text.contains("/private"))
        XCTAssertTrue(text.contains("그 밖의 폴더/x.plist"))
    }

    func testAScopeOfOneRemoteServerAnswersThatThisMacsFilesAreNotInIt() {
        let remote = ChatDefinitionIssueLookup(ChatDefinitionIssues(local: nil, remotes: [.init(name: "Studio", warnings: 2, empty: 1)]))
        let text = remote.render(remote.search(kind: nil, query: nil, home: home), kind: nil, query: nil, home: home)
        XCTAssertTrue(text.contains("원격 서버라 이 Mac의 정의 파일 정보가 없습니다"))
        XCTAssertTrue(text.contains("Studio 확인 필요 2개"))
        XCTAssertFalse(text.contains("이 Mac에는 정의 파일 문제가 없습니다"))
    }

    func testRemoteCountsAreAddedToTheToolAnswerAsCountsOnly() {
        let issues = ChatDefinitionIssues(local: five, remotes: [.init(name: "Studio", warnings: 2, empty: 0)], unknownRemotes: 1)
        let tool = ChatDefinitionIssueLookup(issues)
        let text = tool.render(tool.search(kind: nil, query: nil, home: home), kind: nil, query: nil, home: home)
        XCTAssertTrue(text.contains("원격 서버는 개수만 있습니다: Studio 확인 필요 2개"))
        XCTAssertTrue(text.contains("원격 1대는 확인하지 못함"))
    }

    // MARK: The attention summary

    func testTheSummaryInputGetsOneLineWithTheCountsAndNoList() {
        let request = ExplainPromptBuilder.attentionRequest(AttentionSelector.select(mixed, definitionIssues: DefinitionIssueCounts(five)), home: home)
        let lines = request.prompt.components(separatedBy: "\n").filter { $0.contains("정의 파일 문제") }
        XCTAssertEqual(lines, ["- 정의 파일 문제(서비스 실행 실패와 별개, 목록 없음): 정의 확인 필요 5개 · 빈 정의 파일 2개"])
        XCTAssertFalse(request.prompt.contains("plist"))
        XCTAssertFalse(request.prompt.contains("dev.example.broken"))
    }

    func testTheSummaryInputHasNoLineWhenThereAreNoProblemsToSay() {
        for counts in [DefinitionIssueCounts(warnings: 0, empty: 0), DefinitionIssueCounts([])] {
            let request = ExplainPromptBuilder.attentionRequest(AttentionSelector.select(mixed, definitionIssues: counts), home: home)
            XCTAssertFalse(request.prompt.contains("정의 파일 문제"), "a line of zeros would invite a recommendation to check files that have no problem")
        }
        let onlyNotes = ExplainPromptBuilder.attentionRequest(AttentionSelector.select(mixed, definitionIssues: DefinitionIssueCounts(warnings: 0, empty: 2)), home: home)
        XCTAssertTrue(onlyNotes.prompt.contains("정의 확인 필요 0개 · 빈 정의 파일 2개"), "any count above zero is still said")
        XCTAssertTrue(ExplainPromptBuilder.attentionInstructions.contains("정의 파일 문제'가 있으면"), "the guideline is conditioned on the fact being there")
    }

    func testTheSummaryInputHasNoSuchLineWhenTheScopeHasNoLocalMac() {
        let request = ExplainPromptBuilder.attentionRequest(AttentionSelector.select(mixed), home: home)
        XCTAssertFalse(request.prompt.contains("정의 파일 문제"))
    }

    func testTheSummaryAlsoLearnsToKeepTheCountOutOfItsOverview() {
        XCTAssertTrue(ExplainPromptBuilder.attentionInstructions.contains("정의 파일 문제"))
        XCTAssertTrue(ExplainPromptBuilder.attentionInstructions.contains("숫자 없이"))
        XCTAssertTrue(DefinitionIssueCounts(five) == DefinitionIssueCounts(warnings: 5, empty: 2))
    }
}
