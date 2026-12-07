import XCTest
@testable import LaunchBoardCore

/// Synthetic file system and signatures: every path, app, vendor and team ID here is invented.
final class FakeInspector: ProvenanceInspecting, @unchecked Sendable {
    let home = "/Users/example"
    var signatures: [String: CodeSignature] = [:]
    var bundles: [String: AppBundleInfo] = [:]
    var appNames: [String: String] = [:]
    var links: [String: String] = [:]
    var files: Set<String> = []
    var mtimes: [String: Date] = [:]
    /// Paths that are gone or unreadable; everything else counts as present so rules can be tested by location alone.
    var missing: Set<String> = []
    var denied: Set<String> = []
    var appPaths: [String: String] = [:]
    /// Called on every LaunchServices and Info.plist lookup, to let a test charge time to a synthetic clock.
    var onLookup: (() -> Void)?
    private(set) var signatureLookups = 0
    func resolvingSymlinks(_ path: String) -> String { links[path] ?? path }
    func exists(_ path: String) -> Bool { files.contains(path) || signatures[path] != nil }
    func fileStatus(_ path: String) -> FileStatus { denied.contains(path) ? .denied : missing.contains(path) ? .missing : .present }
    func appBundlePath(bundleIdentifier: String) -> String? { onLookup?(); return appPaths[bundleIdentifier] }
    func modificationDate(_ path: String) -> Date? { mtimes[path] }
    func signature(_ path: String) -> CodeSignature { signatureLookups += 1; return signatures[path] ?? .missing }
    func bundle(at path: String) -> AppBundleInfo? { onLookup?(); return bundles[path] }
    func appName(bundleIdentifier: String) -> String? { appNames[bundleIdentifier] }
}

final class ServiceProvenanceTests: XCTestCase {
    let fake = FakeInspector()
    func classify(_ label: String = "dev.example.job", path: String = "/Library/LaunchAgents/dev.example.job.plist", program: String? = nil, args: [String] = [],
                  bundleProgram: String? = nil, associated: [String] = [], workingDirectory: String? = nil) -> ServiceProvenance {
        ServiceProvenanceClassifier.classify(DefinitionFacts(label: label, path: path, program: program, arguments: args, bundleProgram: bundleProgram,
                                                             associatedBundleIDs: associated, workingDirectory: workingDirectory), environment: fake)
    }

    // MARK: macOS

    func testSystemDefinitionIsMacOSWithoutLookingAtLabelOrExecutable() {
        let value = classify("dev.example.notapple", path: "/System/Library/LaunchDaemons/dev.example.notapple.plist", program: "/opt/example/bin/tool")
        XCTAssertEqual(value.kind, .macOS)
        XCTAssertTrue(value.evidence.contains("/System/Library/LaunchDaemons"))
        XCTAssertEqual(fake.signatureLookups, 0, "/System definitions skip the signature check")
    }
    func testAppleLabelNeedsAppleSignature() {
        fake.signatures["/Library/Apple/usr/libexec/exampled"] = .apple
        XCTAssertEqual(classify("com.apple.exampled", program: "/Library/Apple/usr/libexec/exampled").kind, .macOS)
        // Same label, third-party signature: the label alone is not evidence.
        fake.signatures["/Library/Example/exampled"] = .team("EXAMPLE001")
        XCTAssertEqual(classify("com.apple.exampled", program: "/Library/Example/exampled").kind, .appInstalled)
        // Apple-signed binary under a non-Apple label is not macOS either.
        fake.signatures["/usr/bin/example"] = .apple
        let value = classify("dev.example.wrapper", path: "/Users/example/Library/LaunchAgents/dev.example.wrapper.plist", program: "/usr/bin/example")
        XCTAssertEqual(value.kind, .unclassified)
        // An Apple label running an interpreter never counts: the interpreter's signature says nothing about the script.
        fake.signatures["/bin/sh"] = .apple
        XCTAssertEqual(classify("com.apple.fake", args: ["/bin/sh", "/Users/example/fake.sh"]).kind, .launched)
    }

