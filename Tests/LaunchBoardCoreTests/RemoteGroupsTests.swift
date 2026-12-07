import XCTest
@testable import LaunchBoardCore

final class RemoteGroupsTests: XCTestCase {
    final class FakeClient: MonitorClient, @unchecked Sendable {
        let answer: MonitorHello
        var edits = 0
        var groupAnswer: GroupSnapshot?
        init(_ answer: MonitorHello) { self.answer = answer }
        func hello() throws -> MonitorHello { answer }
        func snapshot() throws -> MonitorSnapshot { throw MonitorClientError.missingCapability("snapshot") }
        func history(_ query: HistoryQuery) throws -> MetricHistory { throw MonitorClientError.missingCapability("history") }
        func groups() throws -> GroupSnapshot { guard let groupAnswer else { throw MonitorClientError.missingCapability("groups.read") }; return groupAnswer }
        func editGroups(_ mutation: GroupMutation) throws -> GroupSnapshot { edits += 1; throw MonitorClientError.transport("unexpected write") }
        func close() {}
    }

    func testGroupEditRequiresCompletePinBeforeTransport() throws {
        let identity = testIdentity()
        let hello = MonitorHello(server: identity, collector: testSession(), capabilities: MonitorProtocol.capabilities)
        let client = FakeClient(hello)
        let unpinned = ServerDescriptor(name: "Example", transport: .ssh(SSHTransportConfig(host: "example.invalid")))
        let connection = try MonitorConnection(descriptor: unpinned, client: client)
        let mutation = GroupMutation(targetServerID: identity.serverID, targetUserName: identity.userName, targetUID: identity.uid,
                                     targetDomain: identity.domain, collectorSessionID: hello.collector.sessionID,
                                     expectedRevision: String(repeating: "0", count: 64), edit: .create(id: UUID(), name: "Demo"))
        XCTAssertThrowsError(try connection.editGroups(mutation))
        XCTAssertEqual(client.edits, 0)
        connection.close()
    }

    func testCorruptGroupResponseIsRejected() throws {
        let identity = testIdentity(), session = testSession()
        let hello = MonitorHello(server: identity, collector: session, capabilities: MonitorProtocol.capabilities)
        let client = FakeClient(hello)
        let descriptor = ServerDescriptor(name: "Example", transport: .ssh(SSHTransportConfig(host: "example.invalid"))).pinned(to: hello)
        let connection = try MonitorConnection(descriptor: descriptor, client: client)
        client.groupAnswer = GroupSnapshot(serverID: identity.serverID, collectorSessionID: CollectorSessionID(), revision: String(repeating: "0", count: 64), groups: [])
        XCTAssertThrowsError(try connection.groups())
        let duplicate = UUID()
        client.groupAnswer = GroupSnapshot(serverID: identity.serverID, collectorSessionID: session.sessionID, revision: String(repeating: "0", count: 64),
            groups: [GroupRecord(id: duplicate, name: "One", serviceIDs: []), GroupRecord(id: duplicate, name: "Two", serviceIDs: [])])
        XCTAssertThrowsError(try connection.groups())
        client.groupAnswer = GroupSnapshot(serverID: identity.serverID, collectorSessionID: session.sessionID, revision: "bad", groups: [])
        XCTAssertThrowsError(try connection.groups())
        client.groupAnswer = GroupSnapshot(serverID: identity.serverID, collectorSessionID: session.sessionID,
            revision: String(repeating: "0", count: 64),
            groups: [GroupRecord(id: UUID(), name: "Wrong account", serviceIDs: ["gui/999/dev.example.other"])])
        XCTAssertThrowsError(try connection.groups())
        connection.close()
    }
    func testCASAndForeignMembershipPreserved() throws {
        let root = try makePrivateRoot()
        defer { cleanup(root) }
        let store = ServiceCollectionStore(url: root.appendingPathComponent("Collections/groups.json"))
        let owner = ServerID(UUID()), foreign = ServerID(UUID())
        let id = UUID(), service = "gui/501/dev.example.worker"
        let initial = try store.loadSnapshot()
        let created = try store.change(expectedRevision: initial.revision) { value in
            value.groups = [ServiceGroup(id: id, name: "Work", members: ["local|" + service, foreign.description + "|" + service])]
            value.mine = ["local|" + service, foreign.description + "|" + service]
        }
        XCTAssertThrowsError(try store.change(expectedRevision: initial.revision) { $0.groups.removeAll() })
        XCTAssertEqual(try store.load().groups.count, 1)
        let exported = ServerGroups.export(created.value, revision: created.revision, serverID: owner, uid: 501, sessionID: CollectorSessionID())
        XCTAssertEqual(exported.groups[0].serviceIDs, [service])
        XCTAssertFalse(String(data: try JSONEncoder().encode(exported), encoding: .utf8)!.contains(foreign.description))
        let changed = try store.change(expectedRevision: created.revision) { try ServerGroups.apply(.membership(id: id, serviceID: service, included: false), to: &$0, serverID: owner, uid: 501) }
        XCTAssertEqual(changed.value.groups[0].members, [foreign.description + "|" + service])
        XCTAssertEqual(changed.value.mine, created.value.mine)
        XCTAssertThrowsError(try store.change(expectedRevision: changed.revision) { try ServerGroups.apply(.delete(id: id), to: &$0, serverID: owner, uid: 501) })
        XCTAssertEqual(try store.load().groups[0].members, [foreign.description + "|" + service])
    }

