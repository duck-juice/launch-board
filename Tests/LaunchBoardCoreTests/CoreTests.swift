import XCTest
@testable import LaunchBoardCore
final class CoreTests: XCTestCase {
    func testDefinitionOriginRequiresDirectoryEvidence() {
        XCTAssertEqual(ServiceOrigin.classify(path: "/System/Library/LaunchAgents/com.example.test.plist"), .macOS)
        XCTAssertEqual(ServiceOrigin.classify(path: "/System/Library/LaunchDaemons/com.example.test.plist"), .macOS)
        XCTAssertEqual(ServiceOrigin.classify(path: "/Library/LaunchDaemons/com.apple.vendor.plist"), .added)
        XCTAssertEqual(ServiceOrigin.classify(path: "/Users/example/Library/LaunchAgents/com.apple.vendor.plist", home: URL(fileURLWithPath: "/Users/example")), .added)
        XCTAssertEqual(ServiceOrigin.classify(path: "/Users/example/other/Library/LaunchAgents/fake.plist", home: URL(fileURLWithPath: "/Users/example")), .unknown)
        XCTAssertEqual(ServiceOrigin.classify(path: "/Library/Other/com.apple.vendor.plist"), .unknown)
        XCTAssertEqual(ServiceOrigin.classify(path: nil), .unknown)
    }

    func testSnapshotOriginPreservesLegacyUnknownWithoutSendingPath() throws {
        let service = Service(label: "com.apple.vendor", domain: "system", path: "/Library/LaunchDaemons/com.apple.vendor.plist")
        let encoded = try JSONEncoder().encode(ServiceSnapshot(service: service, metrics: nil))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["origin"] as? String, "added")
        XCTAssertNil(object["path"])
        XCTAssertEqual(Service(snapshot: try JSONDecoder().decode(ServiceSnapshot.self, from: encoded)).origin, .added)
        var old = object
        old.removeValue(forKey: "origin")
        let oldData = try JSONSerialization.data(withJSONObject: old)
        XCTAssertEqual(Service(snapshot: try JSONDecoder().decode(ServiceSnapshot.self, from: oldData)).origin, .unknown)
    }
    func testRunningAndWaitingAndFailure() {
        let parsed = LaunchParser.parse("PID\tStatus\tLabel\n123\t0\tdev.example.api\n-\t0\tdev.example.scheduled\n-\t78\tdev.example.failed\n")
        XCTAssertEqual(parsed?["dev.example.api"], RuntimeEntry(pid: 123, exit: 0))
        XCTAssertEqual(parsed?["dev.example.scheduled"], RuntimeEntry(pid: nil, exit: 0))
        XCTAssertEqual(parsed?["dev.example.failed"]?.exit, 78)
    }
    func testMalformedIsNotEmptySuccess() {
        XCTAssertNil(LaunchParser.parse("permission denied"))
        XCTAssertNil(LaunchParser.parse("PID\tStatus\tLabel\nbad\t?\tdev.example.api"))
        XCTAssertEqual(LaunchParser.parse("PID\tStatus\tLabel\n"), [:])
    }
}