    // MARK: App installed

    func testExecutableInsideAppBundleNamesTheOutermostApp() {
        fake.bundles["/Applications/Example Studio.app"] = AppBundleInfo(path: "/Applications/Example Studio.app", displayName: "Example Studio", bundleID: "dev.example.studio")
        let nested = "/Applications/Example Studio.app/Contents/Library/LoginItems/Helper.app/Contents/MacOS/Helper"
        fake.signatures[nested] = .adHoc
        let value = classify(program: nested)
        XCTAssertEqual(value.kind, .appInstalled)
        XCTAssertEqual(value.appName, "Example Studio")
        XCTAssertEqual(value.evidence, "실행 파일이 ‘Example Studio’ 앱 번들 안에 있습니다.")
        // No display name: bundle ID; no Info.plist at all: the bundle's file name.
        fake.bundles["/Applications/NoName.app"] = AppBundleInfo(path: "/Applications/NoName.app", displayName: nil, bundleID: "dev.example.noname")
        XCTAssertEqual(classify(program: "/Applications/NoName.app/Contents/MacOS/agent").appName, "dev.example.noname")
        XCTAssertEqual(classify(program: "/Applications/Bare.app/Contents/MacOS/agent").appName, "Bare")
    }
    func testSMAppServiceMarkers() {
        fake.bundles["/Applications/Example.app"] = AppBundleInfo(path: "/Applications/Example.app", displayName: "Example", bundleID: "dev.example.app")
        let inBundle = classify(path: "/Applications/Example.app/Contents/Library/LaunchAgents/dev.example.agent.plist", bundleProgram: "Contents/MacOS/agent")
        XCTAssertEqual(inBundle.kind, .appInstalled)
        XCTAssertEqual(inBundle.appName, "Example")
        XCTAssertTrue(inBundle.evidence.contains("BundleProgram"))
        XCTAssertEqual(classify(path: "/Applications/Example.app/Contents/Library/LaunchDaemons/dev.example.daemon.plist", program: "/usr/bin/true").appName, "Example")
        // BundleProgram is not evidence outside a bundle; an associated bundle ID of an installed app still is.
        fake.appPaths["dev.example.app"] = "/Applications/Example.app"
        XCTAssertEqual(classify(bundleProgram: "Contents/MacOS/agent", associated: ["dev.example.app"]).appName, "Example")
        // An associated ID that is not installed is not evidence: other rules decide, here nothing is left.
        fake.signatures["/Library/Example/updater"] = .unknown
        XCTAssertEqual(classify(program: "/Library/Example/updater", associated: ["dev.example.unresolved"]).kind, .unclassified)
    }
    func testPrivilegedHelperAndApplicationSupportVendor() {
        fake.signatures["/Library/PrivilegedHelperTools/dev.example.helper"] = .team("EXAMPLE005")
        let helper = classify(program: "/Library/PrivilegedHelperTools/dev.example.helper")
        XCTAssertEqual(helper.kind, .appInstalled)
        XCTAssertTrue(helper.evidence.contains("PrivilegedHelperTools") && helper.evidence.contains("EXAMPLE005"), helper.evidence)
        XCTAssertNil(helper.appName)
        fake.appPaths["dev.example.vpn"] = "/Applications/Example VPN.app"
        fake.bundles["/Applications/Example VPN.app"] = AppBundleInfo(path: "/Applications/Example VPN.app", displayName: "Example VPN", bundleID: "dev.example.vpn")
        XCTAssertEqual(classify(program: "/Library/PrivilegedHelperTools/dev.example.helper", associated: ["dev.example.vpn"]).appName, "Example VPN")
        fake.signatures["/Library/Application Support/Example Vendor/bin/updater"] = .team("EXAMPLE006")
        let vendor = classify(args: ["/Library/Application Support/Example Vendor/bin/updater", "--daemon"])
        XCTAssertEqual(vendor.kind, .appInstalled)
        XCTAssertEqual(vendor.appName, "Example Vendor")
        fake.signatures["/Users/example/Library/Application Support/Example Sync/agent"] = .team("EXAMPLE007")
        XCTAssertEqual(classify(program: "/Users/example/Library/Application Support/Example Sync/agent").appName, "Example Sync")
        // Directly in Application Support there is no vendor folder: not evidence; the home location makes it launched.
        XCTAssertEqual(classify(program: "/Users/example/Library/Application Support/agent").kind, .launched)
    }
    func testDeveloperIDSignatureIsAppInstalledAndBeatsUserLocation() {
        fake.signatures["/Users/example/bin/vendor-tool"] = .team("EXAMPLE002")
        let value = classify(program: "/Users/example/bin/vendor-tool")
        XCTAssertEqual(value.kind, .appInstalled)
        XCTAssertTrue(value.evidence.contains("EXAMPLE002"))
    }