    func testTypedMutationBoundsAndIdentity() throws {
        let root = try makePrivateRoot()
        defer { cleanup(root) }
        let owner = ServerID(UUID())
        let store = ServiceCollectionStore(url: root.appendingPathComponent("Collections/groups.json"))
        let engine = CollectorEngine(identity: testIdentity(owner), session: testSession(), observer: LaunchctlObserver(session: nil, home: root), sampler: ScriptedSampler(), storeOpener: nil, groupStore: store)
        let initial = engine.handle(.init(id: "read", method: .groupsRead, client: nil))
        let revision = try XCTUnwrap(initial.groups?.revision)
        let identity = testIdentity(owner), session = engine.session
        let mutation = GroupMutation(targetServerID: owner, targetUserName: identity.userName, targetUID: identity.uid,
                                     targetDomain: identity.domain, collectorSessionID: session.sessionID,
                                     expectedRevision: revision, edit: .create(id: UUID(), name: "Build"))
        let parsed = try MonitorProtocol.parse(try MonitorJSON.encoder().encode(MonitorRequest(id: "edit", method: "groups.edit", groupMutation: mutation))).get()
        XCTAssertEqual(engine.handle(parsed).groups?.groups.map(\.name), ["Build"])
        XCTAssertEqual(engine.handle(parsed).error?.code, .conflict, "lost responses are never safe to resend")
        let wrong = GroupMutation(targetServerID: ServerID(UUID()), targetUserName: identity.userName, targetUID: identity.uid,
                                  targetDomain: identity.domain, collectorSessionID: session.sessionID,
                                  expectedRevision: try XCTUnwrap(engine.handle(.init(id: "read2", method: .groupsRead, client: nil)).groups?.revision), edit: .delete(id: UUID()))
        XCTAssertEqual(engine.handle(.init(id: "wrong", method: .groupsEdit(wrong), client: nil)).error?.code, .invalidRequest)
        XCTAssertEqual(MonitorProtocol.parse(Data(#"{"v":1,"id":"x","method":"groups.edit"}"#.utf8)).failureCode, .invalidRequest)
        var value = ServiceCollections()
        XCTAssertThrowsError(try ServerGroups.apply(.membership(id: UUID(), serviceID: String(repeating: "x", count: 3000), included: true), to: &value, serverID: owner, uid: 501))
    }

    func testMembershipUsesObservedDomainsAndPreservesLegacyHiddenKeys() throws {
        let owner = ServerID(UUID()), groupID = UUID(), revision = String(repeating: "0", count: 64)
        let own = "gui/501/dev.example.own", system = "system/dev.example.daemon"
        let hidden = ["gui/999/dev.example.other", "user/501/dev.example.user", "pid/22/dev.example.pid", "login/501/dev.example.login"]
        var value = ServiceCollections(groups: [ServiceGroup(id: groupID, name: "Work", members: Set(hidden.map { "local|" + $0 }))])
        for id in hidden {
            XCTAssertThrowsError(try ServerGroups.apply(.membership(id: groupID, serviceID: id, included: true), to: &value, serverID: owner, uid: 501))
        }
        try ServerGroups.apply(.membership(id: groupID, serviceID: own, included: true), to: &value, serverID: owner, uid: 501)
        try ServerGroups.apply(.membership(id: groupID, serviceID: system, included: true), to: &value, serverID: owner, uid: 501)
        let exported = ServerGroups.export(value, revision: revision, serverID: owner, uid: 501, sessionID: CollectorSessionID())
        XCTAssertEqual(exported.groups[0].serviceIDs, [own, system])
        XCTAssertEqual(value.groups[0].members.count, hidden.count + 2)
        XCTAssertThrowsError(try ServerGroups.apply(.delete(id: groupID), to: &value, serverID: owner, uid: 501))
        XCTAssertEqual(value.groups[0].members.count, hidden.count + 2)
    }

    func testInvalidMemberAndNameLeaveServerFileUnchanged() throws {
        let root = try makePrivateRoot()
        defer { cleanup(root) }
        let owner = ServerID(UUID()), identity = testIdentity(owner), session = testSession()
        let store = ServiceCollectionStore(url: root.appendingPathComponent("Collections/groups.json"))
        let groupID = UUID()
        let created = try store.change { $0.groups = [ServiceGroup(id: groupID, name: "Work")] }
        let engine = CollectorEngine(identity: identity, session: session, observer: LaunchctlObserver(session: nil, home: root), sampler: ScriptedSampler(), storeOpener: nil, groupStore: store)
        for edit in [GroupEdit.membership(id: groupID, serviceID: "gui/501/dev.example.\tbad", included: true),
                     .rename(id: groupID, name: "Bad\tname")] {
            let mutation = GroupMutation(targetServerID: owner, targetUserName: identity.userName, targetUID: identity.uid,
                targetDomain: identity.domain, collectorSessionID: session.sessionID, expectedRevision: created.revision, edit: edit)
            XCTAssertFalse(engine.handle(.init(id: "invalid", method: .groupsEdit(mutation), client: nil)).ok)
            XCTAssertEqual(try store.loadSnapshot().revision, created.revision)
        }
        XCTAssertEqual(engine.handle(.init(id: "read", method: .groupsRead, client: nil)).groups?.groups[0].serviceIDs, [])
    }

    func testOversizedLegacyGroupFileIsPreservedAndNotExported() throws {
        let root = try makePrivateRoot()
        defer { cleanup(root) }
        let owner = ServerID(UUID()), identity = testIdentity(owner), session = testSession()
        let store = ServiceCollectionStore(url: root.appendingPathComponent("Collections/groups.json"))
        let created = try store.change { value in
            value.groups = (0...10_000).map { ServiceGroup(name: "Group \($0)") }
        }
        let engine = CollectorEngine(identity: identity, session: session, observer: LaunchctlObserver(session: nil, home: root), sampler: ScriptedSampler(), storeOpener: nil, groupStore: store)
        XCTAssertEqual(engine.handle(.init(id: "read", method: .groupsRead, client: nil)).error?.code, .storeUnavailable)
        let mutation = GroupMutation(targetServerID: owner, targetUserName: identity.userName, targetUID: identity.uid,
            targetDomain: identity.domain, collectorSessionID: session.sessionID, expectedRevision: created.revision,
            edit: .rename(id: created.value.groups[0].id, name: "Renamed"))
        XCTAssertEqual(engine.handle(.init(id: "edit", method: .groupsEdit(mutation), client: nil)).error?.code, .invalidRequest)
        XCTAssertEqual(try store.loadSnapshot().revision, created.revision)
    }
}

private extension Result where Success == MonitorProtocol.Parsed, Failure == MonitorResponse {
    var failureCode: MonitorErrorCode? { if case let .failure(response) = self { return response.error?.code }; return nil }
}
