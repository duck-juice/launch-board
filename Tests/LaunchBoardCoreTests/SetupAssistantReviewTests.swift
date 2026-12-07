import XCTest
@testable import LaunchBoardCore

/// D-0025, second round (the independent review of 2026-10-19, Medium 1·2·3·4·5·6): what the assistant strips from names, how the whole
/// request is held to the window, how servers and domains are told apart, what a fingerprint is, whether the scope was observed, and what the
/// detail pane says of a port. Names, paths and hosts are invented. No model is called.
final class SetupAssistantReviewTests: XCTestCase {
    let home = "/Users/example"

    func candidate(_ label: String, kind: ServiceSourceKind = .launched, server: String = "이 Mac", token: String = "local", domain: String = "gui/501",
                   state: RunState = .running, hasPID: Bool = true, ports: [Int]? = nil, appName: String? = nil, facts: SetupLocalFacts? = nil) -> SetupCandidate {
        SetupCandidate(key: token + "|" + domain + "/" + label, label: label, domain: domain, serverName: server, isLocalServer: token == "local", kind: kind,
                       appName: appName, state: state, hasPID: hasPID, ports: ports, local: facts)
    }

    // MARK: 1. Names that carry a place

    func testAHomeRelativePathAndAUrlInANameAreRemovedWholeNotJustTheHomeFolder() {
        let path = SetupSanitizer.clean("/Users/example/private-folder/work.py", home: home)
        XCTAssertEqual(path, SetupSanitizer.pathMark)
        for text in ["~/private-folder/work.py", "~bob/private-folder/work.py", "open ~/Documents/secret plan.txt now"] {
            let cleaned = SetupSanitizer.clean(text, home: home)
            XCTAssertFalse(cleaned.contains("private-folder"), cleaned)
            XCTAssertFalse(cleaned.contains("Documents"), cleaned)
            XCTAssertTrue(cleaned.contains(SetupSanitizer.pathMark), cleaned)
        }
        XCTAssertEqual(SetupSanitizer.clean("open ~/Documents/secret plan.txt now", home: home), "open [경로 생략] plan.txt now", "a path ends at a space")
    }

    func testAUrlLosesItsSchemeHostCredentialsAndPath() {
        for url in ["https://synthetic-host.example/work", "http://user:pw@host.example:8080/a?b=c#d", "ssh://build.example.invalid", "HTTPS://Synthetic-Host.Example/Work",
                    "//host.example/share/folder"] {
            let cleaned = SetupSanitizer.clean("sync " + url + " daily", home: home)
            XCTAssertEqual(cleaned, "sync \(SetupSanitizer.urlMark) daily", url)
        }
    }

    func testNamesThatMerelyLookAlikeAreLeftAlone() {
        for text in ["com.example.sync", "dev.example.job-2", "vector-0.57.0", "node_exporter", "100% ready ~ almost", "~", "a~b", "TCP/UDP", "10/20", "서비스 이름", "tilde~5/x".replacingOccurrences(of: "tilde~5/x", with: "tilde")] {
            XCTAssertEqual(SetupSanitizer.clean(text, home: home), text, text)
        }
        XCTAssertEqual(SetupSanitizer.scrub("~"), "~")
    }

    func testTheRequestCarriesNoPathOrHostFromAnyField() {
        let hostile = candidate("/Users/example/private-folder/work.py", kind: .appInstalled, appName: "https://synthetic-host.example/work",
                                facts: SetupLocalFacts(program: "~/secret/run.sh", interpreter: "//host.example/x", definitionFolder: "…/folder"))
        let plain = candidate("dev.example.ok")
        let request = SetupAssistantPrompt.request(for: [hostile, plain], home: home)
        for leak in ["private-folder", "work.py", "synthetic-host", "host.example", "secret", "run.sh", home] {
            XCTAssertFalse(request.prompt.contains(leak), "‘\(leak)’ reached the model: \(request.prompt)")
        }
        let line = request.prompt.components(separatedBy: "\n")[1]
        XCTAssertEqual(line.components(separatedBy: " | ").count, 7, "a mark does not add a column: \(line)")
        XCTAssertTrue(request.prompt.contains("dev.example.ok"), "an ordinary name passes")
    }