final class SafetyTests: XCTestCase {
    func testStatesDoNotConfuseWaitingAndHealth() {
        XCTAssertEqual(Service(label: "a", domain: "gui/1", runtime: RuntimeEntry(pid: nil, exit: 0), scheduled: true).state, .scheduled)
        XCTAssertEqual(Service(label: "a", domain: "gui/1", runtime: RuntimeEntry(pid: nil, exit: 0)).state, .waiting)
        XCTAssertEqual(Service(label: "a", domain: "gui/1", runtime: RuntimeEntry(pid: 12, exit: 78)).state, .running)
        XCTAssertEqual(Service(label: "a", domain: "system", observed: false).state, .unknown)
        XCTAssertNotEqual(Service(label: "same", domain: "gui/1").id, Service(label: "same", domain: "system").id)
    }
    func testDuplicateRuntimeIsRejected() {
        XCTAssertNil(LaunchParser.parse("PID Status Label\n- 0 same\n123 0 same"))
    }
    func testActionsAreArgumentArraysAndStopIsBootout() {
        let item = Service(label: "dev.example.test", domain: "gui/501", path: "/test path/job.plist")
        XCTAssertEqual(ControlPolicy.commands(.start, service: item), [["bootstrap", "gui/501", "/test path/job.plist"], ["kickstart", "gui/501/dev.example.test"]])
        XCTAssertEqual(ControlPolicy.commands(.stop, service: item), [["bootout", "gui/501/dev.example.test"]])
        XCTAssertEqual(ControlPolicy.commands(.restart, service: item), [["kickstart", "-k", "gui/501/dev.example.test"]])
    }
    func testControlRequiresOwnedMatchingRegularDefinition() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = home.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = root.appendingPathComponent("test.plist")
        try PropertyListSerialization.data(fromPropertyList: ["Label":"dev.example.test"], format: .xml, options: 0).write(to: file)
        let good = Service(label: "dev.example.test", domain: "gui/\(getuid())", path: file.path)
        XCTAssertTrue(ControlPolicy.allows(good, home: home, uid: getuid()))
        XCTAssertFalse(ControlPolicy.allows(Service(label:"other", domain:good.domain, path:file.path), home:home, uid:getuid()))
        XCTAssertFalse(ControlPolicy.allows(Service(label:good.label, domain:"system", path:file.path), home:home, uid:getuid()))
        var stale = good; stale.observed = false
        XCTAssertFalse(ControlPolicy.allows(stale, home:home, uid:getuid()))
        let link = root.appendingPathComponent("link.plist")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertFalse(ControlPolicy.allows(Service(label:good.label, domain:good.domain, path:link.path), home:home, uid:getuid()))
    }
    func testLogTailIsBoundedAndRefusesSymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at:root) }
        let file = root.appendingPathComponent("example.log")
        try Data(repeating: 65, count: 100_000).write(to: file)
        XCTAssertEqual(try ServiceLoader.logTail(file.path).utf8.count, 65_536)
        let link = root.appendingPathComponent("link.log")
        try FileManager.default.createSymbolicLink(at:link, withDestinationURL:file)
        XCTAssertThrowsError(try ServiceLoader.logTail(link.path))
        XCTAssertThrowsError(try ServiceLoader.logTail(root.path))
    }
    func testProcessTimeoutAndNonzeroExit() throws {
        XCTAssertThrowsError(try Shell.run("/bin/sleep", ["3"], timeout:0.05))
        XCTAssertNotEqual(try Shell.run("/usr/bin/false", []).code, 0)
    }
}

final class DuplicateDefinitionTests: XCTestCase {
    func testDuplicateDomainsFailClosedAndDoNotCollideAcrossDomains() {
        let inputs = [Service(label:"same",domain:"system",path:"/a.plist"), Service(label:"same",domain:"system",path:"/b.plist"), Service(label:"same",domain:"system",path:"/c.plist"), Service(label:"same",domain:"gui/1")]
        let result = ServiceLoader.uniqueServices(inputs)
        XCTAssertEqual(result.count, 2)
        let system = result.first { $0.domain == "system" }
        XCTAssertNil(system?.path)
        XCTAssertEqual(system?.origin, .unknown)
        XCTAssertEqual(system?.state, .unknown)
        XCTAssertEqual(result.first { $0.domain == "gui/1" }?.state, .stopped)
    }
}

final class BoundedShellTests: XCTestCase {
    /// `run(within:)` returns by its single deadline: exit and output waits share it, and a timeout kills without a grace period.
    func testBoundedRunEndsWithinItsLimit() throws {
        let start = Date()
        XCTAssertThrowsError(try Shell.run("/bin/sleep", ["5"], within: 0.3))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        XCTAssertEqual(try Shell.run("/bin/echo", ["ok"], within: 2).output, "ok\n")
    }
}
