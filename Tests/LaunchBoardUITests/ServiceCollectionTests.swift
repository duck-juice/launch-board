import XCTest
@testable import LaunchBoard
import LaunchBoardCore

final class ServiceCollectionTests: XCTestCase {
    @MainActor
    func testManagedRowShowsBytesAsNumericMemoryAndPortStates() {
        var service = Service(label: "test", domain: "gui/501", runtime: RuntimeEntry(pid: 42, exit: 0))
        service.tcpListeners = [TCPListener(address: "127.0.0.1", port: 8080), TCPListener(address: "[::1]", port: 8080)]
        let metrics = ServiceMetrics(pid: 42, processStart: nil, sampledAt: Date(), cpuPercent: nil, cpuQuality: .first,
                                     intervalSeconds: nil, rssBytes: 268_435_456, cpuAverage1m: nil, cpuMax1m: nil, cpuCoverage1mSeconds: 0)
        let row = BoardRow(id: "local|gui/501/test", server: ServerRef(descriptorID: UUID(), name: "Mac", isLocal: true, serverID: nil, host: nil),
                           service: service, metrics: metrics, observedAt: nil, current: true)
        XCTAssertEqual(row.memoryText, "256.0 MB")
        XCTAssertEqual(row.tcpPortsText, "8080")
        XCTAssertTrue(row.tcpPortsDetail.contains("[::1]:8080"))
    }
    /// Holds the store the hook saves into again, and what that nested save did.
    final class Reentrant: @unchecked Sendable {
        var store: ServiceCollectionStore?
        var entered = false
        var nested: Result<String, Error>?
    }

    /// `didSave` is a test instrument: it runs after the write and after the file lock is released, so a hook that is slow, or that saves
    /// again, does not hold the lock against another writer (a save made from inside the hook fails on the lock if it is still held).
    func testTheSaveHookRunsAfterTheFileLockIsReleased() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-hook-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let box = Reentrant()
        let store = ServiceCollectionStore(url: directory.appendingPathComponent("groups.json"), didSave: { _ in
            guard !box.entered else { return }
            box.entered = true
            box.nested = Result { try box.store!.change { $0.mine.insert("saved from the hook") }.revision }
        })
        box.store = store
        let outer = try store.change { $0.mine.insert("outer") }
        guard case .success? = box.nested else { return XCTFail("the save from inside the hook did not work: \(String(describing: box.nested)) (the lock was still held)") }
        XCTAssertEqual(try store.load().mine, ["outer", "saved from the hook"], "both saves are in the file")
        XCTAssertNotEqual(try store.loadSnapshot().revision, outer.revision, "the nested save came after the outer one")
    }

    func testTheSaveHookIsCalledOncePerSuccessfulSaveWithTheRevisionThatWasReturnedAndNeverForAFailedOne() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-hook-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        final class Log: @unchecked Sendable { var revisions: [String] = [] }
        let log = Log()
        let store = ServiceCollectionStore(url: directory.appendingPathComponent("groups.json"), didSave: { log.revisions.append($0) })
        let first = try store.change { $0.mine.insert("a") }
        XCTAssertEqual(log.revisions, [first.revision])
        XCTAssertThrowsError(try store.change(expectedRevision: "not the current revision") { $0.mine.insert("b") })
        XCTAssertThrowsError(try store.change { _ in throw BoardError.message("edit refused") })
        XCTAssertEqual(log.revisions, [first.revision], "a refused or failed change is not a save")
        let second = try store.change { $0.mine.insert("c") }
        XCTAssertEqual(log.revisions, [first.revision, second.revision])
    }

    func testGroupNamesAreValidatedAndRenamingKeepsMembership() throws {
        var value = ServiceCollections()
        try value.saveGroup(id: nil, name: "  APIs  ")
        let id = try XCTUnwrap(value.groups.first?.id)
        value.groups[0].members.insert("local|gui/501/test")
        XCTAssertThrowsError(try value.saveGroup(id: nil, name: "apis"))
        XCTAssertThrowsError(try value.saveGroup(id: nil, name: "  "))
        try value.saveGroup(id: id, name: "Services")
        XCTAssertEqual(value.groups[0].members, ["local|gui/501/test"])
        XCTAssertEqual(value.groups[0].id, id)
    }
    func testTwoWritersMergeUnrelatedEditsAndCorruptionIsPreserved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lb-groups-\(UUID().uuidString)")
        let store = ServiceCollectionStore(url: root.appendingPathComponent("groups.json"))
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        _ = try store.change { try $0.saveGroup(id: nil, name: "One") }
        let second = ServiceCollectionStore(url: store.url)
        _ = try second.change { try $0.saveGroup(id: nil, name: "Two") }
        _ = try store.change { $0.mine.insert("local|gui/501/test") }
        XCTAssertEqual(try store.load().groups.map(\.name), ["One", "Two"])
        let corrupted = Data("broken JSON".utf8)
        try corrupted.write(to: store.url)
        XCTAssertThrowsError(try store.change { $0.mine = [] })
        XCTAssertEqual(try Data(contentsOf: store.url), corrupted)
    }
    @MainActor
    func testLocalIdentityStaysStableAndDifferentRemoteServersStaySeparate() {
        let service = Service(label: "same", domain: "gui/501")
        func row(_ local: Bool, _ server: ServerID?) -> BoardRow {
            BoardRow(id: UUID().uuidString, server: ServerRef(descriptorID: UUID(), name: "Mac", isLocal: local, serverID: server, host: nil),
                     service: service, metrics: nil, observedAt: nil, current: true)
        }
        XCTAssertEqual(ServiceCollections.key(row(true, nil)), ServiceCollections.key(row(true, ServerID(UUID()))))
        XCTAssertNotEqual(ServiceCollections.key(row(false, ServerID(UUID()))), ServiceCollections.key(row(false, ServerID(UUID()))))
    }
    @MainActor
    func testModelMineGroupFiltersAndDeleteNeverRemoveService() throws {
        let suite = "lb-group-model-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let row = try XCTUnwrap(model.rows.first)
        if model.isMine(row) { model.toggleMine(row) }
        model.toggleMine(row)
        XCTAssertTrue(model.inFilter(row, "내 서비스"))
        XCTAssertTrue(model.editCollections { try $0.saveGroup(id: nil, name: "Test") })
        let group = try XCTUnwrap(model.collections.groups.first { $0.name == "Test" })
        model.toggleGroup(row, group: group)
        XCTAssertTrue(model.inFilter(row, group.filter))
        model.filter = group.filter; model.deleteGroup(group)
        XCTAssertEqual(model.filter, "전체 서비스")
        XCTAssertTrue(model.isMine(row))
        XCTAssertTrue(model.rows.contains { $0.id == row.id })
        XCTAssertNil(defaults.data(forKey: "groups"), "demo classifications must not persist")
    }
    @MainActor
    func testSwitchingFromLiveToDemoShowsSeededMyServices() throws {
        let suite = "lb-group-source-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: false)
        model.changeSource()
        XCTAssertTrue(model.demo)
        XCTAssertEqual(model.collections.mine.count, 3)
        XCTAssertEqual(model.collections.groups.count, 2)
        XCTAssertEqual(model.rows.filter(model.isMine).count, 3)
    }
}
