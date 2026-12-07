import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// Persona round 1, item 5 (D-0028): the status bar of ‘전체 서버’ names every server's last observation, and recent events carry their server.
@MainActor
final class ScopeFreshnessTests: XCTestCase {
    let t = Date(timeIntervalSince1970: 1_760_000_000)
    func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .standard) }

    func testWithoutRemotesOnlyThisMacIsNamed() {
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: []), "이 Mac \(time(t))")
        XCTAssertEqual(FreshnessText.all(local: nil, localHealth: .connecting, remotes: []), "이 Mac 확인 중…")
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .localOnly, remotes: []), "이 Mac \(time(t))", "local-only observation is this app's own current read")
    }

    func testThisMacThatNeedsAttentionShowsItsStateAndTheLastObservation() {
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .unreachable("끊김"), remotes: []), "이 Mac 연결할 수 없음 (지난 관측 \(time(t)))")
        XCTAssertEqual(FreshnessText.all(local: nil, localHealth: .stale("오래됨"), remotes: []), "이 Mac 관측 오래됨")
    }

    /// Codex round 2, Medium: a local-only read that failed is not a current observation, whether it was the first read or one after a success.
    func testALocalReadThatFailedSaysSoInsteadOfATime() {
        XCTAssertEqual(FreshnessText.all(local: nil, localHealth: .localOnly, localFailed: true, remotes: []), "이 Mac 확인 실패", "the first read failed: nothing was ever observed")
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .localOnly, localFailed: true, remotes: []), "이 Mac 확인 실패 (지난 관측 \(time(t)))", "a read after a success: the old time is a last observation")
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .localOnly, localFailed: false, remotes: []), "이 Mac \(time(t))")
        let studio = [FreshnessText.Remote(name: "Studio", health: .ok, observed: t)]
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .localOnly, localFailed: true, remotes: studio), "이 Mac 확인 실패 (지난 관측 \(time(t))) · Studio \(time(t))")
    }

    func testTheBoardReportsALocalReadFailureToTheStatusBar() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        XCTAssertFalse(model.localReadFailed)
        model.error = "launchctl 실패"
        XCTAssertTrue(model.localReadFailed, "the error banner and the status bar read the same fact")
    }

    func testEveryConnectedRemoteShowsItsOwnObservationTime() {
        let remotes = [FreshnessText.Remote(name: "Studio", health: .ok, observed: t.addingTimeInterval(-2)), FreshnessText.Remote(name: "Mini", health: .ok, observed: t.addingTimeInterval(-5))]
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: remotes), "이 Mac \(time(t)) · Studio \(time(t.addingTimeInterval(-2))) · Mini \(time(t.addingTimeInterval(-5)))")
    }

    /// Codex round 1, Medium 2: anything but `.ok` shows its state, and an older observation is named as such — never as the current time.
    func testARemoteThatIsNotConnectedShowsItsStateAndItsLastObservationAsSuch() {
        let remotes = [FreshnessText.Remote(name: "Studio", health: .ok, observed: t), FreshnessText.Remote(name: "Mini", health: .unreachable("끊김"), observed: t.addingTimeInterval(-240)),
                       FreshnessText.Remote(name: "Lab", health: .needsTrust(DemoData.localHello(), []), observed: nil)]
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: remotes),
                       "이 Mac \(time(t)) · Studio \(time(t)) · Mini 연결할 수 없음 (지난 관측 \(time(t.addingTimeInterval(-240)))) · Lab 신뢰 확인 필요")
        let fresh = [FreshnessText.Remote(name: "Fresh", health: .connecting, observed: nil)]
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: fresh), "이 Mac \(time(t)) · Fresh 연결 중…", "no observation yet: the state, not a time")
        let reconnecting = [FreshnessText.Remote(name: "Mini", health: .connecting, observed: t.addingTimeInterval(-60))]
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: reconnecting), "이 Mac \(time(t)) · Mini 연결 중… (지난 관측 \(time(t.addingTimeInterval(-60))))",
                       "a retry in progress keeps its old observation labelled as old")
        let stale = [FreshnessText.Remote(name: "Studio", health: .stale("오래됨"), observed: t.addingTimeInterval(-90))]
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: stale), "이 Mac \(time(t)) · Studio 관측 오래됨 (지난 관측 \(time(t.addingTimeInterval(-90))))")
    }

    func testMoreThanThreeRemotesFoldIntoCountsAndTheOldestObservation() {
        var remotes = (1...4).map { FreshnessText.Remote(name: "R\($0)", health: .ok, observed: t.addingTimeInterval(-Double($0))) }
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: remotes), "이 Mac \(time(t)) · 원격 4대 모두 연결 · 가장 오래된 관측 \(time(t.addingTimeInterval(-4)))")
        remotes[1] = FreshnessText.Remote(name: "R2", health: .unreachable("끊김"), observed: t.addingTimeInterval(-900))
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: remotes), "이 Mac \(time(t)) · 원격 4대 중 주의 1대 · 가장 오래된 관측 \(time(t.addingTimeInterval(-900)))")
        remotes[2] = FreshnessText.Remote(name: "R3", health: .connecting, observed: nil)
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: remotes), "이 Mac \(time(t)) · 원격 4대 중 연결 중 1대 · 주의 1대 · 가장 오래된 관측 \(time(t.addingTimeInterval(-900)))")
        let none = (1...4).map { FreshnessText.Remote(name: "R\($0)", health: .connecting, observed: nil) }
        XCTAssertEqual(FreshnessText.all(local: t, localHealth: .ok, remotes: none), "이 Mac \(time(t)) · 원격 4대 중 연결 중 4대 · 관측 기록 없음", "connecting is not connected")
        let three = (1...3).map { FreshnessText.Remote(name: "R\($0)", health: .ok, observed: t) }
        XCTAssertFalse(FreshnessText.all(local: t, localHealth: .ok, remotes: three).contains("원격"), "three remotes are listed, four fold")
    }

    // MARK: Events carry their server

    func makeModel() throws -> (BoardModel, cleanup: () -> Void) {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        return (model, { defaults.removePersistentDomain(forName: suite) })
    }

    func testAnEventRemembersItsServerAndTheWholeScopeNamesIt() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        XCTAssertNil(BoardEvent(text: "x").serverID, "an event without a server is board-wide, as before")
        model.addEvent("Atlas API: 실행 중", serviceID: "gui/501/dev.example.atlas", serverID: BoardModel.localDescriptorID)
        model.addEvent("Studio: 수집기가 다시 시작됨", serverID: studio.id)
        model.addEvent("서버 목록을 다시 읽음")
        model.selectServer(.all)
        let texts = model.scopedEvents.prefix(3).map(model.eventText)
        XCTAssertEqual(texts, ["서버 목록을 다시 읽음", "Studio (데모) · Studio: 수집기가 다시 시작됨", "이 Mac (데모) · Atlas API: 실행 중"])
    }

    func testAServerScopeShowsThatServersEventsOnly() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        model.addEvent("Atlas API: 실행 중", serviceID: "gui/501/dev.example.atlas", serverID: BoardModel.localDescriptorID)
        model.addEvent("Studio: 수집기가 다시 시작됨", serverID: studio.id)
        model.addEvent("서버 목록을 다시 읽음")
        model.selectServer(.server(studio.id))
        XCTAssertEqual(model.scopedEvents.prefix(2).map(\.text), ["서버 목록을 다시 읽음", "Studio: 수집기가 다시 시작됨"], "a board-wide event stays; this Mac's does not")
        XCTAssertEqual(model.scopedEvents.prefix(2).map(model.eventText), ["서버 목록을 다시 읽음", "Studio: 수집기가 다시 시작됨"], "no prefix inside one server's scope")
        model.selectServer(.server(BoardModel.localDescriptorID))
        XCTAssertEqual(model.scopedEvents.prefix(2).map(\.text), ["서버 목록을 다시 읽음", "Atlas API: 실행 중"])
    }

    func testObservedStateChangesOfThisMacAreTaggedWithThisMac() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        // The first observation is the baseline; the second one, with a change, is diffed against it.
        model.applyLocal(services: model.services, issues: model.issues, date: Date())
        let before = model.events.count
        model.applyLocal(services: model.services.map { service in
            var value = service
            if service.label == "dev.example.atlas" { value.runtime = RuntimeEntry(pid: nil, exit: 1) }
            return value
        }, issues: model.issues, date: Date())
        XCTAssertGreaterThan(model.events.count, before)
        let event = try XCTUnwrap(model.events.first)
        XCTAssertEqual(event.serverID, BoardModel.localDescriptorID)
        XCTAssertTrue(model.eventText(event).hasPrefix("이 Mac (데모) · "), model.eventText(event))
    }
}
