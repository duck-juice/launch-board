import XCTest
@testable import LaunchBoardCore

/// What the inspector shows for a selected server, and the two system facts only this Mac can read. Every value is invented; the only real
/// system call is the boot time, which is read and compared with the clock.
final class ServerInfoTests: XCTestCase {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let plain: (Date) -> String = { "T\(Int($0.timeIntervalSinceReferenceDate))" }

    func local(_ edit: (inout ServerInfoFacts) -> Void = { _ in }) -> ServerInfoFacts {
        var facts = ServerInfoFacts(isLocal: true)
        facts.collectorVersion = "0.4.0"
        facts.collectorStartedAt = now.addingTimeInterval(-(2 * 86_400 + 3 * 3_600 + 40))
        facts.registration = "등록됨 · 허용됨"
        facts.lastObservedAt = now.addingTimeInterval(-4)
        facts.autoLogin = .enabled(user: "demo-user")
        facts.bootTime = now.addingTimeInterval(-(9 * 86_400))
        facts.serviceCount = 1_013
        facts.originCounts = [.launched: 13, .appInstalled: 12, .macOS: 898, .unclassified: 90]
        edit(&facts)
        return facts
    }

    func value(_ label: String, in lines: [ServerInfoLine]) -> String? { lines.first { $0.label == label }?.value }

    // MARK: Durations

    func testADurationReadsInTheTwoLargestUnitsAndNeverRoundsUpToNothing() {
        XCTAssertEqual(ServerInfo.duration(20), "1분 미만")
        XCTAssertEqual(ServerInfo.duration(60), "1분")
        XCTAssertEqual(ServerInfo.duration(47 * 60 + 59), "47분")
        XCTAssertEqual(ServerInfo.duration(3_600), "1시간")
        XCTAssertEqual(ServerInfo.duration(5 * 3_600 + 12 * 60), "5시간 12분")
        XCTAssertEqual(ServerInfo.duration(86_400), "1일")
        XCTAssertEqual(ServerInfo.duration(2 * 86_400 + 3 * 3_600 + 40), "2일 3시간")
    }

    func testADurationThatIsNegativeOrNotANumberIsUnknownNotZero() {
        XCTAssertNil(ServerInfo.duration(-1), "a start time in the future (clock skew) is not an uptime of zero")
        XCTAssertNil(ServerInfo.duration(.nan))
        XCTAssertNil(ServerInfo.duration(.infinity))
    }

    // MARK: Lines

    func testThisMacShowsEveryLineInOrderWithItsValue() {
        let lines = ServerInfo.lines(local(), now: now, format: plain)
        XCTAssertEqual(lines.map(\.label), ["수집기 버전", "가동 시작", "연속 가동", "수집기 등록", "마지막 관측", "자동 로그인", "마지막 재부팅", "서비스", "출처"])
        XCTAssertEqual(value("수집기 버전", in: lines), "0.4.0")
        XCTAssertEqual(value("가동 시작", in: lines), plain(now.addingTimeInterval(-(2 * 86_400 + 3 * 3_600 + 40))))
        XCTAssertEqual(value("연속 가동", in: lines), "2일 3시간")
        XCTAssertEqual(value("수집기 등록", in: lines), "등록됨 · 허용됨")
        XCTAssertEqual(value("마지막 관측", in: lines), plain(now.addingTimeInterval(-4)))
        XCTAssertEqual(value("자동 로그인", in: lines), "켜짐 (계정 demo-user)")
        XCTAssertEqual(value("마지막 재부팅", in: lines), plain(now.addingTimeInterval(-(9 * 86_400))))
        XCTAssertEqual(value("서비스", in: lines), "1013개")
        XCTAssertEqual(value("출처", in: lines), "직접 띄움 13 · 앱이 설치함 12 · macOS 기본 898 · 미분류 90")
    }

    func testAValueTheServerDoesNotGiveIsADashNeverAZeroOrAGuess() {
        let remote = ServerInfoFacts(isLocal: false)
        let lines = ServerInfo.lines(remote, now: now, format: plain)
        XCTAssertEqual(lines.count, 9, "every line stays so the person sees what is not known")
        for line in lines { XCTAssertEqual(line.value, "—", "\(line.label) must not invent a value") }
    }

    func testARemoteServerKeepsWhatItsHelloAndSnapshotGiveAndLeavesThisMacOnlyFactsEmpty() {
        var facts = ServerInfoFacts(isLocal: false)
        facts.collectorVersion = "0.4.0"
        facts.collectorStartedAt = now.addingTimeInterval(-3_600)
        facts.lastObservedAt = now.addingTimeInterval(-10)
        facts.serviceCount = 120
        facts.originCounts = [.launched: 20, .macOS: 100]
        let lines = ServerInfo.lines(facts, now: now, format: plain)
        XCTAssertEqual(value("연속 가동", in: lines), "1시간")
        XCTAssertEqual(value("서비스", in: lines), "120개")
        XCTAssertEqual(value("출처", in: lines), "직접 띄움 20 · macOS 기본 100", "a category without services is not listed as 0")
        for label in ["수집기 등록", "자동 로그인", "마지막 재부팅"] { XCTAssertEqual(value(label, in: lines), "—") }
    }

    func testAnObservationThatIsNotCurrentIsLabelledAsOldOnEveryLineThatIsStillTheLastObservation() {
        let lines = ServerInfo.lines(local { $0.observationCurrent = false; $0.uptimeAsOf = now.addingTimeInterval(-4) }, now: now, format: plain)
        XCTAssertEqual(value("마지막 관측", in: lines), plain(now.addingTimeInterval(-4)) + " · 지난 관측")
        XCTAssertEqual(value("연속 가동", in: lines), "2일 3시간 · 지난 관측", "the uptime is a last-observation value too, and says so")
        XCTAssertEqual(value("서비스", in: lines), "1013개 · 지난 관측")
        XCTAssertEqual(value("출처", in: lines), "직접 띄움 13 · 앱이 설치함 12 · macOS 기본 898 · 미분류 90 · 지난 관측", "the origin counts are the last observation's")
    }