    // MARK: Launched

    func testInterpreterScripts() {
        XCTAssertEqual(classify(args: ["/usr/bin/python3", "-u", "/Users/example/server/main.py"]).evidence, "실행 대상이 python3 스크립트입니다.")
        XCTAssertEqual(classify(args: ["/opt/example/python3.12", "/srv/example/app.py"]).kind, .launched)
        XCTAssertEqual(classify(args: ["/usr/bin/env", "-S", "PORT=1", "node", "/Users/example/app.js"]).evidence, "실행 대상이 node 스크립트입니다.")
        XCTAssertEqual(classify(args: ["/bin/bash", "-c", "echo synthetic"]).evidence, "bash로 명령(-c)을 직접 실행합니다.")
        XCTAssertEqual(classify(args: ["/usr/bin/python3", "-m", "http.server"]).evidence, "python3 모듈(-m)을 실행합니다.")
        XCTAssertEqual(classify(args: ["/usr/bin/java", "-Xmx1g", "-jar", "/Users/example/app.jar"]).kind, .launched)
        XCTAssertEqual(classify(args: ["deno", "run", "/Users/example/app.ts"]).evidence, "실행 대상이 deno 스크립트입니다.")
        // Program plus ProgramArguments: argv[0] is not the script.
        XCTAssertEqual(classify(program: "/bin/zsh", args: ["zsh", "/Users/example/job.zsh"]).evidence, "실행 대상이 zsh 스크립트입니다.")
        // A script shipped inside an app is that app's, even when an interpreter runs it.
        fake.bundles["/Applications/Example.app"] = AppBundleInfo(path: "/Applications/Example.app", displayName: "Example", bundleID: nil)
        let bundled = classify(args: ["/usr/bin/python3", "/Applications/Example.app/Contents/Resources/agent.py"])
        XCTAssertEqual(bundled.kind, .appInstalled)
        XCTAssertEqual(bundled.evidence, "실행 스크립트가 ‘Example’ 앱 번들 안에 있습니다.")
        // Interpreter with no script: no evidence.
        XCTAssertEqual(classify(args: ["/usr/bin/python3"]).kind, .unclassified)
    }
    func testHomebrewIsLaunchedWithBadge() {
        let byLabel = classify("homebrew.mxcl.example", path: "/Users/example/Library/LaunchAgents/homebrew.mxcl.example.plist", args: ["/opt/homebrew/opt/example/bin/exampled"])
        XCTAssertEqual(byLabel.kind, .launched)
        XCTAssertTrue(byLabel.homebrew)
        fake.links["/usr/local/bin/exampled"] = "/usr/local/Cellar/example/1.0/bin/exampled"
        fake.signatures["/usr/local/Cellar/example/1.0/bin/exampled"] = .adHoc
        let byPath = classify(program: "/usr/local/bin/exampled")
        XCTAssertEqual(byPath.kind, .launched)
        XCTAssertTrue(byPath.homebrew)
        XCTAssertEqual(byPath.evidence, "실행 파일이 Homebrew 경로에 있습니다.")
        // A Homebrew interpreter running the person's own script is launched, but not a Homebrew service.
        let node = classify(args: ["/opt/homebrew/bin/node", "/Users/example/app.js"])
        XCTAssertEqual(node.kind, .launched)
        XCTAssertFalse(node.homebrew)
    }
    func testUserLocationsAndUnsignedBinaries() {
        fake.signatures["/Users/example/bin/tool"] = .apple
        XCTAssertEqual(classify(program: "~/bin/tool").evidence, "실행 파일이 앱 번들 밖 사용자 경로(홈 폴더)에 있습니다.")
        XCTAssertEqual(classify(program: "/opt/example/bin/tool").kind, .launched)
        fake.signatures["/Library/Example/tool"] = .adHoc
        XCTAssertEqual(classify(program: "/Library/Example/tool").evidence, "실행 파일이 ad-hoc 서명입니다(배포용 서명 없음).")
        fake.signatures["/Library/Example/plain"] = .unsigned
        XCTAssertEqual(classify(program: "/Library/Example/plain").kind, .launched)
    }

