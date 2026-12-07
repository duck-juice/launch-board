import XCTest
import Darwin
@testable import LaunchBoard
import LaunchBoardCore

/// MCP records written by `launchboard mcp` appear in the board's event history, once, labelled MCP; demo mode never reads or writes them.
final class MCPRecordTests: XCTestCase {
    @MainActor
    func testRecordsImportOnceAndSettingsShareTheCollectorRoot() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("lbmcp-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        XCTAssertEqual(mkdir(root.path, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let paths = CollectorPaths(root: root)
        let log = MCPAuditLog(paths: paths)
        let model = BoardModel(preferences: defaults, demo: false, testCollectorRoot: root)
        model.pollsRemotes = false

        try log.append(MCPAuditEntry(date: Date(timeIntervalSince1970: 1_800_000_000), tool: "restart_service", serviceID: "gui/501/dev.example.job", outcome: .commandSent, text: "재시작 명령 전달"))
        try log.append(MCPAuditEntry(date: Date(timeIntervalSince1970: 1_800_000_001), tool: "restart_service", serviceID: "gui/501/dev.example.job", outcome: .confirmed, text: "재시작 후 실행 중"))
        model.importMCPRecords()
        let events = model.history.events(for: .live, serviceID: "gui/501/dev.example.job")
        XCTAssertEqual(events.map(\.text), ["MCP · dev.example.job: 재시작 후 실행 중", "MCP · dev.example.job: 재시작 명령 전달"])
        XCTAssertEqual(events.map(\.outcome), [.confirmed, .commandSent])
        model.importMCPRecords()
        XCTAssertEqual(model.history.events(for: .live, serviceID: "gui/501/dev.example.job").count, 2, "an unchanged file is not imported again")
        usleep(20_000)
        try log.append(MCPAuditEntry(date: Date(timeIntervalSince1970: 1_800_000_002), tool: "stop_service", serviceID: "gui/501/dev.example.job", outcome: .denied, text: "중지 요청 거부"))
        model.importMCPRecords()
        XCTAssertEqual(model.history.events(for: .live, serviceID: "gui/501/dev.example.job").count, 3, "only the new record is added")

        // The settings screen and `launchboard mcp` use the same file in the collector root.
        let store = try XCTUnwrap(model.mcpSettingsStore)
        XCTAssertEqual(store.url, MCPSettingsStore(paths: paths).url)
        try store.save(MCPSettings(allowControl: true, allowLogs: false))
        XCTAssertEqual(MCPSettingsStore(paths: paths).effective().settings.allowControl, true)

        let demo = BoardModel(preferences: defaults, demo: true, testCollectorRoot: nil)
        XCTAssertNil(demo.mcpSettingsStore, "demo mode never writes the person's MCP settings")
    }

    /// D-0036: `launchboard mcp` edits the ‘내 서비스’ file of its collector root; an open board picks the edit and its record up on the next
    /// tick (`reloadCollections` + `importMCPRecords`), and the installed app, collector and MCP agree on one file.
    @MainActor
    func testMCPMyServiceEditReachesAnOpenBoard() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("lbmcp-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        XCTAssertEqual(mkdir(root.path, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let paths = CollectorPaths(root: root)
        let model = BoardModel(preferences: defaults, demo: false, testCollectorRoot: root, collectionStore: ServiceCollectionStore(url: ServiceCollectionStore.url(root: root)))
        model.pollsRemotes = false
        XCTAssertTrue(model.collections.mine.isEmpty)

        // The real MCP environment of this root (no collector runs here, so the service is added with allow_unobserved).
        let tools = LaunchBoardTools(environment: .live(paths: paths, collectorOnly: true))
        let id = "gui/501/dev.example.prd-workbench"
        let result = try XCTUnwrap(tools.call("add_my_service", arguments: ["service_id": .string(id), "group": "AI 도구", "allow_unobserved": true]))
        XCTAssertFalse(result.isError, result.summary)

        model.reloadCollections(); model.importMCPRecords()
        XCTAssertEqual(model.collections.mine, ["local|" + id])
        XCTAssertEqual(model.collections.groups.map(\.name), ["AI 도구"])
        let events = model.history.events(for: .live, serviceID: id)
        XCTAssertEqual(events.first?.text, "MCP · dev.example.prd-workbench: 내 서비스에 추가 · 그룹 ‘AI 도구’(새로 만듦) · 관측 확인 생략(allow_unobserved)")
        XCTAssertEqual(events.first?.outcome, .confirmed)
        XCTAssertEqual(events.count, 2, "request and result")

        _ = try XCTUnwrap(tools.call("remove_my_service", arguments: ["service_id": .string(id)]))
        model.reloadCollections()
        XCTAssertTrue(model.collections.mine.isEmpty)

        // One file for all three in the installed (standard root) mode.
        XCTAssertEqual(BoardModel.standardCollectionsURL.standardizedFileURL.path,
                       ServiceCollectionStore.url(root: try CollectorPaths.standard().root).standardizedFileURL.path)
    }

