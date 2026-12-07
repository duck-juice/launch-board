import XCTest
@testable import LaunchBoardCore

/// The lookup tool's optional `server` argument: several services of one label on several servers come back in short lines, and naming
/// one server brings back that service with all its facts. Every name is invented. No model is called.
final class ChatLookupServerTests: XCTestCase {
    let home = "/Users/example"

    func entry(_ server: String, id: String, domain: String = "gui/501", label: String = "dev.example.atlas", name: String = "Atlas API") -> ChatLookupEntry {
        let facts = ExplainFacts(label: label, domain: domain, sourceKind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있고 서드파티 개발자 서명입니다.",
                                 appName: "Sync Studio", signature: .thirdParty, state: .failed, termination: .exitCode(78), hasPID: false,
                                 definition: ExplainDefinitionSummary(runAtLoad: true, keepAlive: .conditional(["SuccessfulExit"])))
        return ChatLookupEntry(id: id, label: label, name: name, server: server, facts: facts)
    }

    /// The same label on this Mac, and on two servers that are both called Studio.
    var three: ChatServiceLookup {
        ChatServiceLookup([entry("이 Mac", id: "local|gui/501/dev.example.atlas"),
                           entry("Studio (ID 1a2b3c4d)", id: "1A2B3C4D-0000-4000-8000-000000000001|gui/501/dev.example.atlas"),
                           entry("Studio (ID 5e6f7a8b)", id: "5E6F7A8B-0000-4000-8000-000000000002|gui/501/dev.example.atlas")])
    }

    /// How the signature reads in a line of facts. (The word "서명" alone is also in the hint line.)
    var signature: String { "서명 " + ExplainSignature.thirdParty.phrase }

    func ask(_ lookup: ChatServiceLookup, server: String?) -> (result: ChatServiceLookup.Result, text: String) {
        let result = lookup.search("atlas", server: server, home: home)
        return (result, lookup.render(result, query: "atlas", server: server, home: home))
    }

    func testWithoutAServerSeveralMatchesComeBackShortAndSayHowToGetTheRest() {
        let answer = ask(three, server: nil)
        XCTAssertEqual(answer.result.total, 3)
        XCTAssertFalse(answer.text.contains(signature), "the long fields are left out")
        XCTAssertTrue(answer.text.contains("server 인자"), "and the answer says how to get them: \(answer.text)")
    }

    func testNamingAServerByNameBringsBackThatServiceWithAllItsFacts() {
        let answer = ask(three, server: "이 Mac")
        XCTAssertEqual(answer.result.total, 1)
        XCTAssertTrue(answer.text.contains("서버 이 Mac"))
        XCTAssertTrue(answer.text.contains(signature), "a single match has its whole line: \(answer.text)")
        XCTAssertTrue(answer.text.contains("근거"))
        XCTAssertTrue(answer.text.contains("조회(서버 ‘이 Mac’)"), "the header says which server it was asked for")
        XCTAssertFalse(answer.text.contains("server 인자"), "the hint is for answers that were cut short")
    }

    func testTheIDOfTheServerAsTheModelWasShownItNamesOneOfTwoServersOfTheSameName() {
        let byLabelText = ask(three, server: "ID 1a2b3c4d")
        XCTAssertEqual(byLabelText.result.matches.map(\.server), ["Studio (ID 1a2b3c4d)"])
        let byID = ask(three, server: "5e6f7a8b")
        XCTAssertEqual(byID.result.matches.map(\.server), ["Studio (ID 5e6f7a8b)"], "the start of the ID, as it is printed in the label")
        let byFullLabel = ask(three, server: "Studio (ID 5e6f7a8b)")
        XCTAssertEqual(byFullLabel.result.matches.map(\.server), ["Studio (ID 5e6f7a8b)"])
        XCTAssertTrue(byFullLabel.text.contains(signature))
    }

    func testTheNameOfTwoServersOfOneNameAloneStillFindsBothAndTheIDTellsThemApart() {
        let answer = ask(three, server: "studio")
        XCTAssertEqual(answer.result.total, 2, "case does not matter, and both Studios are there")
        XCTAssertFalse(answer.text.contains("server 인자") && answer.text.contains("조회(서버"), "no hint when a server was named")
    }

    /// One server's name is the start of another's: "Studio" and "Studio Backup", each with the service. Neither label carries an ID, because
    /// the names differ.
    var studios: ChatServiceLookup {
        ChatServiceLookup([entry("Studio", id: "1A2B3C4D-0000-4000-8000-000000000001|gui/501/dev.example.atlas"),
                           entry("Studio Backup", id: "5E6F7A8B-0000-4000-8000-000000000002|gui/501/dev.example.atlas")])
    }