    // MARK: Unclassified

    func testUnclassifiedBoundaries() {
        XCTAssertEqual(ServiceProvenanceClassifier.classify(DefinitionFacts(status: .missing, label: "x", path: nil), environment: fake).kind, .unclassified)
        XCTAssertEqual(ServiceProvenanceClassifier.classify(DefinitionFacts(status: .duplicate, label: "x", path: nil), environment: fake).kind, .unclassified)
        let denied = ServiceProvenanceClassifier.classify(DefinitionFacts(status: .unreadable(.permissionDenied), label: "x", path: "/Library/LaunchDaemons/x.plist"), environment: fake)
        XCTAssertEqual(denied.kind, .unclassified)
        XCTAssertTrue(denied.evidence.contains("권한"))
        fake.signatures["/Library/Example/secret"] = .denied
        XCTAssertEqual(classify(program: "/Library/Example/secret").evidence, "실행 파일을 읽을 권한이 없어 서명을 확인하지 못했습니다.")
        XCTAssertEqual(classify(program: "/Library/Example/gone").evidence, "실행 파일을 찾지 못했습니다.")
        XCTAssertEqual(classify().evidence, "정의에 실행 파일(Program·ProgramArguments)이 없습니다.")
        XCTAssertEqual(classify(program: "not-on-path").kind, .unclassified)
        fake.signatures["/Library/Example/odd"] = .unknown
        XCTAssertEqual(classify(program: "/Library/Example/odd").kind, .unclassified)
    }
    func testBarePathNameUsesLaunchdDefaultPath() {
        fake.signatures["/usr/bin/caffeinate-example"] = .adHoc
        XCTAssertEqual(classify(program: "caffeinate-example").kind, .launched)
    }
    func testEvidenceNeverCarriesUserPaths() {
        fake.signatures["/Users/example/private/project/run"] = .unsigned
        for value in [classify(program: "/Users/example/private/project/run"), classify(args: ["/bin/sh", "/Users/example/private/job.sh"])] {
            XCTAssertFalse(value.evidence.contains("/Users/example"), value.evidence)
            XCTAssertTrue(value.isWireValid)
        }
    }

    // MARK: Cache