    func testWhatTheModelWritesBackIsScrubbedToo() {
        let asked = SetupAssistantPrompt.request(for: [candidate("dev.example.a"), candidate("dev.example.b")], home: home)
        let notes = SetupAssistantPrompt.notes(from: [
            SetupSuggestionDraft(serviceID: "C1", explanation: "~/projects/private/run.sh를 실행하는 서비스로 보입니다.", suggestion: .mine, reason: "https://host.example/x 주소"),
            SetupSuggestionDraft(serviceID: "C2", explanation: "/Users/example/projects/other/a.py를 실행하는 서비스로 보입니다.", suggestion: .unsure, reason: "")], for: asked, home: home)
        for note in notes.values {
            for leak in ["projects", "private", "host.example", "run.sh", "a.py"] {
                XCTAssertFalse(note.explanation.contains(leak) || note.reason.contains(leak), "‘\(leak)’ in \(note)")
            }
        }
        XCTAssertEqual(notes.count, 2, "the sentence is still shown, only the place is not")
    }

    // MARK: 2. The whole request against the window

    func testTheWholeRequestMustFitTheWindowWithTheLongestAnswerReservedAndTheLimitIsExact() {
        let room = SetupBudget.windowTokens - SetupBudget.outputTokens
        XCTAssertTrue(SetupBudget.fits(instructions: 352, prompt: 1_442, schema: 351))
        XCTAssertTrue(SetupBudget.fits(instructions: 352, prompt: room - 352 - 351, schema: 351), "to the last token")
        XCTAssertFalse(SetupBudget.fits(instructions: 352, prompt: room - 352 - 351 + 1, schema: 351), "one more does not")
        XCTAssertFalse(SetupBudget.fits(instructions: 352, prompt: 3_020, schema: 351), "the measured rare-syllable batch (4,171 with the answer)")
        XCTAssertFalse(SetupBudget.fits(instructions: 100, prompt: 100, schema: 100, window: 1_000), "a smaller window is honoured")
        XCTAssertTrue(SetupBudget.fits(instructions: 352, prompt: 1_442, schema: 351, window: 100_000), "a larger one is not trusted past the 4,096 the design is for")
    }

    /// The text of the review's synthetic configuration: rare Hangul syllables, two at a time apart by spaces.
    func rareSpaced(_ length: Int, salt: Int = 0) -> String {
        let syllables = ["쀍", "꿿", "쌰", "퉤", "뙗", "돐", "쏅", "쌹", "뙇", "뿧", "뛄", "뾟", "꽵"]
        var out = ""
        var index = salt
        while out.count < length {
            out += syllables[index % syllables.count] + syllables[(index + 1) % syllables.count] + " "
            index += 3
        }
        return String(out.prefix(length))
    }

    func rareBatch(_ count: Int) -> [SetupCandidate] {
        (0..<count).map { index in
            candidate(rareSpaced(80, salt: index), kind: .appInstalled, state: .failed, ports: [8080, 8081, 8082, 8083], appName: rareSpaced(60, salt: index + 1),
                      facts: SetupLocalFacts(program: rareSpaced(40, salt: index + 2), interpreter: "python3", programRoot: "~", programDepth: 3, definitionFolder: "…/" + rareSpaced(37, salt: index + 3)))
        }
    }

    func testWithoutATokenCountTheByteBoundTurnsATenOfRareSyllablesIntoTwoFivesAndLeavesOrdinaryNamesAlone() {
        let ten = SetupAssistantPrompt.request(for: rareBatch(10), home: home)
        XCTAssertFalse(SetupBudget.conservativelyFits(ten), "ten lines of rare syllables take a token a byte: 3,020 measured")
        for half in SetupBatching.halves(rareBatch(10)).map({ [$0.0, $0.1] }) ?? [] {
            XCTAssertEqual(half.count, 5)
            XCTAssertTrue(SetupBudget.conservativelyFits(SetupAssistantPrompt.request(for: half, home: home)), "five of them fit")
        }
        // The first batch of a real Mac (names invented in the same shape): Latin labels, Korean state and folder words.
        let ordinary = (0..<10).map { candidate("com.example.service-\($0)-agent", state: .running, ports: [8080], facts: SetupLocalFacts(program: "worker-\($0).py", interpreter: "python3", programRoot: "~", programDepth: 2, definitionFolder: "~/Library/LaunchAgents")) }
        XCTAssertTrue(SetupBudget.conservativelyFits(SetupAssistantPrompt.request(for: ordinary, home: home)), "an ordinary batch is not split on an older system")
    }