    func testTheUptimeOfAServerThatIsNotCurrentStaysWhereItWasAtItsLastObservation() {
        let measuredAt = now.addingTimeInterval(-3_600)
        let frozen = local { $0.observationCurrent = false; $0.uptimeAsOf = measuredAt }
        let soon = ServerInfo.lines(frozen, now: now, format: plain)
        let muchLater = ServerInfo.lines(frozen, now: now.addingTimeInterval(7 * 86_400), format: plain)
        XCTAssertEqual(value("연속 가동", in: soon), value("연속 가동", in: muchLater), "a dropped server does not keep counting up")
        XCTAssertEqual(value("연속 가동", in: soon), "2일 2시간 · 지난 관측", "measured at the last observation, an hour before now")
        XCTAssertNotEqual(value("연속 가동", in: ServerInfo.lines(local(), now: now, format: plain)),
                          value("연속 가동", in: ServerInfo.lines(local(), now: now.addingTimeInterval(7 * 86_400), format: plain)), "a current server does")
    }

    func testTheUptimeOfAServerThatIsNotCurrentAndWasNeverMeasuredIsUnknown() {
        let lines = ServerInfo.lines(local { $0.observationCurrent = false; $0.uptimeAsOf = nil }, now: now, format: plain)
        XCTAssertEqual(value("연속 가동", in: lines), "—", "without the time of the last observation there is no uptime to show, and it is not measured at now")
    }

    func testAServiceCountOfZeroIsShownAsZeroOnlyWhenItWasObserved() {
        XCTAssertEqual(value("서비스", in: ServerInfo.lines(local { $0.serviceCount = 0 }, now: now, format: plain)), "0개")
        XCTAssertEqual(value("서비스", in: ServerInfo.lines(local { $0.serviceCount = nil }, now: now, format: plain)), "—")
    }

    func testAutoLoginSaysOffAndUnreadableApart() {
        XCTAssertEqual(value("자동 로그인", in: ServerInfo.lines(local { $0.autoLogin = .disabled }, now: now, format: plain)), "꺼짐")
        XCTAssertEqual(value("자동 로그인", in: ServerInfo.lines(local { $0.autoLogin = .unavailable }, now: now, format: plain)), "확인 불가")
    }

    func testTheUptimeIsUnknownWhenTheCollectorStartLiesInTheFuture() {
        let lines = ServerInfo.lines(local { $0.collectorStartedAt = now.addingTimeInterval(500) }, now: now, format: plain)
        XCTAssertEqual(value("연속 가동", in: lines), "—")
    }

    // MARK: Empty-state buttons

    func testTheEmptyStateOffersTheOtherCategoriesInTheOrderWorthLookingAtAndSkipsEmptyOnes() {
        let counts: [ServiceSourceKind: Int] = [.launched: 13, .appInstalled: 12, .macOS: 898, .unclassified: 90]
        XCTAssertEqual(MyServicesEmptyState.choices(counts).map { "\($0.kind.title) \($0.count)" }, ["직접 띄움 13", "앱이 설치함 12", "미분류 90", "macOS 기본 898"])
        XCTAssertEqual(MyServicesEmptyState.choices([.macOS: 5, .launched: 0]).map(\.kind), [.macOS])
        XCTAssertTrue(MyServicesEmptyState.choices([:]).isEmpty)
    }

    // MARK: System facts

    func testAutoLoginReadsTheUserFromThePreferencesFileAndSaysOffWhenTheKeyIsMissing() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-serverinfo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let on = directory.appendingPathComponent("on.plist"), off = directory.appendingPathComponent("off.plist")
        try PropertyListSerialization.data(fromPropertyList: ["autoLoginUser": "demo-user"], format: .xml, options: 0).write(to: on)
        try PropertyListSerialization.data(fromPropertyList: ["lastUserName": "demo-user"], format: .xml, options: 0).write(to: off)
        XCTAssertEqual(SystemFacts.autoLogin(preferencesPath: on.path), .enabled(user: "demo-user"))
        XCTAssertEqual(SystemFacts.autoLogin(preferencesPath: off.path), .disabled)
    }

    func testAutoLoginIsUnavailableWhenTheFileIsMissingOrNotAPropertyList() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-serverinfo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let junk = directory.appendingPathComponent("junk.plist")
        try Data("not a plist".utf8).write(to: junk)
        XCTAssertEqual(SystemFacts.autoLogin(preferencesPath: directory.appendingPathComponent("missing.plist").path), .unavailable)
        XCTAssertEqual(SystemFacts.autoLogin(preferencesPath: junk.path), .unavailable)
    }

    func testAnEmptyAutoLoginUserIsNotReportedAsOn() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-serverinfo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let empty = directory.appendingPathComponent("empty.plist")
        try PropertyListSerialization.data(fromPropertyList: ["autoLoginUser": ""], format: .xml, options: 0).write(to: empty)
        XCTAssertEqual(SystemFacts.autoLogin(preferencesPath: empty.path), .disabled)
    }

    func testTheBootTimeIsInThePastAndAfterTheYear2000() throws {
        let boot = try XCTUnwrap(SystemFacts.bootTime())
        XCTAssertLessThan(boot, Date())
        XCTAssertGreaterThan(boot.timeIntervalSinceReferenceDate, 0)
    }
}