    /// Codex review #5: a failed read is retried on the next tick, and records with the same time are all imported once.
    @MainActor
    func testRecordImportRetriesFailedReadsAndUsesRecordIDs() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("lbmcp-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        XCTAssertEqual(mkdir(root.path, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = MCPAuditLog(paths: CollectorPaths(root: root))
        let model = BoardModel(preferences: defaults, demo: false, testCollectorRoot: root)
        model.pollsRemotes = false
        let same = Date(timeIntervalSince1970: 1_800_000_000)
        let id = "gui/501/dev.example.same"
        try log.append(MCPAuditEntry(date: same, tool: "stop_service", serviceID: id, outcome: .requested, text: "중지 요청"))
        // The record file cannot be read for a moment: nothing is imported and the file is not marked as seen.
        let lockPath = log.url.path
        chmod(lockPath, 0o000)
        model.importMCPRecords()
        XCTAssertTrue(model.history.events(for: .live, serviceID: id).isEmpty)
        chmod(lockPath, 0o600)
        model.importMCPRecords()
        XCTAssertEqual(model.history.events(for: .live, serviceID: id).count, 1, "the failed read was retried")
        // Two more records with exactly the same time as the first are still new.
        try log.append(MCPAuditEntry(date: same, tool: "stop_service", serviceID: id, outcome: .commandSent, text: "중지 명령 전달"))
        try log.append(MCPAuditEntry(date: same, tool: "stop_service", serviceID: id, outcome: .confirmed, text: "중지 후 미등록"))
        model.importMCPRecords()
        XCTAssertEqual(model.history.events(for: .live, serviceID: id).map(\.text), ["MCP · dev.example.same: 중지 후 미등록", "MCP · dev.example.same: 중지 명령 전달", "MCP · dev.example.same: 중지 요청"],
                       "file order, each record once")
    }

    /// Codex review #7: the copyable command names ~/.local/bin/launchboard only when it links to this app's helper.
    func testConnectionCommandChecksTheLinkTarget() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("lbcmd-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        func executable(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: url); chmod(url.path, 0o755)
        }
        let helper = home.appendingPathComponent("Apps/Launch Board.app/Contents/Helpers/launchboard")
        let older = home.appendingPathComponent("Old/Launch Board.app/Contents/Helpers/launchboard")
        try executable(helper); try executable(older)
        let link = bin.appendingPathComponent("launchboard")
        let bundled = "\"\(helper.standardizedFileURL.path)\""
        XCTAssertEqual(MCPConnectionCommand.executable(home: home, helper: helper, demo: false), bundled, "no link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
        XCTAssertEqual(MCPConnectionCommand.executable(home: home, helper: helper, demo: false), "~/.local/bin/launchboard")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../../Apps/Launch Board.app/Contents/Helpers/launchboard")
        XCTAssertEqual(MCPConnectionCommand.executable(home: home, helper: helper, demo: false), "~/.local/bin/launchboard", "relative link to the same helper")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: older)
        XCTAssertEqual(MCPConnectionCommand.executable(home: home, helper: helper, demo: false), bundled, "a link to another app's helper is not used")
        try FileManager.default.removeItem(at: link)
        try executable(link)
        XCTAssertEqual(MCPConnectionCommand.executable(home: home, helper: helper, demo: false), bundled, "a regular file is not this app's link")
        XCTAssertEqual(MCPConnectionCommand.executable(home: home, helper: helper, demo: true), "~/.local/bin/launchboard")
    }
}
