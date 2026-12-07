import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// D-0023 on the board's side: the sidebar filter and count, the menu bar and the app menu count "주의 필요" by the one rule of
/// `AttentionSelector`, and the chat is given the banner's definition-file problems. Synthetic data only (the demo board and invented rows).
@MainActor
final class AttentionUnifyUITests: XCTestCase {
    func makeModel() throws -> (BoardModel, cleanup: () -> Void) {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        return (model, { defaults.removePersistentDomain(forName: suite) })
    }

    func row(_ model: BoardModel, _ label: String, state: RunState = .running, exit: Int = 0, kind: ServiceSourceKind = .launched, evidence: String = "", current: Bool = true) -> BoardRow {
        let runtime = RuntimeEntry(pid: state == .running ? 4242 : nil, exit: exit)
        let service = Service(label: label, domain: "gui/501", runtime: runtime)
        XCTAssertEqual(service.state, state, "the invented row is in the state the test says")
        return BoardRow(id: "local|gui/501/\(label)", server: model.localRef, service: service, provenance: ServiceProvenance(kind: kind, evidence: evidence), metrics: nil,
                        observedAt: nil, current: current)
    }

    // MARK: One rule

    func testTheFilterTakesTheFourGroupsOnAFreshFeedAndNothingElse() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let cases: [(BoardRow, Bool, String)] = [
            (row(model, "a.failed", state: .failed, exit: 78), true, "failed"),
            (row(model, "a.restarted", state: .running, exit: 1), true, "running with an abnormal last exit (restart trace)"),
            (row(model, "a.badsignature", kind: .unclassified, evidence: "실행 파일 서명이 유효하지 않아 판단하지 않았습니다."), true, "invalid signature"),
            (row(model, "a.unclassified", kind: .unclassified), true, "unclassified"),
            (row(model, "a.fine", kind: .launched), false, "running, classified"),
            (row(model, "a.app", state: .failed, exit: 78, current: false), false, "failed but on a stale feed"),
            (row(model, "a.staleunclassified", kind: .unclassified, current: false), false, "unclassified but on a stale feed"),
        ]
        for (item, expected, name) in cases {
            XCTAssertEqual(model.inFilter(item, "주의 필요"), expected, name)
            XCTAssertEqual(item.needsAttention, expected, name)
            XCTAssertEqual(item.needsAttention, AttentionSelector.select([item.attentionCandidate]).candidateCount == 1, "\(name): the same answer as the selector the chat and the summary use")
        }
    }

    func testTheSidebarCountTheListTheMenuBarAndTheAppMenuAreOneNumber() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        for scope in [ServerScope.all, .server(BoardModel.localDescriptorID)] + model.remotes.map({ ServerScope.server($0.id) }) {
            model.selectServer(scope)
            model.filter = "주의 필요"
            let sidebar = model.scopedRows.filter(\.needsAttention).count
            let summary = AttentionSelector.select(model.scopedRows.map(\.attentionCandidate)).candidateCount
            XCTAssertEqual(model.visible.count, sidebar, "the list under the filter has as many rows as the sidebar says (\(scope))")
            XCTAssertEqual(sidebar, summary, "…and as many as the summary and the chat count (\(scope))")
        }
        let services = AttentionSelector.select(model.rows.map(\.attentionCandidate)).candidateCount
        XCTAssertEqual(model.attention - model.attentionServers, services, "the app menu's ‘서비스 N개’ and the menu bar are the selector's total")
        XCTAssertEqual(model.attention, services + model.attentionServers)
    }

    func testTheDemoBoardCountsMoreThanItsFailuresAndDropsTheStaleServer() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let failedOnFreshFeeds = model.rows.filter { $0.current && $0.service.state == .failed }.count
        let counted = model.rows.filter(\.needsAttention)
        XCTAssertGreaterThan(counted.count, failedOnFreshFeeds, "restart traces and unclassified services are in ‘주의 필요’ now, as the chat always counted them")
        XCTAssertTrue(counted.allSatisfy(\.current))
        let stale = model.rows.filter { !$0.current }
        XCTAssertFalse(stale.isEmpty, "the demo has a Mac whose feed has dropped")
        XCTAssertTrue(stale.allSatisfy { !model.inFilter($0, "주의 필요") }, "a last observation is not today's state")
        XCTAssertTrue(model.attention > 0)
    }

    func testTheMenuBarIconFollowsTheSameNumber() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        XCTAssertTrue(MenuBarIcon.image(attention: model.attention > 0) === MenuBarIcon.attention)
    }

    // MARK: Definition problems in the chat

    func testTheChatSeesTheBannersProblemsOfTheScope() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        XCTAssertEqual(model.warning, "정의 확인 필요 5개 · 빈 정의 파일 2개 · 서비스 정의 없음", "the demo banner")
        model.selectServer(.server(BoardModel.localDescriptorID))
        var issues = ChatContext.make(model: model).board.definitionIssues
        XCTAssertEqual(issues.local?.count, 7)
        XCTAssertEqual(issues.warningCount, 5)
        XCTAssertTrue(issues.remotes.isEmpty, "the chat of this Mac's scope counts no remote server")
        XCTAssertEqual(issues.unknownRemotes, 0)

        model.selectServer(.all)
        issues = ChatContext.make(model: model).board.definitionIssues
        XCTAssertEqual(issues.local?.count, 7)
        XCTAssertEqual(issues.remotes.count + issues.unknownRemotes, model.remotes.filter { $0.conflict == nil }.count, "every remote server in scope is counted or said to be unknown")
        XCTAssertGreaterThan(issues.unknownRemotes, 0, "the demo has a server that is not connected")

        let remote = try XCTUnwrap(model.remotes.first { $0.health == .ok && $0.snapshot != nil })
        model.selectServer(.server(remote.id))
        issues = ChatContext.make(model: model).board.definitionIssues
        XCTAssertNil(issues.local, "a remote server's scope has none of this Mac's files")
        XCTAssertEqual(issues.remotes.map(\.name), [remote.descriptor.name])
    }

    func testTheInstructionsOfTheDemoBoardAnswerTheUsersQuestion() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        model.selectServer(.server(BoardModel.localDescriptorID))
        let context = ChatContext.make(model: model)
        let text = ChatInstructionsBuilder.instructions(board: context.board, selected: context.selected)
        XCTAssertTrue(text.contains("정의 확인 필요 5개"), "‘정의 확인 필요 5개는 뭐야?’ has its answer in the facts:\n\(text)")
        XCTAssertTrue(text.contains("빈 정의 파일 2개"))
        XCTAssertTrue(text.contains("주의 필요 "), "…beside the services needing attention")
        XCTAssertFalse(text.contains(FileManager.default.homeDirectoryForCurrentUser.path), "no home path reaches the model")
    }

    func testASentQuestionCarriesTheProblemsToTheModelAndTheTool() async throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        model.selectServer(.server(BoardModel.localDescriptorID))
        let scripted = ScriptedChatModel()
        let controller = ChatController(model: scripted, observesSystem: false, timeout: .seconds(30))
        controller.draft = "정의 확인 필요 5개는 뭐야?"
        XCTAssertTrue(controller.send { ChatContext.make(model: model) })
        for _ in 0..<400 where scripted.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let request = try XCTUnwrap(scripted.requests.first)
        XCTAssertTrue(request.instructions.contains("정의 확인 필요 5개"))
        XCTAssertEqual(request.issueLookup.issues.local?.count, 7)

        // The path a tool call takes: the tools of the request are the two lookups, and the second one answers from the same problems.
        let tools = SystemChatModel.tools(for: request)
        XCTAssertEqual(tools.map(\.name), ["lookupService", "lookupDefinitionIssues"])
        let issueTool = try XCTUnwrap(tools.last as? ChatDefinitionIssuesTool)
        let all = try await issueTool.call(arguments: .init(kind: nil, query: nil))
        XCTAssertTrue(all.contains("정의 확인 필요 5개 · 빈 정의 파일 2개"))
        XCTAssertTrue(all.contains("dev.example.broken.plist"))
        XCTAssertTrue(all.contains("gui/501/dev.example.sync"))
        let duplicates = try await issueTool.call(arguments: .init(kind: "중복", query: nil))
        XCTAssertTrue(duplicates.contains("조건에 맞는 2개"))
        XCTAssertFalse(duplicates.contains("broken.plist"))
        let none = try await issueTool.call(arguments: .init(kind: nil, query: "no-such-file"))
        XCTAssertTrue(none.contains("조건에 맞는 문제가 없습니다"))
        for answer in [all, duplicates, none] { XCTAssertFalse(answer.contains(FileManager.default.homeDirectoryForCurrentUser.path), "no full path is given to the model") }
        scripted.finish()
    }

    func testTheSummaryStripIsGivenTheCountsOnlyWhereThisMacIsInScope() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        model.selectServer(.all)
        XCTAssertEqual(model.scopedDefinitionIssueCounts, DefinitionIssueCounts(warnings: 5, empty: 2))
        model.selectServer(.server(BoardModel.localDescriptorID))
        XCTAssertEqual(model.scopedDefinitionIssueCounts, DefinitionIssueCounts(warnings: 5, empty: 2))
        let remote = try XCTUnwrap(model.remotes.first)
        model.selectServer(.server(remote.id))
        XCTAssertNil(model.scopedDefinitionIssueCounts)
    }
}
