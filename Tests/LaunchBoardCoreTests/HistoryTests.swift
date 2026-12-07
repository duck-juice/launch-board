import XCTest
@testable import LaunchBoardCore

final class EventAttributionTests: XCTestCase {
    func testHistoryFiltersByExactServiceIDNotName() {
        // Same display name, prefix-sharing labels and the same label in another domain must not mix.
        let sync = Service(label: "com.example.sync", domain: "gui/501", demoName: "Sync")
        let helper = Service(label: "com.example.sync.helper", domain: "gui/501", demoName: "Sync")
        let system = Service(label: "com.example.sync", domain: "system", demoName: "Sync")
        var history = SessionHistory()
        for item in [sync, helper, system] { history.record(BoardEvent(text: "\(item.name): 실행 중", serviceID: item.id), in: .live) }
        history.record(BoardEvent(text: "상태 조회 실패", outcome: .observationFailed), in: .live)
        XCTAssertEqual(history.events(for: .live, serviceID: sync.id).map(\.serviceID), [sync.id])
        XCTAssertEqual(history.events(for: .live, serviceID: helper.id).count, 1)
        XCTAssertEqual(history.events(for: .live, serviceID: system.id).count, 1)
        XCTAssertEqual(history.events(for: .live).count, 4)
        // The UI contract: `.filter { $0.serviceID == item.id }` behaves the same as the helper.
        XCTAssertEqual(history.events(for: .live).filter { $0.serviceID == sync.id }, history.events(for: .live, serviceID: sync.id))
    }
    func testOutcomesKeepCommandAndObservationApart() {
        XCTAssertEqual(Set(EventOutcome.allCases.map(\.rawValue)).count, EventOutcome.allCases.count)
        XCTAssertTrue(EventOutcome.commandFailed.isProblem)
        XCTAssertTrue(EventOutcome.unconfirmed.isProblem)
        XCTAssertFalse(EventOutcome.commandSent.isProblem)
        XCTAssertNotEqual(EventOutcome.commandSent, EventOutcome.confirmed)
        let failed = BoardEvent(text: "Sync: 시작 명령 실패", serviceID: "gui/501/com.example.sync", outcome: .commandFailed)
        XCTAssertEqual(failed.outcome, .commandFailed)
        XCTAssertEqual(failed.serviceID, "gui/501/com.example.sync")
    }
    func testHistoryIsKeptPerDataSourceAndBounded() {
        var history = SessionHistory()
        history.record(BoardEvent(text: "live", serviceID: "gui/501/a"), in: .live)
        history.record(BoardEvent(text: "demo", serviceID: "gui/501/a"), in: .demo)
        XCTAssertEqual(history.events(for: .live).map(\.text), ["live"])
        XCTAssertEqual(history.events(for: .demo).map(\.text), ["demo"])
        for index in 0..<150 { history.record(BoardEvent(text: "\(index)"), in: .live) }
        XCTAssertEqual(history.events(for: .live).count, SessionHistory.limit)
        XCTAssertEqual(history.events(for: .live).first?.text, "149")
        XCTAssertEqual(history.events(for: .demo).map(\.text), ["demo"])
        history.replace([], in: .demo)
        XCTAssertTrue(history.events(for: .demo).isEmpty)
        XCTAssertEqual(history.events(for: .live).count, SessionHistory.limit)
    }
    func testObservationDiffAttributesByIDAndReportsSignalChanges() {
        let a = Service(label: "com.example.sync", domain: "gui/501", runtime: RuntimeEntry(pid: 10, exit: 0), demoName: "Sync")
        let b = Service(label: "com.example.sync", domain: "system", observed: false, demoName: "Sync")
        let c = Service(label: "com.example.crash", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 78))
        let gone = Service(label: "com.example.gone", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 0))
        var a2 = a; a2.runtime = RuntimeEntry(pid: nil, exit: -15)
        var c2 = c; c2.runtime = RuntimeEntry(pid: nil, exit: -9)
        XCTAssertTrue(ObservationDiff.events(previous: [a, b, c], current: [a, b, c]).isEmpty)
        let events = ObservationDiff.events(previous: [a, b, c, gone], current: [a2, b, c2])
        XCTAssertEqual(events.compactMap(\.serviceID), [c.id, a.id, gone.id])
        XCTAssertTrue(events.allSatisfy { $0.outcome == .observed })
        XCTAssertTrue(events[0].text.contains("SIGKILL"))
        XCTAssertTrue(events[1].text.contains("SIGTERM"))
        XCTAssertFalse(events.contains { $0.serviceID == b.id })
    }
}

