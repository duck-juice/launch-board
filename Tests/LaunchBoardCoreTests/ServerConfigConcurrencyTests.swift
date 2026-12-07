import XCTest
import Darwin
@testable import LaunchBoardCore

/// Shared servers file written by the app and the CLI: a stale writer fails as a conflict and the file keeps the other writer's change.
/// Synthetic descriptors in a private temp root; no ssh, no network.
final class ServerConfigConcurrencyTests: XCTestCase {
    var root: URL!
    var store: ServerConfigStore!
    override func setUpWithError() throws {
        root = try makePrivateRoot()
        store = ServerConfigStore(url: root.appendingPathComponent("cfg/servers.json"))
    }
    override func tearDown() { cleanup(root) }

    func server(_ name: String) -> ServerDescriptor { Self.server(name) }
    static func server(_ name: String) -> ServerDescriptor { ServerDescriptor(name: name, transport: .ssh(SSHTransportConfig(host: "\(name).example.invalid"))) }
    func bytes() throws -> Data { try Data(contentsOf: store.url) }

    func testStaleWriterCannotDropAnAddition() throws {
        let a = server("a")
        try store.save([a])
        let gui = try store.loadSnapshot()
        let cli = try store.loadSnapshot()
        try store.save(cli.servers + [server("b")], expected: cli)
        let afterCLI = try bytes()
        var edited = a; edited.name = "a2"
        XCTAssertThrowsError(try store.save([edited], expected: gui)) { XCTAssertEqual($0 as? ServerConfigError, .conflict) }
        XCTAssertEqual(try bytes(), afterCLI)
        XCTAssertEqual(try store.load().map(\.name), ["a", "b"])
        // Rebased on the current file the same edit keeps the addition.
        let current = try store.loadSnapshot()
        try store.save(current.servers.map { $0.id == a.id ? edited : $0 }, expected: current)
        XCTAssertEqual(try store.load().map(\.name), ["a2", "b"])
    }

    func testStaleWriterCannotRevertAPin() throws {
        let a = server("a"), pin = ServerID(UUID())
        try store.save([a])
        let gui = try store.loadSnapshot()
        let cli = try store.loadSnapshot()
        try store.save([a].map { var copy = $0; copy.pinnedServerID = pin; return copy }, expected: cli)
        XCTAssertThrowsError(try store.save([a, server("c")], expected: gui)) { XCTAssertEqual($0 as? ServerConfigError, .conflict) }
        XCTAssertEqual(try store.load().first?.pinnedServerID, pin)
        XCTAssertEqual(try store.load().count, 1)
    }

    func testStaleWriterCannotResurrectARemovedServer() throws {
        let a = server("a"), b = server("b")
        try store.save([a, b])
        let gui = try store.loadSnapshot()
        let cli = try store.loadSnapshot()
        try store.save(cli.servers.filter { $0.id != b.id }, expected: cli)
        var pinned = a; pinned.pinnedServerID = ServerID(UUID())
        XCTAssertThrowsError(try store.save([pinned, b], expected: gui)) { XCTAssertEqual($0 as? ServerConfigError, .conflict) }
        XCTAssertEqual(try store.load(), [a])
    }

    func testDefaultSaveOnlyCreatesAndNeverReplaces() throws {
        try store.save([server("a")])
        let before = try bytes()
        XCTAssertThrowsError(try store.save([server("b")])) { XCTAssertEqual($0 as? ServerConfigError, .conflict) }
        XCTAssertEqual(try bytes(), before)
        // A writer that saw the file missing cannot replace one created since.
        XCTAssertThrowsError(try store.save([], expected: .missing))
        var info = stat(); stat(store.url.path, &info); XCTAssertEqual(info.st_mode & 0o777, 0o600)
        stat(store.lockURL.path, &info); XCTAssertEqual(info.st_mode & 0o777, 0o600)
    }

    func testConcurrentWritersThatRebaseOnConflictLoseNothing() throws {
        try store.save([])
        let names = (0..<8).map { "w\($0)" }
        let errors = ErrorBox(), url = store.url
        DispatchQueue.concurrentPerform(iterations: names.count) { index in
            let writer = ServerConfigStore(url: url, lockTimeout: 5)
            for _ in 0..<200 {
                do {
                    let base = try writer.loadSnapshot()
                    try writer.save(base.servers + [Self.server(names[index])], expected: base)
                    return
                } catch ServerConfigError.conflict { continue } catch { errors.add(error); return }
            }
            errors.add(ServerConfigError.busy)
        }
        XCTAssertTrue(errors.values.isEmpty, "\(errors.values)")
        XCTAssertEqual(Set(try store.load().map(\.name)), Set(names))
    }

    func testLockContentionIsBoundedAndLeavesTheFileUnchanged() throws {
        try store.save([server("a")])
        let base = try store.loadSnapshot(), before = try bytes()
        let holder = open(store.lockURL.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(holder, 0)
        defer { close(holder) }
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)
        let blocked = ServerConfigStore(url: store.url, lockTimeout: 0.2)
        let started = ContinuousClock.now
        XCTAssertThrowsError(try blocked.save([server("b")], expected: base)) { XCTAssertEqual($0 as? ServerConfigError, .busy) }
        let waited = ContinuousClock.now - started
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(150))
        XCTAssertLessThan(waited, .seconds(2))
        XCTAssertEqual(try bytes(), before)
        // Timeouts are clamped, so a bad value cannot wait forever.
        XCTAssertEqual(ServerConfigStore(url: store.url, lockTimeout: .infinity).lockTimeout, ServerConfigStore.defaultLockTimeout)
        XCTAssertEqual(ServerConfigStore(url: store.url, lockTimeout: 1e9).lockTimeout, ServerConfigStore.maxLockTimeout)
        XCTAssertEqual(ServerConfigStore(url: store.url, lockTimeout: -1).lockTimeout, 0)
        flock(holder, LOCK_UN)
        try blocked.save([server("b")], expected: base)
        XCTAssertEqual(try store.load().map(\.name), ["b"])
    }

    func testMalformedConfigIsReportedAndNeverOverwritten() throws {
        try SafePath.ensurePrivateDirectory(store.url.deletingLastPathComponent())
        let corrupt = Data("[{\"name\": ".utf8)
        try corrupt.write(to: store.url)
        XCTAssertThrowsError(try store.loadSnapshot())
        for expected in [ServerConfigSnapshot.missing, ServerConfigSnapshot(servers: [], contents: corrupt)] {
            XCTAssertThrowsError(try store.save([server("a")], expected: expected))
            XCTAssertEqual(try bytes(), corrupt)
        }
    }

    func testUnsafeConfigOrLockPathIsRefused() throws {
        let directory = store.url.deletingLastPathComponent()
        try SafePath.ensurePrivateDirectory(directory)
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try Data("[]".utf8).write(to: elsewhere)
        // A symlinked lock is refused before anything is read or written.
        XCTAssertEqual(symlink(elsewhere.path, store.lockURL.path), 0)
        XCTAssertThrowsError(try store.save([server("a")]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
        unlink(store.lockURL.path)
        // A symlinked config is not followed for reading or writing.
        XCTAssertEqual(symlink(elsewhere.path, store.url.path), 0)
        XCTAssertThrowsError(try store.loadSnapshot())
        XCTAssertThrowsError(try store.save([server("a")], expected: .missing))
        XCTAssertEqual(try Data(contentsOf: elsewhere), Data("[]".utf8))
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Error] = []
    func add(_ error: Error) { lock.lock(); stored.append(error); lock.unlock() }
    var values: [Error] { lock.lock(); defer { lock.unlock() }; return stored }
}