    func testTheByteBoundIsAboveTheEstimateForTheMeasuredWorstCasesAndTheEstimateIsNotTheOnlyGuard() {
        // Measured on macOS 27.0.1: the rare-syllable batch is 1,478 by `ChatTokenEstimate` and 3,020 by the system. The byte bound is above
        // the real count; the estimate is below it, which is why the estimate alone cannot hold the window.
        let request = SetupAssistantPrompt.request(for: rareBatch(10), home: home)
        let estimate = ChatTokenEstimate.tokens(request.instructions) + ChatTokenEstimate.tokens(request.prompt)
        let bound = SetupBudget.instructionTokensBound + SetupBudget.conservativeTokens(request.prompt)
        XCTAssertGreaterThan(bound, 3_020)
        XCTAssertLessThan(estimate, bound)
        XCTAssertEqual(SetupBudget.conservativeTokens(""), 2)
        XCTAssertEqual(SetupBudget.conservativeTokens("가"), 5, "a Hangul syllable is three bytes")
        XCTAssertEqual(SetupBudget.conservativeTokens("abc"), 5)
    }

    func testAFixedRuleHalvesABatchTheFirstHalfTheLarger() throws {
        let rows = (0..<10).map { candidate("dev.example.job\($0)") }
        let (a, b) = try XCTUnwrap(SetupBatching.halves(rows))
        XCTAssertEqual([a.count, b.count], [5, 5])
        XCTAssertEqual(a + b, rows, "order and content are kept")
        let five = try XCTUnwrap(SetupBatching.halves(Array(rows.prefix(5))))
        XCTAssertEqual([five.0.count, five.1.count], [3, 2])
        let two = try XCTUnwrap(SetupBatching.halves(Array(rows.prefix(2))))
        XCTAssertEqual([two.0.count, two.1.count], [1, 1])
        XCTAssertNil(SetupBatching.halves([rows[0]]), "one service has nothing left to halve")
        XCTAssertNil(SetupBatching.halves([]))
    }

    // MARK: 3. Servers and domains

    func testTwoServersOfOneNameAreToldApartByANumberThatIsNotTheirIDAndOtherNamesAreLeftAlone() {
        let rows = [candidate("a", server: "Studio", token: "D3E0A000-0000-4000-8000-000000000002"), candidate("a", server: "Studio", token: "9F000000-0000-4000-8000-000000000001"),
                    candidate("a", server: "이 Mac", token: "local"), candidate("a", server: "Mini", token: "11111111-0000-4000-8000-000000000003")]
        let titles = SetupCandidates.serverTitles(rows)
        XCTAssertEqual(titles["9F000000-0000-4000-8000-000000000001"], "Studio (서버 1)", "by token, a fixed order")
        XCTAssertEqual(titles["D3E0A000-0000-4000-8000-000000000002"], "Studio (서버 2)")
        XCTAssertEqual(titles["local"], "이 Mac")
        XCTAssertEqual(titles["11111111-0000-4000-8000-000000000003"], "Mini")
        XCTAssertFalse(titles.values.contains { $0.contains("D3E0A000") || $0.contains("9F000000") }, "no ID is shown")
        XCTAssertEqual(SetupCandidates.serverTitles(rows.reversed()), titles, "the numbers do not depend on the order of the rows")
    }

    func testThisMacComesFirstWhenARemoteServerHasItsName() {
        let rows = [candidate("a", server: "이 Mac", token: "ZZZ-remote"), candidate("a", server: "이 Mac", token: "local")]
        let titles = SetupCandidates.serverTitles(rows)
        XCTAssertEqual(titles["local"], "이 Mac (서버 1)")
        XCTAssertEqual(titles["ZZZ-remote"], "이 Mac (서버 2)")
    }

