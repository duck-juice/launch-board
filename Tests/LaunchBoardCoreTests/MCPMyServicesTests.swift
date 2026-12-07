import XCTest
import Darwin
@testable import LaunchBoardCore

/// ‘내 서비스’ MCP tools (D-0036). Synthetic collector rows and a private `groups.json`; never the person's list or real services.
extension MCPToolsTests {
    var prd: String { "gui/501/dev.example.prd-workbench" }
    func observeLocal(_ labels: [String] = ["dev.example.prd-workbench", "dev.example.other"], domain: String = "gui/501") {
        clients["이 Mac"] = client(services: labels.map { row($0, domain: domain) })
    }
    func onDisk() throws -> [String: Any] {
        let data = try Data(contentsOf: collections.url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testMyServicesDefinitionsAreLocalDisplayOnly() throws {
        let byName = Dictionary(uniqueKeysWithValues: LaunchBoardTools.toolDefinitions.map { ($0.name, $0) })
        XCTAssertTrue(try XCTUnwrap(byName["list_my_services"]).readOnly)
        for name in ["add_my_service", "remove_my_service"] {
            let definition = try XCTUnwrap(byName[name])
            XCTAssertFalse(definition.readOnly, name)
            XCTAssertTrue(definition.idempotent, name)
            XCTAssertFalse(definition.openWorld, name)
            XCTAssertTrue(definition.description.contains("does not need 'Allow MCP control'"), name)
            XCTAssertTrue(definition.description.contains("remote Macs stay read-only"), name)
            XCTAssertEqual(definition.inputSchema["properties"]?["server"]?["enum"], ["local"], name)
        }
        XCTAssertNotNil(byName["add_my_service"]?.inputSchema["properties"]?["allow_unobserved"])
        XCTAssertNil(byName["remove_my_service"]?.inputSchema["properties"]?["allow_unobserved"], "removing never needs an observation")
        XCTAssertTrue(MCPServer.defaultInstructions.contains("add_my_service"))
    }

    func testListMyServicesShowsListGroupsAndRevision() throws {
        var result = try call(tools(), "list_my_services")
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.data["mineCount"], 0)
        XCTAssertEqual(result.data["revision"], .string(ServiceCollectionStore.revision(Data())), "a missing file is the empty list")
        XCTAssertFalse(FileManager.default.fileExists(atPath: collections.url.path), "listing never creates the file")

        // The app's own edit (same store), with a remote service and a group.
        let remoteID = ServerID(UUID())
        remotes = [ServerDescriptor(name: "studio", transport: .ssh(SSHTransportConfig(host: "studio", user: nil, port: nil, remoteCommand: CollectorPaths.defaultRemoteCommand)), pinnedServerID: remoteID)]
        let saved = try collections.change { value in
            value.mine = ["local|" + self.prd, "\(remoteID.description)|gui/501/dev.example.remote"]
            value.groups = [ServiceGroup(name: "도구", members: ["local|" + self.prd, "local|gui/501/dev.example.only-in-group"])]
        }
        result = try call(tools(), "list_my_services")
        XCTAssertEqual(result.data["revision"], .string(saved.revision))
        let mine = try XCTUnwrap(result.data["mine"]?.array)
        XCTAssertEqual(mine.map { $0["key"] }, [.string("\(remoteID.description)|gui/501/dev.example.remote"), .string("local|" + prd)].sorted { $0.string! < $1.string! })
        let local = try XCTUnwrap(mine.first { $0["local"] == true })
        XCTAssertEqual(local["server"], "local")
        XCTAssertEqual(local["serviceID"], .string(prd))
        XCTAssertEqual(local["label"], "dev.example.prd-workbench")
        let remote = try XCTUnwrap(mine.first { $0["local"] == false })
        XCTAssertEqual(remote["server"], "studio", "a remote key is shown with its configured server name")
        let group = try XCTUnwrap(result.data["groups"]?.array?.first)
        XCTAssertEqual(group["name"], "도구")
        XCTAssertEqual(group["members"]?.array?.map { $0["inMine"] }, [false, true])
        XCTAssertTrue(records.isEmpty, "a read leaves no record")
        XCTAssertTrue(connected.isEmpty, "listing does not contact any collector")
    }

    func testAddIsIdempotentRecordedAndNeedsNoControlSetting() throws {
        observeLocal()
        XCTAssertFalse(settings.allowControl)
        let tools = tools()
        var result = try call(tools, "add_my_service", ["service_id": .string(prd)])
        XCTAssertFalse(result.isError, result.summary)
        XCTAssertEqual(result.data["changed"], true)
        XCTAssertEqual(result.data["key"], .string("local|" + prd))
        XCTAssertEqual(result.data["observed"], true)
        let first = try collections.loadSnapshot()
        XCTAssertEqual(first.value.mine, ["local|" + prd])
        XCTAssertEqual(result.data["revision"], .string(first.revision))
        XCTAssertEqual(try onDisk()["version"] as? Int, 1, "no dismissed service: written as version 1 like the app (D-0025 decision 5)")
        XCTAssertEqual(records.map(\.outcome), [.requested, .changed])
        XCTAssertEqual(records.map(\.tool), ["add_my_service", "add_my_service"])
        XCTAssertEqual(records.last?.serviceID, prd, "the app shows the record as ‘MCP · <label>: …’")
        XCTAssertEqual(records.last?.eventOutcome, .confirmed)

        // Again, also with the stored key form and by label: nothing is written, the revision stays.
        for arguments: [String: JSONValue] in [["service_id": .string(prd)], ["service_id": .string("local|" + prd)], ["label": "dev.example.prd-workbench", "server": "local"]] {
            result = try call(tools, "add_my_service", arguments)
            XCTAssertFalse(result.isError, result.summary)
            XCTAssertEqual(result.data["changed"], false)
            XCTAssertEqual(try collections.loadSnapshot().revision, first.revision)
        }
        XCTAssertEqual(records.suffix(6).map(\.outcome), [.requested, .unchanged, .requested, .unchanged, .requested, .unchanged])
        XCTAssertEqual(records.last?.eventOutcome, .observed)
    }

    func testAddToGroupCreatesOnceAndClearsDismissed() throws {
        observeLocal()
        // A version 2 file (the setup assistant dismissed both services) written by the app.
        _ = try collections.change { $0.dismissed = ["local|" + self.prd, "local|gui/501/dev.example.other"] }
        XCTAssertEqual(try onDisk()["version"] as? Int, 2)
        let tools = tools()
        var result = try call(tools, "add_my_service", ["service_id": .string(prd), "group": "  AI 도구 "])
        XCTAssertFalse(result.isError, result.summary)
        XCTAssertEqual(result.data["group"]?["created"], true)
        XCTAssertEqual(result.data["group"]?["name"], "AI 도구")
        result = try call(tools, "add_my_service", ["label": "dev.example.other", "group": "ai 도구"])
        XCTAssertEqual(result.data["group"]?["created"], false, "group names compare without case, like the app")
        let value = try collections.load()
        XCTAssertEqual(value.groups.count, 1)
        XCTAssertEqual(value.groups[0].members, ["local|" + prd, "local|gui/501/dev.example.other"])
        XCTAssertEqual(value.mine, value.groups[0].members, "a service put in a group is also in ‘내 서비스’, as in the app")
        XCTAssertTrue(value.dismissed.isEmpty, "an added service is no longer dismissed")
        XCTAssertEqual(try onDisk()["version"] as? Int, 1, "with nothing dismissed the file goes back to version 1")

        result = try call(tools, "add_my_service", ["service_id": .string(prd), "group": .string(String(repeating: "가", count: 61))])
        XCTAssertEqual(result.data["error"]?["code"], "invalid_argument")
    }

    func testRemoveKeepsGroupsAndIsIdempotent() throws {
        _ = try collections.change { value in
            value.mine = ["local|" + self.prd, "local|gui/501/dev.example.other"]
            value.groups = [ServiceGroup(name: "AI 도구", members: ["local|" + self.prd])]
        }
        let tools = tools()
        // Removing never needs an observation: the collector is not even reachable here.
        var result = try call(tools, "remove_my_service", ["service_id": .string(prd)])
        XCTAssertFalse(result.isError, result.summary)
        XCTAssertEqual(result.data["changed"], true)
        XCTAssertEqual(result.data["inMine"], false)
        XCTAssertEqual(result.data["groupsContaining"], ["AI 도구"], "group membership stays, as with the app's ‘내 서비스에서 제거’")
        var value = try collections.load()
        XCTAssertEqual(value.mine, ["local|gui/501/dev.example.other"])
        XCTAssertEqual(value.groups[0].members, ["local|" + prd])

        let revision = try collections.loadSnapshot().revision
        result = try call(tools, "remove_my_service", ["service_id": .string(prd)])
        XCTAssertEqual(result.data["changed"], false)
        XCTAssertEqual(try collections.loadSnapshot().revision, revision)

        result = try call(tools, "remove_my_service", ["label": "dev.example.prd-workbench", "group": "ai 도구"])
        XCTAssertFalse(result.isError, result.summary)
        XCTAssertEqual(result.data["changed"], true)
        value = try collections.load()
        XCTAssertEqual(value.groups.map(\.name), ["AI 도구"], "a group is never deleted")
        XCTAssertTrue(value.groups[0].members.isEmpty)

        result = try call(tools, "remove_my_service", ["service_id": .string(prd), "group": "없는 그룹"])
        XCTAssertEqual(result.data["error"]?["code"], "group_not_found")
        result = try call(tools, "remove_my_service", ["label": "dev.example.unknown"])
        XCTAssertEqual(result.data["changed"], false, "a label that is not in the list is already removed")
        XCTAssertTrue(connected.isEmpty)
        XCTAssertEqual(records.filter { $0.outcome == .changed }.count, 2)
        XCTAssertEqual(records.filter { $0.outcome == .denied }.count, 1)
    }

    func testRemoteAndMalformedRequestsAreRefusedAndRecorded() throws {
        observeLocal()
        remotes = [ServerDescriptor(name: "studio", transport: .ssh(SSHTransportConfig(host: "studio", user: nil, port: nil, remoteCommand: CollectorPaths.defaultRemoteCommand)), pinnedServerID: ServerID(UUID()))]
        let tools = tools()
        let cases: [(String, [String: JSONValue], String)] = [
            ("add_my_service", ["service_id": .string(prd), "server": "studio"], "remote_not_allowed"),
            ("add_my_service", ["service_id": .string("\(ServerID(UUID()).description)|\(prd)")], "remote_not_allowed"),
            ("remove_my_service", ["service_id": .string(prd), "server": "studio"], "remote_not_allowed"),
            ("add_my_service", ["service_id": "com.example.no-domain"], "invalid_argument"),
            ("add_my_service", ["service_id": "local|"], "invalid_argument"),
            ("add_my_service", [:], "invalid_argument"),
            ("add_my_service", ["service_id": .string(prd), "label": "x"], "invalid_argument"),
            ("add_my_service", ["service_id": .string(prd), "unexpected": true], "invalid_argument"),
            ("add_my_service", ["service_id": .string(prd), "allow_unobserved": "yes"], "invalid_argument"),
            ("add_my_service", ["service_id": .string(prd), "expected_revision": "abc"], "invalid_argument"),
            ("remove_my_service", ["service_id": .string(prd), "allow_unobserved": true], "invalid_argument"),
        ]
        for (name, arguments, code) in cases {
            records = []
            let result = try call(tools, name, arguments)
            XCTAssertTrue(result.isError, "\(name) \(arguments)")
            XCTAssertEqual(result.data["error"]?["code"], .string(code), "\(name) \(arguments)")
            XCTAssertEqual(result.data["changed"], false)
            XCTAssertEqual(records.map(\.outcome), [.requested, .denied], "\(name) \(arguments)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: collections.url.path), "nothing refused wrote the list")
        XCTAssertFalse(connected.contains("studio"), "a remote server is never contacted")

        // Refused by the protocol layer: still recorded.
        records = []
        tools.rejected("add_my_service", reason: "arguments가 객체가 아닙니다.")
        XCTAssertEqual(records.map(\.outcome), [.requested, .denied])
    }

    func testUnobservedServiceNeedsExplicitPermission() throws {
        observeLocal(["dev.example.other"])
        let tools = tools()
        var result = try call(tools, "add_my_service", ["service_id": .string(prd)])
        XCTAssertEqual(result.data["error"]?["code"], "not_observed")
        result = try call(tools, "add_my_service", ["label": "dev.example.prd-workbench", "allow_unobserved": true])
        XCTAssertEqual(result.data["error"]?["code"], "not_observed", "a label is only found in the observation")
        XCTAssertFalse(FileManager.default.fileExists(atPath: collections.url.path))

        result = try call(tools, "add_my_service", ["service_id": .string(prd), "allow_unobserved": true])
        XCTAssertFalse(result.isError, result.summary)
        XCTAssertEqual(result.data["observed"], .null)
        XCTAssertTrue(result.summary.contains("allow_unobserved"))
        XCTAssertEqual(try collections.load().mine, ["local|" + prd])

        // No collector: refused unless explicitly allowed.
        clients = [:]
        result = try call(tools, "add_my_service", ["service_id": "gui/501/dev.example.other"])
        XCTAssertEqual(result.data["error"]?["code"], "observation_unavailable")

        // The same label in two domains.
        clients["이 Mac"] = client(services: [row("dev.example.twin", domain: "gui/501"), row("dev.example.twin", domain: "system")])
        result = try call(tools, "add_my_service", ["label": "dev.example.twin"])
        XCTAssertEqual(result.data["error"]?["code"], "ambiguous")
        XCTAssertEqual(result.data["candidates"], ["gui/501/dev.example.twin", "system/dev.example.twin"])
        result = try call(tools, "add_my_service", ["service_id": "system/dev.example.twin"])
        XCTAssertFalse(result.isError, "a system service of this Mac can be marked, as in the app")
    }

    func testRevisionConflictChangesNothing() throws {
        observeLocal()
        let tools = tools()
        let before = try XCTUnwrap(try call(tools, "list_my_services").data["revision"]?.string)
        _ = try collections.change { $0.mine.insert("local|gui/501/dev.example.other") }   // another window
        let current = try collections.loadSnapshot().revision
        var result = try call(tools, "add_my_service", ["service_id": .string(prd), "expected_revision": .string(before)])
        XCTAssertEqual(result.data["error"]?["code"], "revision_conflict")
        XCTAssertEqual(result.data["currentRevision"], .string(current))
        XCTAssertEqual(try collections.load().mine, ["local|gui/501/dev.example.other"])
        result = try call(tools, "remove_my_service", ["service_id": "gui/501/dev.example.other", "expected_revision": .string(before)])
        XCTAssertEqual(result.data["error"]?["code"], "revision_conflict")
        result = try call(tools, "add_my_service", ["service_id": .string(prd), "expected_revision": .string(current)])
        XCTAssertFalse(result.isError, result.summary)
        XCTAssertEqual(try collections.load().mine.count, 2)
    }

    func testEditRefusedWhenRecordCannotBeWritten() throws {
        observeLocal()
        recordsBeforeFailure = 0
        let result = try call(tools(), "add_my_service", ["service_id": .string(prd)])
        XCTAssertEqual(result.data["error"]?["code"], "record_unavailable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: collections.url.path))
        XCTAssertTrue(connected.isEmpty, "nothing is looked at before the request is recorded")
    }

    func testCollectorOnlyModeEditsItsOwnRoot() throws {
        observeLocal()
        let result = try call(tools(localHost: false), "add_my_service", ["service_id": .string(prd)])
        XCTAssertFalse(result.isError, result.summary)
        XCTAssertTrue(collections.url.path.hasPrefix(root.path), "the list of a synthetic root, never the person's")
    }

    func testStoreSkipsUnchangedWrites() throws {
        let saves = SaveCounter()
        let store = ServiceCollectionStore(url: collections.url, didSave: { _ in saves.add() })
        let first = try store.changeIfNeeded { $0.mine.insert("local|gui/501/a") }
        XCTAssertTrue(first.written)
        let modified = try FileManager.default.attributesOfItem(atPath: store.url.path)[.modificationDate] as? Date
        usleep(20_000)
        let second = try store.changeIfNeeded { $0.mine.insert("local|gui/501/a") }
        XCTAssertFalse(second.written)
        XCTAssertEqual(second.revision, first.revision)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: store.url.path)[.modificationDate] as? Date, modified)
        XCTAssertEqual(saves.count, 1)
        XCTAssertThrowsError(try store.changeIfNeeded(expectedRevision: String(repeating: "0", count: 64)) { $0.mine.insert("local|gui/501/b") }) {
            XCTAssertEqual(($0 as? LocalizedError)?.errorDescription, ServiceCollectionStore.conflictMessage)
        }
        XCTAssertEqual(ServiceCollectionStore.url(root: URL(fileURLWithPath: "/r")).path, "/r/Collections/groups.json")
    }
}

final class SaveCounter: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    func add() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