final class TerminationTests: XCTestCase {
    func testNegativeStatusIsSignalWithoutClaimingIntent() throws {
        // launchctl(1) list: "If the number in this column is negative, it represents the negative of the signal which stopped the job."
        let parsed = try XCTUnwrap(LaunchParser.parse("PID\tStatus\tLabel\n-\t-15\tdev.example.term\n-\t-9\tdev.example.kill\n-\t143\tdev.example.shell\n-\t78\tdev.example.config\n"))
        XCTAssertEqual(parsed["dev.example.term"]?.termination, .signal(15))
        XCTAssertEqual(parsed["dev.example.kill"]?.termination, .signal(9))
        XCTAssertEqual(parsed["dev.example.shell"]?.termination, .exitCode(143)) // A job exiting 128+15 itself is an exit code, not a signal.
        XCTAssertEqual(parsed["dev.example.config"]?.termination, .exitCode(78))
        XCTAssertEqual(RuntimeEntry(pid: nil, exit: 0).termination, .success)
        let term = Service(label: "dev.example.term", domain: "gui/501", runtime: parsed["dev.example.term"])
        XCTAssertEqual(term.state, .failed) // Still needs attention: the status does not show who stopped it or why.
        XCTAssertTrue(term.stateSummary.contains("SIGTERM"))
        XCTAssertTrue(term.stateSummary.contains("확인되지 않음"))
        XCTAssertFalse(term.stateSummary.contains("정상"))
        XCTAssertEqual(Termination.signal(99).summary.contains("시그널 99"), true)
        XCTAssertEqual(Service(label: "a", domain: "gui/1", runtime: RuntimeEntry(pid: 4, exit: -15)).stateSummary, RunState.running.rawValue)
    }
    func testSyntheticProcessesShowSignalsAreNotOnlyDeliberateStops() throws {
        // No launchd: the same wait status class covers an external SIGTERM and a crash (SIGSEGV/SIGABRT).
        for (script, signal) in [("kill -TERM $$", SIGTERM), ("kill -SEGV $$", SIGSEGV), ("kill -ABRT $$", SIGABRT)] {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", script]
            try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationReason, .uncaughtSignal)
            XCTAssertEqual(process.terminationStatus, signal)
            XCTAssertEqual(RuntimeEntry(pid: nil, exit: -Int(process.terminationStatus)).termination, .signal(Int(signal)))
        }
        let exited = Process(); exited.executableURL = URL(fileURLWithPath: "/bin/sh"); exited.arguments = ["-c", "exit 143"]
        try exited.run(); exited.waitUntilExit()
        XCTAssertEqual(exited.terminationReason, .exit)
        XCTAssertEqual(RuntimeEntry(pid: nil, exit: Int(exited.terminationStatus)).termination, .exitCode(143))
    }
}

