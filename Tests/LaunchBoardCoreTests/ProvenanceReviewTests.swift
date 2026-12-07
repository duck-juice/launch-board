import XCTest
@testable import LaunchBoardCore

/// Synthetic launchctl answers; paths and bundle IDs are invented.
final class FakeRegistrations: JobRegistrationReading, @unchecked Sendable {
    var answers: [String: JobRegistration] = [:]
    private(set) var asked: [String] = []
    /// Simulated cost of one call, added to `clock`; a call slower than its `timeout` stops at the timeout and reports `timedOut`.
    var secondsPerCall: TimeInterval = 0
    let clock = FakeClock()
    private(set) var timeouts: [TimeInterval] = []
    func registration(domain: String, label: String, timeout: TimeInterval) -> RegistrationAnswer {
        asked.append(label); timeouts.append(timeout)
        guard secondsPerCall <= timeout else { clock.now += timeout; return .timedOut }
        clock.now += secondsPerCall
        return answers[label].map(RegistrationAnswer.found) ?? .none
    }
}
final class FakeClock: @unchecked Sendable { var now: TimeInterval = 0 }

/// Boundary tests for service origin rules.
final class ProvenanceReviewTests: XCTestCase {
    let fake = FakeInspector()
    func classify(_ label: String = "dev.example.job", path: String = "/Library/LaunchAgents/dev.example.job.plist", program: String? = nil, args: [String] = [],
                  bundleProgram: String? = nil, associated: [String] = [], workingDirectory: String? = nil) -> ServiceProvenance {
        ServiceProvenanceClassifier.classify(DefinitionFacts(label: label, path: path, program: program, arguments: args, bundleProgram: bundleProgram,
                                                             associatedBundleIDs: associated, workingDirectory: workingDirectory), environment: fake)
    }
    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lb-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: #1 SMAppService jobs without a standard definition

    func testLaunchctlPrintParserReadsOnlyTopLevelRegistrationFields() {
        let text = """
        gui/501/dev.example.agent = {
        \tactive count = 1
        \tpath = (submitted by smd.123)
        \tmanaged_by = com.apple.xpc.ServiceManagement
        \tprogram identifier = Contents/Helpers/agent (mode: 2)
        \tparent bundle identifier = dev.example.app
        \tenvironment = {
        \t\tmanaged_by = spoofed
        \t\tparent bundle identifier = spoofed
        \t}
        }
        """
        XCTAssertEqual(LaunchctlRegistrations.parse(text, domain: "gui/501", label: "dev.example.agent"),
                       JobRegistration(managedBy: JobRegistration.serviceManagement, parentBundleID: "dev.example.app", programIdentifier: "Contents/Helpers/agent"))
        XCTAssertNil(LaunchctlRegistrations.parse("gui/501/x = {\n\tstate = running\n}", domain: "gui/501", label: "x"))
    }

