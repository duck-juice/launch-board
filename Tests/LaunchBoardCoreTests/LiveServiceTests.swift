import XCTest
@testable import LaunchBoardCore

final class LiveServiceTests: XCTestCase {
    func testDedicatedAgentLifecycle() throws {
        guard ProcessInfo.processInfo.environment["LAUNCH_BOARD_LIVE_TEST"] == "1" else { throw XCTSkip("Opt-in: creates and cleans one dedicated user LaunchAgent") }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        let label = "dev.launchboard.fixture." + UUID().uuidString.lowercased()
        let file = root.appendingPathComponent(label + ".plist")
        let domain = "gui/\(getuid())"
        let target = domain + "/" + label
        let fixture: [String: Any] = ["Label":label, "ProgramArguments":["/bin/sleep","120"], "RunAtLoad":false]
        try PropertyListSerialization.data(fromPropertyList:fixture, format:.xml, options:0).write(to:file, options:.withoutOverwriting)
        defer {
            _ = try? Shell.run("/bin/launchctl", ["bootout",target])
            try? FileManager.default.removeItem(at:file)
        }
        func current() throws -> Service {
            let result = try Shell.run("/bin/launchctl",["list"])
            let entries = try XCTUnwrap(LaunchParser.parse(result.output))
            return Service(label:label,domain:domain,path:file.path,runtime:entries[label])
        }
        XCTAssertNil(try current().runtime)
        print("fixture: start")
        try ServiceLoader.control(.start,service:current())
        Thread.sleep(forTimeInterval:0.3)
        let firstPID = try XCTUnwrap(current().runtime?.pid)
        print("fixture: restart")
        try ServiceLoader.control(.restart,service:current())
        Thread.sleep(forTimeInterval:0.3)
        let secondPID = try XCTUnwrap(current().runtime?.pid)
        XCTAssertNotEqual(firstPID,secondPID)
        print("fixture: stop")
        try ServiceLoader.control(.stop,service:current())
        XCTAssertNil(try current().runtime)
        XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
        try FileManager.default.removeItem(at:file)
        XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
    }
    func testDedicatedAgentSignalStatus() throws {
        // Opt-in only. Not run by the HIG backend task: no approval to register a real agent.
        guard ProcessInfo.processInfo.environment["LAUNCH_BOARD_LIVE_TEST"] == "1" else { throw XCTSkip("Opt-in: creates and cleans one dedicated user LaunchAgent that stops itself with SIGTERM") }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        let label = "dev.launchboard.fixture." + UUID().uuidString.lowercased()
        let file = root.appendingPathComponent(label + ".plist")
        let domain = "gui/\(getuid())"
        let fixture: [String: Any] = ["Label":label, "ProgramArguments":["/bin/sh","-c","kill -TERM $$"], "RunAtLoad":false]
        try PropertyListSerialization.data(fromPropertyList:fixture, format:.xml, options:0).write(to:file, options:.withoutOverwriting)
        defer {
            _ = try? Shell.run("/bin/launchctl", ["bootout",domain + "/" + label])
            try? FileManager.default.removeItem(at:file)
        }
        try ServiceLoader.control(.start, service:Service(label:label, domain:domain, path:file.path))
        var entry: RuntimeEntry?
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval:0.15)
            entry = LaunchParser.parse(try Shell.run("/bin/launchctl",["list"]).output)?[label]
            if entry?.pid == nil, entry?.exit != 0 { break }
        }
        XCTAssertEqual(entry?.termination, .signal(Int(SIGTERM)))
    }
}
