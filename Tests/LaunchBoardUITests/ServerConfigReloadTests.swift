import XCTest
import Darwin
@testable import LaunchBoard
import LaunchBoardCore

/// BoardModel against a servers file that the CLI changes underneath it, in a private temp root.
/// Remote polling is off, so no ssh process starts; no registration, no network.
final class ServerConfigReloadTests: XCTestCase {
    func ssh(_ name: String) -> ServerDescriptor { ServerDescriptor(name: name, transport: .ssh(SSHTransportConfig(host: "\(name).example.invalid"))) }

    @MainActor
    func testStaleGUIWritesReloadInsteadOfOverwritingCLIChanges() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("lbcfg-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        XCTAssertEqual(mkdir(root.path, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ServerConfigStore(url: CollectorPaths(root: root).serversFile)   // stands in for the CLI
        func cli(_ edit: ([ServerDescriptor]) -> [ServerDescriptor]) throws { let base = try store.loadSnapshot(); try store.save(edit(base.servers), expected: base) }

        let a = ssh("a"), b = ssh("b"), c = ssh("c")
        let local = ServerDescriptor.local()
        try store.save([local, a, b])
        let model = BoardModel(preferences: defaults, demo: false, testCollectorRoot: root)
        model.pollsRemotes = false
        XCTAssertEqual(model.remotes.map(\.descriptor), [a, b])

        // Addition: the CLI adds c before the board notices. The board's edit is refused, the list reloads and c survives.
        try cli { $0 + [c] }
        var renamed = a; renamed.name = "a2"
        XCTAssertFalse(model.updateServer(renamed, original: a))
        XCTAssertNotNil(model.serversError)
        XCTAssertEqual(try store.load(), [local, a, b, c])
        XCTAssertEqual(model.remotes.map(\.descriptor), [a, b, c])
        XCTAssertTrue(model.updateServer(renamed, original: a), "the same edit applies once based on the current list")
        XCTAssertNil(model.serversError)
        XCTAssertEqual(try store.load(), [local, renamed, b, c], "the CLI's local entry is kept")

        // Pin: the periodic reload picks up a CLI pin; an old settings form or trust sheet for b cannot revert it.
        let pin = ServerID(UUID())
        var pinnedB = b; pinnedB.pinnedServerID = pin; pinnedB.pinnedUserName = "cli"
        try cli { $0.map { $0.id == b.id ? pinnedB : $0 } }
        model.reloadServersIfChanged()
        XCTAssertEqual(model.remote(b.id)?.descriptor, pinnedB)
        XCTAssertNil(model.remote(b.id)?.hello, "a re-pinned entry starts a fresh contact")
        var oldForm = b; oldForm.name = "b from old form"
        XCTAssertFalse(model.updateServer(oldForm, original: b))
        XCTAssertEqual(model.serversError, BoardModel.staleServerEditMessage)
        XCTAssertFalse(model.removeServer(b))
        XCTAssertFalse(model.trust(b.id, hello: DemoData.hello(ServerID(UUID()), host: "b", startedMinutesAgo: 1)))
        XCTAssertEqual(try store.load(), [local, renamed, pinnedB, c])

        // Removal: the CLI removes c before the board notices; unpinning b from the stale list cannot bring c back.
        try cli { $0.filter { $0.id != c.id } }
        model.forgetPin(b.id)
        XCTAssertNotNil(model.serversError)
        XCTAssertEqual(try store.load(), [local, renamed, pinnedB])
        XCTAssertEqual(model.remotes.map(\.descriptor), [renamed, pinnedB])
        XCTAssertFalse(model.removeServer(c), "an entry already removed elsewhere is not saved again")

        // Contention: another writer holds the lock; the board fails fast as busy instead of freezing the main actor.
        let holder = open(store.lockURL.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(holder, 0)
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)
        let started = ContinuousClock.now
        XCTAssertFalse(model.addServer(ssh("d")))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        XCTAssertNotNil(model.serversError)
        close(holder)
        XCTAssertEqual(try store.load(), [local, renamed, pinnedB])

        // Malformed file: reported, the list is emptied, and nothing the board does overwrites it.
        let corrupt = Data("[{\"name\": ".utf8)
        try corrupt.write(to: store.url)
        model.reloadServersIfChanged()
        XCTAssertTrue(model.remotes.isEmpty)
        XCTAssertNotNil(model.serversError)
        XCTAssertFalse(model.addServer(ssh("e")))
        model.saveServers([a])
        XCTAssertEqual(try Data(contentsOf: store.url), corrupt)
    }
}
