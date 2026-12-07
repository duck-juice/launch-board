import XCTest
import Foundation
@testable import LaunchBoardCore

final class SSHConfigIsolationTests: XCTestCase {
    /// `-G` only resolves this synthetic config; it never opens a connection or reads the user's ssh config.
    func testBridgeOverridesRemoteCommandAndMultiplexing() throws {
        let root = try makePrivateRoot(); defer { cleanup(root) }
        let config = root.appendingPathComponent("ssh-config")
        try """
        Host fixture.invalid
          RemoteCommand echo unwanted-command
          ControlMaster auto
          ControlPath /synthetic/master.sock
          ControlPersist yes
          ProxyJump jump.fixture.invalid
        """.write(to: config, atomically: true, encoding: .utf8)
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "-F", config.path] + (try SSHTransportConfig(host: "fixture.invalid").sshArguments())
        process.standardOutput = output; process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let lines = Set(String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init))
        XCTAssertFalse(lines.contains(where: { $0.contains("unwanted-command") }))
        XCTAssertTrue(lines.contains("controlmaster false"))
        XCTAssertTrue(lines.contains("controlpersist no"))
        XCTAssertFalse(lines.contains(where: { $0.contains("/synthetic/master.sock") }))
        XCTAssertTrue(lines.contains("proxyjump jump.fixture.invalid"))
    }
}