final class ControlReasonTests: XCTestCase {
    var home: URL!
    var root: URL!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = home.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }
    func plist(_ name: String, _ body: [String: Any], in folder: URL? = nil) throws -> URL {
        let url = (folder ?? root).appendingPathComponent(name)
        try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0).write(to: url)
        return url
    }
    func testEachDenialHasItsOwnReason() throws {
        let uid = getuid(); let domain = "gui/\(uid)"
        let good = try plist("good.plist", ["Label": "dev.example.good"])
        XCTAssertNil(ControlPolicy.denial(Service(label: "dev.example.good", domain: domain, path: good.path), home: home, uid: uid))
        XCTAssertEqual(ControlPolicy.denial(Service(label: "x", domain: "system", path: good.path), home: home, uid: uid), .systemDomain)
        XCTAssertEqual(ControlPolicy.denial(Service(label: "x", domain: "gui/\(uid + 1)", path: good.path), home: home, uid: uid), .otherDomain)
        XCTAssertEqual(ControlPolicy.denial(Service(label: "dev.example.good", domain: domain, path: good.path, observed: false), home: home, uid: uid), .notObserved)
        let runtimeOnly = Service(label: "dev.example.dup", domain: domain, runtime: RuntimeEntry(pid: 3, exit: 0))
        XCTAssertEqual(ControlPolicy.denial(runtimeOnly, home: home, uid: uid), .noDefinition)
        XCTAssertEqual(ControlPolicy.denial(runtimeOnly, home: home, uid: uid, issues: [DefinitionIssue(kind: .duplicateLabel, path: "/a.plist", serviceID: runtimeOnly.id)]), .duplicateDefinition)
        XCTAssertEqual(ControlPolicy.denial(runtimeOnly, home: home, uid: uid, issues: [DefinitionIssue(kind: .duplicateLabel, path: "/a.plist", serviceID: "system/dev.example.dup")]), .noDefinition)
        let outside = home.appendingPathComponent("Library/LaunchAgents2"); try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        XCTAssertEqual(ControlPolicy.denial(Service(label: "dev.example.good", domain: domain, path: try plist("o.plist", ["Label": "dev.example.good"], in: outside).path), home: home, uid: uid), .outsideUserAgents)
        XCTAssertEqual(ControlPolicy.denial(Service(label: "dev.example.good", domain: domain, path: try plist("good.txt", ["Label": "dev.example.good"]).path), home: home, uid: uid), .notPlist)
        let link = root.appendingPathComponent("link.plist"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: good)
        XCTAssertEqual(ControlPolicy.denial(Service(label: "dev.example.good", domain: domain, path: link.path), home: home, uid: uid), .notRegularFile)
        XCTAssertEqual(ControlPolicy.denial(Service(label: "dev.example.other", domain: domain, path: good.path), home: home, uid: uid), .labelMismatch)
        let broken = root.appendingPathComponent("broken.plist"); try Data("not a plist".utf8).write(to: broken)
        XCTAssertEqual(ControlPolicy.denial(Service(label: "dev.example.good", domain: domain, path: broken.path), home: home, uid: uid), .unreadable)
        XCTAssertEqual(ControlPolicy.denial(Service(label: "dev.example.good", domain: domain, path: root.appendingPathComponent("missing.plist").path), home: home, uid: uid), .unreadable)
        let all: [ControlDenial] = [.systemDomain, .otherDomain, .notObserved, .noDefinition, .duplicateDefinition, .outsideUserAgents, .notPlist, .notRegularFile, .notOwned, .unreadable, .labelMismatch]
        XCTAssertEqual(Set(all.map(\.message)).count, all.count)
    }
    func testScanReportsSafeIssuesAndFailsClosedOnDuplicates() throws {
        let second = home.appendingPathComponent("Shared/LaunchAgents"); try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let daemons = home.appendingPathComponent("LaunchDaemons"); try FileManager.default.createDirectory(at: daemons, withIntermediateDirectories: true)
        _ = try plist("sync.plist", ["Label": "com.example.sync", "StandardOutPath": "/tmp/example-sync.log"])
        _ = try plist("helper.plist", ["Label": "com.example.sync.helper", "StartInterval": 60])
        let dupA = try plist("dup.plist", ["Label": "com.example.dup", "StandardErrorPath": "/tmp/example-dup.log"])
        let dupB = try plist("dup.plist", ["Label": "com.example.dup"], in: second)
        _ = try plist("sync.plist", ["Label": "com.example.sync"], in: daemons)
        _ = try plist("nolabel.plist", ["Program": "/usr/bin/true"])
        try Data("EXAMPLE_ENV=synthetic".utf8).write(to: root.appendingPathComponent("garbage.plist"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.plist"), withDestinationURL: dupA)
        let domain = "gui/501"
        let runtime = ["com.example.sync": RuntimeEntry(pid: 42, exit: 0), "com.example.dup": RuntimeEntry(pid: nil, exit: -15), "com.example.loaded": RuntimeEntry(pid: nil, exit: 0)]
        let roots = [DefinitionRoot(url: root, domain: domain, observed: true), DefinitionRoot(url: second, domain: domain, observed: true),
                     DefinitionRoot(url: daemons, domain: "system", observed: false), DefinitionRoot(url: home.appendingPathComponent("absent"), domain: domain, observed: true)]
        let result = ServiceLoader.scan(runtime: runtime, domain: domain, roots: roots)
        let byID = Dictionary(uniqueKeysWithValues: result.services.map { ($0.id, $0) })
        XCTAssertEqual(Set(byID.keys), ["gui/501/com.example.sync", "gui/501/com.example.sync.helper", "gui/501/com.example.dup", "gui/501/com.example.loaded", "system/com.example.sync"])
        XCTAssertEqual(byID["gui/501/com.example.sync"]?.runtime?.pid, 42)
        XCTAssertEqual(byID["gui/501/com.example.sync"]?.logs, ["/tmp/example-sync.log"])
        XCTAssertEqual(byID["gui/501/com.example.sync.helper"]?.scheduled, true)
        XCTAssertNil(byID["gui/501/com.example.sync.helper"]?.runtime)
        XCTAssertEqual(byID["system/com.example.sync"]?.state, .unknown)
        let dup = try XCTUnwrap(byID["gui/501/com.example.dup"])
        XCTAssertNil(dup.path); XCTAssertTrue(dup.logs.isEmpty)
        XCTAssertEqual(dup.runtime?.termination, .signal(15))
        XCTAssertEqual(Set(result.issues.filter { $0.kind == .duplicateLabel }.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path }), Set([dupA, dupB].map { $0.resolvingSymlinksInPath().path }))
        XCTAssertTrue(result.issues.filter { $0.kind == .duplicateLabel }.allSatisfy { $0.serviceID == dup.id })
        XCTAssertEqual(result.issues.filter { $0.kind == .invalidPlist || $0.kind == .missingLabel }.map { URL(fileURLWithPath: $0.path).lastPathComponent }.sorted(), ["garbage.plist", "nolabel.plist"])
        XCTAssertFalse(result.issues.contains { $0.path.hasSuffix("link.plist") })
        XCTAssertFalse(result.issues.contains { $0.message.contains("EXAMPLE_ENV") || $0.path.contains("EXAMPLE_ENV") })
        XCTAssertEqual(DefinitionIssue.summary(result.issues), "정의 확인 필요 4개")
        XCTAssertNil(DefinitionIssue.summary([]))
        XCTAssertEqual(ControlPolicy.denial(dup, home: home, uid: 501, issues: result.issues), .duplicateDefinition)
        XCTAssertEqual(DefinitionIssue.summary([DefinitionIssue(kind: .unreadableFolder, path: "/x")]), "정의 확인 필요 1개")
    }
}

final class ScopeTests: XCTestCase {
    func testDemoUserAgentsExcludeSystemAndLiveNeedsUserFolder() {
        let home = URL(fileURLWithPath: "/Users/example")
        let user = Service(label: "dev.example.a", domain: "gui/501")
        let system = Service(label: "dev.example.index", domain: "system", observed: false)
        XCTAssertTrue(ServiceScope.isUserAgent(user, home: home, demo: true))
        XCTAssertFalse(ServiceScope.isUserAgent(system, home: home, demo: true))
        XCTAssertFalse(ServiceScope.isUserAgent(user, home: home, demo: false))
        XCTAssertTrue(ServiceScope.isUserAgent(Service(label: "a", domain: "gui/501", path: "/Users/example/Library/LaunchAgents/a.plist"), home: home, demo: false))
        XCTAssertFalse(ServiceScope.isUserAgent(Service(label: "a", domain: "gui/501", path: "/Users/example/Library/LaunchAgents2/a.plist"), home: home, demo: false))
        XCTAssertFalse(ServiceScope.isUserAgent(Service(label: "a", domain: "gui/501", path: "/Library/LaunchAgents/a.plist"), home: home, demo: false))
    }
}