    func testCacheReusesUntilDefinitionOrExecutableChanges() {
        let provider = ProvenanceProvider(inspector: fake)
        let exe = "/Library/Example/daemon"
        fake.signatures[exe] = .team("EXAMPLE003")
        fake.mtimes[exe] = Date(timeIntervalSince1970: 1)
        let facts = DefinitionFacts(label: "dev.example.daemon", path: "/Library/LaunchDaemons/dev.example.daemon.plist", program: exe)
        let defTime = Date(timeIntervalSince1970: 10)
        XCTAssertEqual(provider.provenance(for: facts, definitionModified: defTime).kind, .appInstalled)
        XCTAssertEqual(provider.provenance(for: facts, definitionModified: defTime).kind, .appInstalled)
        XCTAssertEqual(provider.evaluations, 1)
        XCTAssertEqual(fake.signatureLookups, 1)
        // Executable replaced (updated app): re-evaluated.
        fake.signatures[exe] = .adHoc
        fake.mtimes[exe] = Date(timeIntervalSince1970: 2)
        XCTAssertEqual(provider.provenance(for: facts, definitionModified: defTime).kind, .launched)
        XCTAssertEqual(provider.evaluations, 2)
        // Definition edited: re-evaluated.
        _ = provider.provenance(for: facts, definitionModified: Date(timeIntervalSince1970: 11))
        XCTAssertEqual(provider.evaluations, 3)
    }

