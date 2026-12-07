import XCTest
@testable import LaunchBoard

final class CLIInstallationTests: XCTestCase {
    func fixture() throws -> (URL, CLIInstallation) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lb-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        let helper = home.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        return (home, CLIInstallation(home: home, helper: helper))
    }
    func testInstallRepairAndUninstallPreserveSourceAndProfile() throws {
        let (home, installer) = try fixture()
        XCTAssertEqual(try installer.state(), .absent)
        try installer.install()
        XCTAssertEqual(try installer.state(), .connected)
        try installer.install()
        let nextHelper = home.appendingPathComponent("updated-helper")
        try FileManager.default.copyItem(at: installer.helper, to: nextHelper)
        let next = CLIInstallation(home: home, helper: nextHelper)
        XCTAssertEqual(try next.state(), .repair)
        try next.install()
        XCTAssertEqual(try next.state(), .connected)
        try next.uninstall()
        XCTAssertEqual(try next.state(), .absent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: nextHelper.path))
    }
    func testConflictNeverOverwritesOrRemovesAnotherCommand() throws {
        let (_, installer) = try fixture()
        try FileManager.default.createDirectory(at: installer.directory, withIntermediateDirectories: true)
        let original = Data("other command".utf8)
        try original.write(to: installer.command)
        XCTAssertEqual(try installer.state(), .conflict)
        XCTAssertThrowsError(try installer.install())
        XCTAssertThrowsError(try installer.uninstall())
        XCTAssertEqual(try Data(contentsOf: installer.command), original)
    }
    func testPATHAppendIsIdempotentAndKeepsOriginalBytesAndPermissions() throws {
        let (_, installer) = try fixture()
        let original = Data("# user's config\nexport ORIGINAL=1".utf8)
        try original.write(to: installer.profile)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: installer.profile.path)
        try installer.install(); try installer.connectTerminal(); try installer.connectTerminal()
        XCTAssertEqual(try Data(contentsOf: installer.profile), original + Data(CLIInstallation.pathEntry.utf8))
        XCTAssertTrue(try installer.terminalLinked())
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: installer.profile.path)[.posixPermissions] as? Int, 0o640)
        let backups = try FileManager.default.contentsOfDirectory(at: installer.stateDirectory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("zprofile-before-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), original)
        try installer.uninstall()
        XCTAssertTrue(try installer.terminalLinked())
    }
    func testSymlinkProfileAndBinDirectoryAreRefused() throws {
        let (home, installer) = try fixture()
        try installer.install()
        let target = home.appendingPathComponent("original-profile")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: installer.profile, withDestinationURL: target)
        XCTAssertThrowsError(try installer.connectTerminal())
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "untouched")
        try installer.uninstall()
        try FileManager.default.removeItem(at: installer.directory)
        try FileManager.default.createSymbolicLink(at: installer.directory, withDestinationURL: home)
        XCTAssertThrowsError(try installer.install())
    }
    func testUnknownShellDoesNotModifyProfile() throws {
        let (home, installer) = try fixture()
        try installer.install()
        let unsupported = CLIInstallation(home: home, helper: installer.helper, supportedShell: false)
        XCTAssertThrowsError(try unsupported.connectTerminal())
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.profile.path))
    }
    func testOwnedLinkCanBeRemovedWhenBundledHelperIsMissing() throws {
        let (_, installer) = try fixture()
        try installer.install()
        try FileManager.default.removeItem(at: installer.helper)
        XCTAssertEqual(try installer.state(), .unavailable)
        XCTAssertTrue(try installer.canRemove())
        try installer.uninstall()
        XCTAssertFalse(try installer.canRemove())
    }
}