    func testTheServerTokenIsTheKeysFirstPart() {
        XCTAssertEqual(candidate("a", token: "local").serverToken, "local")
        XCTAssertEqual(candidate("a", token: "D3E0A000-0000-4000-8000-000000000002").serverToken, "D3E0A000-0000-4000-8000-000000000002")
    }

    // MARK: 4. Fingerprint

    func testTheFingerprintFollowsSourceStateExitPortsAndPidAndNothingElse() {
        let base = candidate("dev.example.a", state: .running, ports: [8080], appName: "Sync Studio")
        XCTAssertEqual(base.fingerprint, candidate("dev.example.a", state: .running, ports: [8080], appName: "Sync Studio").fingerprint)
        var other = base; other.kind = .appInstalled
        XCTAssertNotEqual(base.fingerprint, other.fingerprint, "source")
        other = base; other.state = .failed; other.hasPID = false; other.termination = .exitCode(78)
        XCTAssertNotEqual(base.fingerprint, other.fingerprint, "state")
        var codes = other; codes.termination = .exitCode(1)
        XCTAssertNotEqual(other.fingerprint, codes.fingerprint, "how it ended")
        other = base; other.ports = [8080, 9090]
        XCTAssertNotEqual(base.fingerprint, other.fingerprint, "ports")
        other = base; other.ports = nil
        XCTAssertNotEqual(base.fingerprint, other.fingerprint, "not observable is not none")
        other = base; other.appName = "Other"; other.homebrew = true
        XCTAssertNotEqual(base.fingerprint, other.fingerprint, "the installing app and the Homebrew mark")
        other = base; other.evidence = "another sentence"; other.serverName = "Renamed"; other.current = false
        XCTAssertEqual(base.fingerprint, other.fingerprint, "wording, a server's name and freshness are not what a sentence was made from")
    }

    // MARK: 5. Observation

    func testAnObservationIsClearOnlyWhenEveryServerOfTheScopeWasObserved() {
        XCTAssertEqual(SetupObservation.summarize([]), SetupObservation())
        XCTAssertEqual(SetupObservation.summarize([.init(name: "이 Mac", status: .fresh), .init(name: "Studio", status: .fresh)]), SetupObservation())
        let loading = SetupObservation.summarize([.init(name: "이 Mac", status: .loading), .init(name: "Studio", status: .fresh)])
        XCTAssertTrue(loading.loading)
        XCTAssertTrue(loading.problems.isEmpty)
        let mixed = SetupObservation.summarize([.init(name: "이 Mac", status: .fresh), .init(name: "Mini", status: .lastObservation("연결할 수 없음")),
                                                 .init(name: "Lab", status: .unavailable("신뢰 확인 필요"))])
        XCTAssertFalse(mixed.loading)
        XCTAssertEqual(mixed.problems, ["Mini: 연결할 수 없음 — 지난 관측만 있어 현재 목록이 아닐 수 있습니다", "Lab: 신뢰 확인 필요 — 서비스 목록을 확인하지 못했습니다"])
    }

    // MARK: 6. Ports

    func testTheDetailPaneChecksNotObservedBeforeNotRunning() {
        // A system-domain definition is not observed: unknown state, and no PID because nothing was looked at.
        XCTAssertEqual(candidate("a", state: .unknown, hasPID: false).portDetail, "확인할 수 없음")
        XCTAssertEqual(candidate("a", state: .unknown, hasPID: true, ports: [80]).portDetail, "확인할 수 없음")
        XCTAssertEqual(candidate("a", state: .stopped, hasPID: false).portDetail, "실행 중이 아님")
        XCTAssertEqual(candidate("a", state: .waiting, hasPID: false).portDetail, "실행 중이 아님")
        XCTAssertEqual(candidate("a", state: .running, hasPID: true, ports: nil).portDetail, "확인할 수 없음")
        XCTAssertEqual(candidate("a", state: .running, hasPID: true, ports: []).portDetail, "관측된 포트 없음")
        XCTAssertEqual(candidate("a", state: .running, hasPID: true, ports: [80, 443]).portDetail, "80, 443")
    }
}