    func testScanAttachesProvenanceAndFailsClosedOnDuplicates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lb-prov-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ name: String, _ plist: [String: Any]) throws {
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: root.appendingPathComponent(name))
        }
        try write("a.plist", ["Label": "dev.example.script", "ProgramArguments": ["/usr/bin/python3", "/Users/example/a.py"]])
        try write("b.plist", ["Label": "dev.example.dup", "Program": "/opt/example/one"])
        try write("c.plist", ["Label": "dev.example.dup", "Program": "/opt/example/two"])
        let provider = ProvenanceProvider(inspector: fake)
        let result = ServiceLoader.scan(runtime: ["dev.example.runtimeonly": RuntimeEntry(pid: 7, exit: 0)], domain: "gui/501",
                                        roots: [DefinitionRoot(url: root, domain: "gui/501", observed: true)], provenance: provider)
        let byLabel = Dictionary(uniqueKeysWithValues: result.services.map { ($0.label, $0.provenance) })
        XCTAssertEqual(byLabel["dev.example.script"]?.kind, .launched)
        XCTAssertEqual(byLabel["dev.example.dup"]?.kind, .unclassified)
        XCTAssertEqual(byLabel["dev.example.dup"]?.evidence, ServiceProvenance.duplicateDefinition.evidence)
        XCTAssertEqual(byLabel["dev.example.runtimeonly"]?.evidence, ServiceProvenance.noDefinition.evidence)
    }

    // MARK: Wire compatibility

    func testOlderCollectorSnapshotsShowAsUnclassifiedNotErrors() throws {
        func decode(_ object: [String: Any]) throws -> Service {
            Service(snapshot: try JSONDecoder().decode(ServiceSnapshot.self, from: JSONSerialization.data(withJSONObject: object)))
        }
        let base: [String: Any] = ["domain": "gui/501", "label": "dev.example.old", "state": "running", "observed": true, "pid": 9, "lastExitStatus": 0, "scheduled": false, "hasDefinition": true]
        var added = base; added["origin"] = "added"
        let fromAdded = try decode(added).provenance
        XCTAssertEqual(fromAdded.kind, .unclassified)
        XCTAssertTrue(fromAdded.legacyCollector)
        XCTAssertTrue(fromAdded.evidence.contains("구버전 수집기"))
        var system = base; system["origin"] = "macOS"
        XCTAssertEqual(try decode(system).provenance.kind, .macOS, "the old /System answer is real evidence")
        XCTAssertEqual(try decode(base).provenance.kind, .unclassified, "pre-0.3.2 collectors send no origin")
        // Values from a future collector degrade instead of failing the snapshot.
        var future = base; future["origin"] = "futureOrigin"; future["provenance"] = ["kind": "futureKind", "evidence": "synthetic", "extra": 1]
        let decoded = try decode(future)
        XCTAssertEqual(decoded.origin, .unknown)
        XCTAssertEqual(decoded.provenance.kind, .unclassified)
        XCTAssertFalse(decoded.provenance.legacyCollector)
    }

    /// The 0.3.2 client's decoder: a strict three-value `origin` and no `provenance` key.
    private struct OldServiceSnapshot: Decodable {
        enum OldOrigin: String, Decodable { case macOS, added, unknown }
        let domain: String
        let label: String
        let origin: OldOrigin?
    }
    func testNewSnapshotDecodesWithOldClientShape() throws {
        fake.signatures["/opt/example/tool"] = .unsigned
        var service = Service(label: "dev.example.new", domain: "gui/501", path: "/Library/LaunchAgents/dev.example.new.plist", runtime: RuntimeEntry(pid: 3, exit: 0))
        service.provenance = classify(program: "/opt/example/tool")
        var installed = Service(label: "dev.example.helper", domain: "system", path: "/Library/LaunchDaemons/dev.example.helper.plist")
        installed.provenance = ServiceProvenance(kind: .appInstalled, evidence: "synthetic", appName: "Example")
        for item in [service, installed] {
            let data = try JSONEncoder().encode(ServiceSnapshot(service: item, metrics: nil))
            let old = try JSONDecoder().decode(OldServiceSnapshot.self, from: data)
            XCTAssertEqual(old.origin, .added, "the legacy field keeps its path-based meaning")
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(object["path"])
            let wire = try XCTUnwrap(object["provenance"] as? [String: Any])
            XCTAssertNil(wire["manual"]); XCTAssertNil(wire["legacyCollector"])
            XCTAssertEqual(Service(snapshot: try JSONDecoder().decode(ServiceSnapshot.self, from: data)).provenance, item.provenance)
        }
    }
    func testOversizedProvenanceDegradesOneRowInsteadOfRejectingTheServer() throws {
        func snapshot(_ provenance: ServiceProvenance) -> MonitorSnapshot {
            MonitorSnapshot(serverID: ServerID(UUID()), collectorSessionID: CollectorSessionID(), sequence: 1, observedAt: Date(), generatedAt: Date(),
                            collection: CollectionStatus(state: .ok, lastAttemptAt: nil, lastSuccessAt: nil, consecutiveFailures: 0, lastError: nil),
                            store: StoreStatus(available: true, lastError: nil, lastWriteAt: nil, rawRetentionSeconds: 1, aggregateRetentionSeconds: 1, maxRawRows: 1, maxAggregateRows: 1),
                            services: [ServiceSnapshot(domain: "gui/501", label: "x", state: .running, observed: true, pid: 1, lastExitStatus: 0, scheduled: false, hasDefinition: true,
                                                       metrics: nil, provenance: provenance)],
                            definitionWarnings: 0, emptyDefinitions: 0)
        }
        for bad in [ServiceProvenance(kind: .launched, evidence: String(repeating: "x", count: 600)), ServiceProvenance(kind: .appInstalled, evidence: "ok", appName: "bad\nname")] {
            let value = snapshot(bad)
            XCTAssertNoThrow(try MonitorValidation.check(value), "one odd row must not hide the whole server")
            let shown = Service(snapshot: value.services[0]).provenance
            XCTAssertEqual(shown.kind, .unclassified)
            XCTAssertNil(shown.appName)
            XCTAssertFalse(shown.evidence.contains("bad"))
        }
        let good = ServiceProvenance(kind: .launched, evidence: "ok")
        XCTAssertEqual(Service(snapshot: snapshot(good).services[0]).provenance, good)
    }
    func testHostileNamesFromFilesStayWireValid() {
        let long = String(repeating: "가", count: 400)
        fake.bundles["/Applications/Hostile.app"] = AppBundleInfo(path: "/Applications/Hostile.app", displayName: "Evil\n\u{1B}[31m" + long, bundleID: "dev.example.hostile")
        fake.signatures["/Library/Example/teamtool"] = .team("TEAM\n" + long)
        fake.appPaths["dev.example.hostile"] = "/Applications/Hostile.app"
        fake.signatures["/Library/Application Support/\(long)\n/bin/agent"] = .team("EXAMPLE008")
        fake.signatures["/Library/PrivilegedHelperTools/x"] = .team("EXAMPLE009")
        let values = [classify(program: "/Applications/Hostile.app/Contents/MacOS/agent"),
                      classify(program: "/Library/Application Support/\(long)\n/bin/agent"),
                      classify(program: "/Library/Example/teamtool"),
                      classify(program: "/Library/Example/missing", associated: ["dev.example.hostile"]),
                      classify(program: "/Library/PrivilegedHelperTools/x", associated: ["\u{7}"])]
        for value in values {
            XCTAssertEqual(value.kind, .appInstalled)
            XCTAssertTrue(value.isWireValid, value.evidence)
            XCTAssertLessThanOrEqual(value.appName?.count ?? 0, ServiceProvenance.maxNameCharacters)
        }
        XCTAssertNil(values[4].appName, "a control-only bundle ID resolves to no installed app")
        XCTAssertEqual(ServiceProvenance.displayName(" \n "), nil)
    }

    // MARK: Manual overrides

    func testOverridesSaveRestoreAndRevert() throws {
        let suite = "lb-origin-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let automatic = ServiceProvenance(kind: .unclassified, evidence: "근거 부족", appName: nil)
        var overrides = ProvenanceOverrides(defaults: defaults)
        overrides.set(.launched, for: "local|gui/501/dev.example.a")
        overrides.set(.macOS, for: "11111111-1111-4111-8111-111111111111|system/dev.example.b")
        overrides.save(to: defaults)

        let restored = ProvenanceOverrides(defaults: defaults)
        XCTAssertEqual(restored, overrides)
        let applied = restored.apply(automatic, key: "local|gui/501/dev.example.a")
        XCTAssertEqual(applied.kind, .launched)
        XCTAssertTrue(applied.manual)
        XCTAssertTrue(applied.evidence.hasPrefix("직접 지정"))
        XCTAssertTrue(applied.evidence.contains("근거 부족"), "the automatic evidence stays visible")
        XCTAssertEqual(restored.apply(automatic, key: "local|gui/501/other"), automatic)
        XCTAssertEqual(restored.kind(for: "11111111-1111-4111-8111-111111111111|system/dev.example.b"), .macOS, "remote services are keyed by server ID")

        var reverted = restored
        reverted.set(nil, for: "local|gui/501/dev.example.a")
        reverted.set(nil, for: "11111111-1111-4111-8111-111111111111|system/dev.example.b")
        reverted.save(to: defaults)
        XCTAssertNil(defaults.object(forKey: ProvenanceOverrides.key))
        XCTAssertEqual(ProvenanceOverrides(defaults: defaults).apply(automatic, key: "local|gui/501/dev.example.a"), automatic)
    }
    func testOverrideKeepsAppNameOnlyForMatchingKindAndPreservesUnknownValues() {
        let automatic = ServiceProvenance(kind: .appInstalled, evidence: "e", appName: "Example", homebrew: false)
        var overrides = ProvenanceOverrides(raw: ["k1": "appInstalled", "k2": "launched", "k3": "futureKind"])
        XCTAssertEqual(overrides.apply(automatic, key: "k1").appName, "Example")
        XCTAssertNil(overrides.apply(automatic, key: "k2").appName)
        XCTAssertEqual(overrides.apply(automatic, key: "k3"), automatic, "an unknown stored value is ignored")
        overrides.set(.macOS, for: "k1")
        XCTAssertEqual(overrides.raw["k3"], "futureKind", "and kept for the app version that wrote it")
    }
}