    func testScanFindsSMAppServiceDefinitionInsideTheParentBundleOnly() throws {
        let root = try temporaryDirectory()
        let bundle = root.appendingPathComponent("Example Agent.app")
        let agents = bundle.appendingPathComponent("Contents/Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["Label": "dev.example.smapp", "BundleProgram": "Contents/Helpers/agent"], format: .xml, options: 0)
            .write(to: agents.appendingPathComponent("agent.plist"))
        fake.bundles[bundle.path] = AppBundleInfo(path: bundle.path, displayName: "Example Agent", bundleID: "dev.example.app")
        fake.appPaths["dev.example.app"] = bundle.path
        let registrations = FakeRegistrations()
        registrations.answers["dev.example.smapp"] = JobRegistration(managedBy: JobRegistration.serviceManagement, parentBundleID: "dev.example.app", programIdentifier: "Contents/Helpers/agent")
        registrations.answers["dev.example.other"] = JobRegistration(managedBy: "com.example.manager", parentBundleID: "dev.example.app", programIdentifier: nil)
        let provider = ProvenanceProvider(inspector: fake, registrations: registrations)
        let defs = try temporaryDirectory()
        try PropertyListSerialization.data(fromPropertyList: ["Label": "dev.example.defined", "Program": "/opt/example/run"], format: .xml, options: 0)
            .write(to: defs.appendingPathComponent("d.plist"))
        let runtime = ["dev.example.smapp": RuntimeEntry(pid: 10, exit: 0), "dev.example.other": RuntimeEntry(pid: 11, exit: 0),
                       "com.apple.example": RuntimeEntry(pid: 12, exit: 0), "application.dev.example.app.1": RuntimeEntry(pid: 13, exit: 0),
                       "dev.example.defined": RuntimeEntry(pid: 14, exit: 0)]
        let result = ServiceLoader.scan(runtime: runtime, domain: "gui/501", roots: [DefinitionRoot(url: defs, domain: "gui/501", observed: true)], provenance: provider)
        let byLabel = Dictionary(uniqueKeysWithValues: result.services.map { ($0.label, $0) })
        let smapp = try XCTUnwrap(byLabel["dev.example.smapp"])
        XCTAssertEqual(smapp.provenance.kind, .appInstalled)
        XCTAssertEqual(smapp.provenance.appName, "Example Agent")
        XCTAssertTrue(smapp.provenance.evidence.contains("BundleProgram"), smapp.provenance.evidence)
        XCTAssertNil(smapp.path, "the in-bundle definition is evidence only; control and logs keep their standard-folder rules")
        XCTAssertEqual(byLabel["dev.example.other"]?.provenance.kind, .unclassified, "another manager is not SMAppService")
        XCTAssertEqual(byLabel["dev.example.defined"]?.provenance.kind, .launched)
        XCTAssertEqual(Set(registrations.asked), ["dev.example.smapp", "dev.example.other"], "Apple, app-instance and defined jobs are never looked up")
        // Same PID: cached. New PID: asked again.
        _ = ServiceLoader.scan(runtime: runtime, domain: "gui/501", roots: [], provenance: provider)
        XCTAssertEqual(registrations.asked.filter { $0 == "dev.example.smapp" }.count, 1)
        var restarted = runtime; restarted["dev.example.smapp"] = RuntimeEntry(pid: 99, exit: 0)
        _ = ServiceLoader.scan(runtime: restarted, domain: "gui/501", roots: [], provenance: provider)
        XCTAssertEqual(registrations.asked.filter { $0 == "dev.example.smapp" }.count, 2)
    }

    func testSMAppServiceWithoutDefinitionOrInstalledParent() {
        let registrations = FakeRegistrations()
        registrations.answers["dev.example.a"] = JobRegistration(managedBy: JobRegistration.serviceManagement, parentBundleID: "dev.example.gone", programIdentifier: nil)
        registrations.answers["dev.example.b"] = JobRegistration(managedBy: JobRegistration.serviceManagement, parentBundleID: "dev.example.here", programIdentifier: nil)
        fake.appPaths["dev.example.here"] = "/nonexistent/Here.app"
        fake.bundles["/nonexistent/Here.app"] = AppBundleInfo(path: "/nonexistent/Here.app", displayName: "Here", bundleID: "dev.example.here")
        let provider = ProvenanceProvider(inspector: fake, registrations: registrations)
        let gone = provider.registeredProvenance(domain: "gui/501", label: "dev.example.a", pid: 1)
        XCTAssertEqual(gone?.kind, .appInstalled)
        XCTAssertEqual(gone?.appName, "dev.example.gone")
        XCTAssertEqual(provider.registeredProvenance(domain: "gui/501", label: "dev.example.b", pid: 1)?.appName, "Here")
        XCTAssertNil(ProvenanceProvider(inspector: fake).registeredProvenance(domain: "gui/501", label: "dev.example.a", pid: 1), "no reader, no launchctl")
    }

    // MARK: #2 invalid signatures

    func testInvalidSignatureIsNeverATeamSignature() {
        fake.signatures["/Library/Example/tampered"] = .invalid
        let value = classify(program: "/Library/Example/tampered")
        XCTAssertEqual(value.kind, .unclassified)
        XCTAssertTrue(value.evidence.contains("유효하지 않아"))
    }
    func testRealInspectorRejectsCorruptedSignature() throws {
        // A copy of an ad-hoc, single-architecture binary from this build, with its CodeDirectory's identifier offset overwritten.
        let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("launchboard-collector")
        guard FileManager.default.fileExists(atPath: built.path) else { throw XCTSkip("built collector binary not found next to the test bundle") }
        let copy = try temporaryDirectory().appendingPathComponent("tampered")
        try FileManager.default.copyItem(at: built, to: copy)
        let inspector = SystemProvenanceInspector()
        XCTAssertEqual(inspector.signature(copy.path), .adHoc, "precondition: the intact copy validates as ad-hoc")
        var data = try Data(contentsOf: copy)
        let directory = try XCTUnwrap(data.lastRange(of: Data([0xFA, 0xDE, 0x0C, 0x02])), "CodeDirectory magic").lowerBound
        data.replaceSubrange((directory + 20)..<(directory + 24), with: [0xFF, 0xFF, 0xFF, 0x00])
        try data.write(to: copy)
        XCTAssertEqual(inspector.signature(copy.path), .invalid)
    }

    // MARK: #3 missing or unreadable targets

    func testLocationIsNotEvidenceForMissingOrUnreadableTargets() {
        fake.missing = ["/opt/example/gone", "/Applications/Example.app/Contents/MacOS/gone", "/Users/example/gone.py", "/Library/PrivilegedHelperTools/gone"]
        fake.denied = ["/Users/example/private/run"]
        XCTAssertEqual(classify(program: "/opt/example/gone").evidence, "실행 파일을 찾지 못했습니다.")
        XCTAssertEqual(classify(program: "/Applications/Example.app/Contents/MacOS/gone").kind, .unclassified)
        XCTAssertEqual(classify(program: "/Library/PrivilegedHelperTools/gone").kind, .unclassified)
        XCTAssertEqual(classify(args: ["/usr/bin/python3", "/Users/example/gone.py"]).evidence, "실행 스크립트를 찾지 못했습니다.")
        let denied = classify(program: "/Users/example/private/run")
        XCTAssertEqual(denied.kind, .unclassified)
        XCTAssertTrue(denied.evidence.contains("권한"))
        // The Homebrew label does not depend on the file.
        let brew = classify("homebrew.mxcl.example", program: "/opt/example/gone")
        XCTAssertEqual(brew.kind, .launched)
        XCTAssertTrue(brew.homebrew)
        // Inline commands have no file to check.
        XCTAssertEqual(classify(args: ["/bin/sh", "-c", "true"]).kind, .launched)
    }

    // MARK: #4 BundleProgram outside a bundle

    func testBundleProgramNeedsTheDefinitionsBundle() {
        let outside = classify(bundleProgram: "Contents/MacOS/agent")
        XCTAssertEqual(outside.kind, .unclassified)
        XCTAssertTrue(outside.evidence.contains("BundleProgram"))
        // With a real Program it is classified by that program, never by the BundleProgram claim.
        XCTAssertEqual(classify(program: "/opt/example/run", bundleProgram: "Contents/MacOS/agent").kind, .launched)
        // Inside a bundle, BundleProgram resolves against that bundle and must exist.
        let inBundle = "/Applications/Example.app/Contents/Library/LaunchAgents/dev.example.agent.plist"
        XCTAssertEqual(classify(path: inBundle, bundleProgram: "Contents/MacOS/agent").kind, .appInstalled)
        let target = ServiceProvenanceClassifier.launchTarget(DefinitionFacts(label: "x", path: inBundle, bundleProgram: "Contents/MacOS/agent"), environment: fake)
        XCTAssertEqual(target.executable, "/Applications/Example.app/Contents/MacOS/agent")
        XCTAssertNil(ServiceProvenanceClassifier.launchTarget(DefinitionFacts(label: "x", path: inBundle, bundleProgram: "../../../../opt/x"), environment: fake).executable)
    }

    // MARK: #5 symlinks re-pointed

    func testCacheFollowsTheCurrentSymlinkTarget() {
        let provider = ProvenanceProvider(inspector: fake)
        fake.links["/usr/local/bin/tool"] = "/usr/local/Cellar/tool/1.0/bin/tool"
        fake.signatures["/usr/local/Cellar/tool/1.0/bin/tool"] = .adHoc
        fake.signatures["/Applications/Tool.app/Contents/MacOS/tool"] = .team("EXAMPLE004")
        let facts = DefinitionFacts(label: "dev.example.tool", path: "/Library/LaunchAgents/dev.example.tool.plist", program: "/usr/local/bin/tool")
        let modified = Date(timeIntervalSince1970: 5)
        XCTAssertTrue(provider.provenance(for: facts, definitionModified: modified).homebrew)
        // Same definition, same mtimes (none), link now points into an app bundle.
        fake.links["/usr/local/bin/tool"] = "/Applications/Tool.app/Contents/MacOS/tool"
        let moved = provider.provenance(for: facts, definitionModified: modified)
        XCTAssertEqual(moved.kind, .appInstalled)
        XCTAssertEqual(provider.evaluations, 2)
        // A target that disappears is noticed too.
        fake.missing = ["/Applications/Tool.app/Contents/MacOS/tool"]
        XCTAssertEqual(provider.provenance(for: facts, definitionModified: modified).kind, .unclassified)
    }

    // MARK: #6 WorkingDirectory and relative scripts

    func testRelativeScriptsUseWorkingDirectory() {
        XCTAssertEqual(classify(args: ["/usr/bin/python3", "main.py"], workingDirectory: "/Users/example/server").evidence, "실행 대상이 python3 스크립트입니다.")
        XCTAssertEqual(classify(args: ["/usr/bin/python3", "./main.py"], workingDirectory: "/Users/example/server").kind, .launched)
        fake.bundles["/Applications/Example.app"] = AppBundleInfo(path: "/Applications/Example.app", displayName: "Example", bundleID: nil)
        let bundled = classify(args: ["/usr/bin/python3", "agent.py"], workingDirectory: "/Applications/Example.app/Contents/Resources")
        XCTAssertEqual(bundled.kind, .appInstalled)
        XCTAssertEqual(bundled.appName, "Example")
        // No usable WorkingDirectory: still an interpreter script, without location evidence.
        XCTAssertEqual(classify(args: ["/usr/bin/python3", "main.py"]).evidence, "실행 대상이 python3 스크립트입니다(상대 경로라 위치는 확인하지 않음).")
        XCTAssertEqual(classify(args: ["/usr/bin/python3", "main.py"], workingDirectory: "relative/dir").kind, .launched)
        // The placed script must exist like any other target.
        fake.missing = ["/Users/example/server/gone.py"]
        XCTAssertEqual(classify(args: ["/usr/bin/python3", "gone.py"], workingDirectory: "/Users/example/server").kind, .unclassified)
    }

    // MARK: Re-review: strict launchctl answers

    func testParserAcceptsOnlyACompleteBlockForTheRequestedJob() {
        let body = "\tmanaged_by = com.apple.xpc.ServiceManagement\n\tparent bundle identifier = dev.example.app\n"
        func parse(_ text: String) -> JobRegistration? { LaunchctlRegistrations.parse(text, domain: "gui/501", label: "dev.example.agent") }
        XCTAssertNotNil(parse("gui/501/dev.example.agent = {\n" + body + "}\n"))
        XCTAssertNil(parse("gui/501/dev.example.other = {\n" + body + "}"), "another job's header")
        XCTAssertNil(parse("gui/502/dev.example.agent = {\n" + body + "}"), "another domain")
        XCTAssertNil(parse("system = {\n" + body + "}\ngui/501/dev.example.agent = {\n}"), "fields under a different header first")
        XCTAssertNil(parse("gui/501/dev.example.agent = {\n" + body), "outer block never closes")
        XCTAssertNil(parse("gui/501/dev.example.agent = {\n" + body + "}\nextra = 1"), "content after the block")
        XCTAssertNil(parse("gui/501/dev.example.agent = {\n" + body + "\tinline = { a }\n}"), "unexpected brace form")
        XCTAssertNil(parse("gui/501/dev.example.agent = {\n\tnested = {\n" + body + "\t}\n}"), "fields only inside a nested block")
        XCTAssertNil(parse(""))
    }

    // MARK: Re-review: interpreter cache watches the script

    func testInterpreterCacheWatchesTheScriptNotTheInterpreter() {
        let provider = ProvenanceProvider(inspector: fake)
        let script = "/Users/example/server/main.py", python = "/usr/bin/python3"
        fake.mtimes[script] = Date(timeIntervalSince1970: 1); fake.mtimes[python] = Date(timeIntervalSince1970: 1)
        let facts = DefinitionFacts(label: "dev.example.py", path: "/Users/example/Library/LaunchAgents/dev.example.py.plist", arguments: [python, script])
        let modified = Date(timeIntervalSince1970: 9)
        XCTAssertEqual(provider.provenance(for: facts, definitionModified: modified).kind, .launched)
        fake.mtimes[python] = Date(timeIntervalSince1970: 2)
        _ = provider.provenance(for: facts, definitionModified: modified)
        XCTAssertEqual(provider.evaluations, 1, "an updated interpreter is not evidence")
        fake.denied = [script]
        XCTAssertEqual(provider.provenance(for: facts, definitionModified: modified).kind, .unclassified, "script became unreadable")
        fake.denied = []; fake.missing = [script]
        XCTAssertEqual(provider.provenance(for: facts, definitionModified: modified).evidence, "실행 스크립트를 찾지 못했습니다.")
        fake.missing = []; fake.mtimes[script] = Date(timeIntervalSince1970: 3)
        XCTAssertEqual(provider.provenance(for: facts, definitionModified: modified).kind, .launched)
        XCTAssertEqual(provider.evaluations, 4)
    }

    // MARK: Re-review: LaunchServices answers are checked on disk

    func testInstalledAppNeedsMatchingBundleOnDisk() {
        fake.signatures["/Library/Example/agent"] = .unknown
        // LaunchServices points at a path with no bundle (moved or deleted copy).
        fake.appPaths["dev.example.moved"] = "/Applications/Moved.app"
        XCTAssertEqual(classify(program: "/Library/Example/agent", associated: ["dev.example.moved"]).kind, .unclassified)
        // LaunchServices points at a bundle with a different identifier.
        fake.appPaths["dev.example.claimed"] = "/Applications/Other.app"
        fake.bundles["/Applications/Other.app"] = AppBundleInfo(path: "/Applications/Other.app", displayName: "Other", bundleID: "dev.example.other")
        XCTAssertEqual(classify(program: "/Library/Example/agent", associated: ["dev.example.claimed"]).kind, .unclassified)
        XCTAssertNil(ServiceProvenanceClassifier.installedAppBundle("dev.example.claimed", environment: fake))
        // Matching bundle: evidence.
        fake.bundles["/Applications/Moved.app"] = AppBundleInfo(path: "/Applications/Moved.app", displayName: "Moved", bundleID: "dev.example.moved")
        XCTAssertEqual(classify(program: "/Library/Example/agent", associated: ["dev.example.moved"]).appName, "Moved")
        // The SMAppService parent is checked the same way; a mismatch is reported as not found, with the ID launchd recorded.
        let registrations = FakeRegistrations()
        registrations.answers["dev.example.job"] = JobRegistration(managedBy: JobRegistration.serviceManagement, parentBundleID: "dev.example.claimed", programIdentifier: nil)
        let value = ProvenanceProvider(inspector: fake, registrations: registrations).registeredProvenance(domain: "gui/501", label: "dev.example.job", pid: 1)
        XCTAssertEqual(value?.appName, "dev.example.claimed")
        XCTAssertTrue(value?.evidence.contains("찾지 못했습니다") ?? false)
    }

    // MARK: Re-review: launchctl budget per scan

    func testRegistrationLookupsStayWithinCountAndTimeBudget() {
        let registrations = FakeRegistrations()
        let clock = registrations.clock
        let provider = ProvenanceProvider(inspector: fake, registrations: registrations, clock: { clock.now })
        let jobs = (0..<10).map { (label: "dev.example.job\($0)", pid: Optional(100 + $0)) }
        // Count budget: 6 per scan; the rest are deferred, then reached on the next scan.
        var first = provider.registeredProvenances(domain: "gui/501", jobs: jobs)
        XCTAssertEqual(registrations.asked.count, 6)
        let deferred = first.values.compactMap { $0 }.filter { $0.evidence == ServiceProvenance.registrationDeferred.evidence }
        XCTAssertEqual(deferred.count, 4)
        XCTAssertTrue(deferred.allSatisfy { $0.kind == .unclassified })
        first = provider.registeredProvenances(domain: "gui/501", jobs: jobs)
        XCTAssertEqual(registrations.asked.count, 10)
        XCTAssertEqual(first.values.compactMap { $0 }.count, 0, "all answered (none is SMAppService) and nothing deferred")
        _ = provider.registeredProvenances(domain: "gui/501", jobs: jobs)
        XCTAssertEqual(registrations.asked.count, 10, "cached")
        // Hanging launchctl (1.5 s against the 1 s cap): each call gets at most the remaining budget, times out, is deferred and
        // not cached; the phase ends at the budget.
        let slow = FakeRegistrations(); slow.secondsPerCall = 1.5
        let slowClock = slow.clock
        let slowProvider = ProvenanceProvider(inspector: fake, registrations: slow, clock: { slowClock.now })
        let slowResult = slowProvider.registeredProvenances(domain: "gui/501", jobs: jobs)
        XCTAssertEqual(slow.asked.count, 2)
        XCTAssertEqual(slow.timeouts, [1, 1])
        XCTAssertLessThanOrEqual(slowClock.now, slowProvider.registrationSeconds + slowProvider.registrationMinimumCall)
        XCTAssertTrue(slowResult.values.allSatisfy { $0?.evidence == ServiceProvenance.registrationDeferred.evidence })
        _ = slowProvider.registeredProvenances(domain: "gui/501", jobs: jobs)
        XCTAssertEqual(slow.asked.prefix(2), slow.asked.suffix(2), "timed-out jobs are asked again first")
    }

    func testWholeLookupPhaseIncludingBundleSearchEndsWithinBudget() {
        // launchctl answers in 0.4 s; each LaunchServices/Info.plist step costs 0.1 s (below the 0.2 s minimum call).
        let registrations = FakeRegistrations(); registrations.secondsPerCall = 0.4
        let clock = registrations.clock
        fake.onLookup = { clock.now += 0.1 }
        fake.appPaths["dev.example.app"] = "/nonexistent/Example.app"
        fake.bundles["/nonexistent/Example.app"] = AppBundleInfo(path: "/nonexistent/Example.app", displayName: "Example", bundleID: "dev.example.app")
        let jobs = (0..<6).map { (label: "dev.example.sm\($0)", pid: Optional(200 + $0)) }
        for job in jobs { registrations.answers[job.label] = JobRegistration(managedBy: JobRegistration.serviceManagement, parentBundleID: "dev.example.app", programIdentifier: nil) }
        let provider = ProvenanceProvider(inspector: fake, registrations: registrations, clock: { clock.now })
        let first = provider.registeredProvenances(domain: "gui/501", jobs: jobs)
        XCTAssertLessThanOrEqual(clock.now, provider.registrationSeconds + provider.registrationMinimumCall, "elapsed \(clock.now)")
        let finished = first.filter { $0.value?.kind == .appInstalled }.map(\.key).sorted()
        XCTAssertEqual(finished, ["dev.example.sm0", "dev.example.sm1"])
        // sm2's launchctl answer arrived in time but its bundle search ran past the budget: deferred, answer kept.
        XCTAssertEqual(first["dev.example.sm2"]??.evidence, ServiceProvenance.registrationDeferred.evidence)
        XCTAssertEqual(registrations.asked, ["dev.example.sm0", "dev.example.sm1", "dev.example.sm2"])
        // Next scan: sm2 is finished without calling launchctl again; the rest continue within a fresh budget.
        clock.now = 100
        let second = provider.registeredProvenances(domain: "gui/501", jobs: jobs)
        XCTAssertEqual(second["dev.example.sm2"]??.kind, .appInstalled)
        XCTAssertEqual(registrations.asked.filter { $0 == "dev.example.sm2" }.count, 1)
        XCTAssertLessThanOrEqual(clock.now - 100, provider.registrationSeconds + provider.registrationMinimumCall)
    }

    // MARK: Coordinator decision: self-claimed associations and vendor/helper locations

    func testAssociatedBundleIDCountsOnlyForAnInstalledApp() {
        fake.signatures["/Library/Example/agent"] = .unknown
        // Not installed: not evidence, and nothing else is left.
        XCTAssertEqual(classify(program: "/Library/Example/agent", associated: ["dev.example.fake"]).kind, .unclassified)
        // Not installed, but another rule still applies (user location → launched).
        XCTAssertEqual(classify(program: "/Users/example/bin/agent", associated: ["dev.example.fake"]).kind, .launched)
        // Installed: evidence, with the name taken from the installed app; the first installed ID of the list wins.
        fake.appPaths["dev.example.real"] = "/Applications/Real.app"
        fake.bundles["/Applications/Real.app"] = AppBundleInfo(path: "/Applications/Real.app", displayName: "Real App", bundleID: "dev.example.real")
        let real = classify(program: "/Library/Example/agent", associated: ["dev.example.fake", "dev.example.real"])
        XCTAssertEqual(real.kind, .appInstalled)
        XCTAssertEqual(real.appName, "Real App")
        XCTAssertTrue(real.evidence.contains("Real App"))
    }

    func testVendorAndHelperLocationsNeedAValidTeamSignature() {
        let vendor = "/Users/example/Library/Application Support/Evil Vendor/agent"
        let helper = "/Library/PrivilegedHelperTools/dev.example.helper"
        // Unsigned or ad-hoc in a vendor folder: the person's own location rule applies, not "app installed".
        fake.signatures[vendor] = .unsigned
        XCTAssertEqual(classify(program: vendor).kind, .launched)
        fake.signatures[helper] = .adHoc
        XCTAssertEqual(classify(program: helper).evidence, "실행 파일이 ad-hoc 서명입니다(배포용 서명 없음).")
        // Invalid signatures never qualify, and nothing else is left.
        fake.signatures[helper] = .invalid
        XCTAssertEqual(classify(program: helper).kind, .unclassified)
        fake.signatures["/Library/Application Support/Evil Vendor/agent"] = .invalid
        XCTAssertEqual(classify(program: "/Library/Application Support/Evil Vendor/agent").kind, .unclassified)
        // A script in a vendor folder has no signature of its own: interpreter rule.
        XCTAssertEqual(classify(args: ["/bin/sh", "/Library/Application Support/Evil Vendor/run.sh"]).kind, .launched)
        // Valid Team ID: the location adds the vendor name.
        fake.signatures[vendor] = .team("EXAMPLE010")
        let signed = classify(program: vendor)
        XCTAssertEqual(signed.kind, .appInstalled)
        XCTAssertEqual(signed.appName, "Evil Vendor")
        XCTAssertTrue(signed.evidence.contains("EXAMPLE010"))
    }

    // MARK: #7 names

    func testNamesAreCleanedCappedAndNeverPaths() {
        XCTAssertNil(ServiceProvenance.displayName("/Users/example/secret"))
        XCTAssertNil(ServiceProvenance.displayName("~/secret"))
        XCTAssertEqual(ServiceProvenance.displayName("  Example\tApp  "), "ExampleApp")
        let heavy = String(repeating: "👩‍👩‍👧‍👦", count: 40)
        let capped = ServiceProvenance.displayName(heavy)
        XCTAssertLessThanOrEqual(capped?.utf8.count ?? 0, ServiceProvenance.maxNameBytes)
        XCTAssertTrue(capped?.hasSuffix("…") ?? false)
        // A path-shaped display name falls back to the bundle ID, then the file name.
        fake.bundles["/Applications/Odd.app"] = AppBundleInfo(path: "/Applications/Odd.app", displayName: "/Users/example/secret", bundleID: "dev.example.odd")
        XCTAssertEqual(classify(program: "/Applications/Odd.app/Contents/MacOS/odd").appName, "dev.example.odd")
        fake.bundles["/Applications/Odder.app"] = AppBundleInfo(path: "/Applications/Odder.app", displayName: "/a", bundleID: "/b")
        XCTAssertEqual(classify(program: "/Applications/Odder.app/Contents/MacOS/odd").appName, "Odder")
        let value = classify(program: "/Applications/Odd.app/Contents/MacOS/odd")
        XCTAssertFalse(value.evidence.contains("/Users/example"))
        XCTAssertTrue(value.isWireValid)
    }
}