    func testAServerNameThatIsExactlyOneServersNameNamesOnlyThatServerEvenWhenAnotherNameStartsWithIt() {
        XCTAssertEqual(ask(studios, server: "Studio").result.matches.map(\.server), ["Studio"])
        XCTAssertEqual(ask(studios, server: "studio").result.matches.map(\.server), ["Studio"], "case does not matter")
        XCTAssertEqual(ask(studios, server: "  ‘Studio’ ").result.matches.map(\.server), ["Studio"], "quotes and blanks around the name do not matter")
        XCTAssertEqual(ask(studios, server: "Studio Backup").result.matches.map(\.server), ["Studio Backup"])
    }

    func testAPartOfAServerNameStillFindsEveryServerThatHasItWhenNoServerIsCalledThat() {
        XCTAssertEqual(ask(studios, server: "Backup").result.matches.map(\.server), ["Studio Backup"])
        XCTAssertEqual(ask(studios, server: "stu").result.matches.map(\.server), ["Studio", "Studio Backup"])
    }

    func testTheExactNameIsTheNameWithoutTheIDPartOfTheLabel() {
        // Two Studios and a Studio Backup: "Studio" is the name of the first two, whose labels have the ID, and is not the name of the third.
        let lookup = ChatServiceLookup(three.entries + [entry("Studio Backup", id: "9C9C9C9C-0000-4000-8000-000000000003|gui/501/dev.example.atlas")])
        XCTAssertEqual(ask(lookup, server: "Studio").result.matches.map(\.server), ["Studio (ID 1a2b3c4d)", "Studio (ID 5e6f7a8b)"])
        XCTAssertEqual(ask(lookup, server: "ID 5e6f7a8b").result.matches.map(\.server), ["Studio (ID 5e6f7a8b)"], "a part of the label is still a part")
    }

    func testTheExactNameIsJudgedAmongAllServersNotOnlyAmongThoseThatHaveTheService() {
        // Studio has another service and none named atlas; Studio Backup has atlas. Asking for atlas on "Studio" finds nothing: it does not
        // fall through to the server whose name only starts the same.
        let lookup = ChatServiceLookup([entry("Studio", id: "1A2B3C4D-0000-4000-8000-000000000001|gui/501/dev.example.other", label: "dev.example.other", name: "Other Job"),
                                        entry("Studio Backup", id: "5E6F7A8B-0000-4000-8000-000000000002|gui/501/dev.example.atlas")])
        XCTAssertEqual(ask(lookup, server: "Studio").result.total, 0)
        XCTAssertEqual(ask(lookup, server: "Studio Backup").result.total, 1)
    }

    func testTheIDPrefixOfARowIDAlsoNamesTheServerWhenItsLabelHasNoID() {
        let lookup = ChatServiceLookup([entry("Studio", id: "1A2B3C4D-0000-4000-8000-000000000001|gui/501/dev.example.atlas"), entry("Lab", id: "5E6F7A8B-0000-4000-8000-000000000002|gui/501/dev.example.atlas")])
        XCTAssertEqual(ask(lookup, server: "1a2b3c4d").result.matches.map(\.server), ["Studio"])
    }

    func testAServerThatHasNoSuchServiceSaysSoAndNamesWhatWasAsked() {
        let answer = ask(three, server: "Lab")
        XCTAssertEqual(answer.result.total, 0)
        XCTAssertTrue(answer.text.contains("일치하는 서비스가 없습니다"))
        XCTAssertTrue(answer.text.contains("서버 ‘Lab’"), answer.text)
    }

    func testABlankServerIsNoServerAndTheServerTextIsCleaned() {
        XCTAssertEqual(ask(three, server: "   ").result.total, 3)
        XCTAssertEqual(ask(three, server: "").result.total, 3)
        let leaky = ask(three, server: "Lab TOKEN=abc123456789")
        XCTAssertFalse(leaky.text.contains("abc123456789"))
    }

    func testTheServerFilterAppliesToTheFallbackSearchByLongWordsToo() {
        // A whole sentence does not sit inside one label; its long words are searched, and only on the server that was named.
        let lookup = three
        let result = lookup.search("dev.example.atlas 서비스 뭐야", server: "5e6f7a8b", home: home)
        XCTAssertEqual(result.matches.map(\.server), ["Studio (ID 5e6f7a8b)"])
    }
}
