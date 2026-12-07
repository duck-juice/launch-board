import XCTest
import Darwin
@testable import LaunchBoardCore

final class MonitoringIPCTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = try makePrivateRoot() }
    override func tearDown() { cleanup(root) }

    func startFixture(_ paths: CollectorPaths, interval: TimeInterval = 0.1) throws -> CollectorRuntime {
        let runtime = try CollectorRuntime(paths: paths, interval: interval, observer: FixtureObserver(restartEvery: 1_000), sampler: FixtureSampler(), launchdSession: "Fixture")
        runtime.startSampling()
        return runtime
    }
    func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { usleep(20_000) }
    }

    func testTwoClientsShareOneCollectorSessionAndStore() throws {
        let paths = CollectorPaths(root: root)
        let runtime = try startFixture(paths); defer { runtime.stop() }
        let a = try MonitorConnection.open(.local(), paths: paths), b = try MonitorConnection.open(.local(), paths: paths)
        defer { a.close(); b.close() }
        XCTAssertEqual(a.hello, b.hello)
        XCTAssertTrue(a.hello.readOnly)
        waitFor { ((try? a.snapshot().sequence) ?? 0) >= 4 }
        let first = try a.snapshot()
        // CPU is nil for a first sample and for a tick that came too late to measure (a gap), so a loaded machine can hand back a
        // snapshot without it. Wait for one that has it instead of assuming the fourth tick does.
        var second = try b.snapshot()
        waitFor {
            guard let latest = try? b.snapshot() else { return false }
            second = latest
            return latest.services.first { $0.label.hasSuffix(".busy") }?.metrics?.cpuPercent != nil
        }
        XCTAssertEqual(first.collectorSessionID, second.collectorSessionID)
        XCTAssertGreaterThanOrEqual(second.sequence, first.sequence)
        let busy = try XCTUnwrap(second.services.first { $0.label.hasSuffix(".busy") }?.metrics)
        let busyCPU = try XCTUnwrap(busy.cpuPercent, "the busy fixture has a measured CPU interval within the wait")
        XCTAssertEqual(busyCPU, 50, accuracy: 5)                            // deterministic synthetic load
        XCTAssertEqual(busy.rssBytes, 256 << 20)
        XCTAssertNil(second.services.first { $0.label.hasSuffix(".failed") }?.metrics)
        XCTAssertTrue(second.store.available)
        let history = try b.history(HistoryQuery(domain: MonitorFixture.domain, label: "dev.launchboard.fixture.busy", since: Date().addingTimeInterval(-60), resolution: .raw))
        XCTAssertGreaterThanOrEqual(history.points.count, 3)
        // Clients closing does not stop collection.
        a.close(); b.close()
        let before = runtime.engine.snapshot().sequence
        waitFor { runtime.engine.snapshot().sequence >= before + 2 }
        XCTAssertGreaterThanOrEqual(runtime.engine.snapshot().sequence, before + 2)
        // Snapshot JSON never carries the fixture's synthetic definition or log paths.
        let json = String(decoding: try MonitorJSON.encoder().encode(runtime.engine.snapshot()), as: UTF8.self)
        XCTAssertFalse(json.contains("/fixture/"))
    }

    func testPinnedIdentityMismatchIsRejected() throws {
        let paths = CollectorPaths(root: root)
        let runtime = try startFixture(paths); defer { runtime.stop() }
        var descriptor = ServerDescriptor.local(); descriptor.pinnedServerID = ServerID(UUID())
        XCTAssertThrowsError(try MonitorConnection.open(descriptor, paths: paths)) { XCTAssertEqual(($0 as? MonitorClientError)?.kind, .identityMismatch) }
        let hello = try MonitorConnection.open(.local(), paths: paths).hello
        XCTAssertNoThrow(try MonitorConnection.open(ServerDescriptor.local().pinned(to: hello), paths: paths).close())
    }

    func testSingletonLockAndPersistentServerIDWithFreshSession() throws {
        let paths = CollectorPaths(root: root)
        let runtime = try startFixture(paths)
        XCTAssertThrowsError(try CollectorRuntime(paths: paths, observer: FixtureObserver(), sampler: FixtureSampler(), launchdSession: "Fixture")) {
            XCTAssertEqual($0 as? CollectorSetupError, .alreadyRunning)
        }
        let first = try XCTUnwrap({ if case let .running(hello) = CollectorProbe.probe(paths: paths) { return hello }; return nil }())
        runtime.stop()
        XCTAssertEqual(SafePath.inspectSocket(paths.socket), .missing, "graceful stop removes the socket it bound")
        if case .running = CollectorProbe.probe(paths: paths) { XCTFail("probe must not start anything") }
        let again = try startFixture(paths); defer { again.stop() }
        let second = try XCTUnwrap({ if case let .running(hello) = CollectorProbe.probe(paths: paths) { return hello }; return nil }())
        XCTAssertEqual(first.server.serverID, second.server.serverID)
        XCTAssertNotEqual(first.collector.sessionID, second.collector.sessionID)
        var info = stat()
        XCTAssertEqual(lstat(paths.socket.path, &info), 0); XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(lstat(paths.runtimeDirectory.path, &info), 0); XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func testUnsafeSocketPathsAreNeverUnlinked() throws {
        let paths = CollectorPaths(root: root)
        try SafePath.ensurePrivateDirectory(paths.runtimeDirectory)
        try Data("sentinel".utf8).write(to: paths.socket)
        XCTAssertThrowsError(try CollectorRuntime(paths: paths, observer: FixtureObserver(), sampler: FixtureSampler(), launchdSession: "Fixture"))
        XCTAssertEqual(try String(contentsOf: paths.socket, encoding: .utf8), "sentinel")
        try FileManager.default.removeItem(at: paths.socket)
        try FileManager.default.createSymbolicLink(atPath: paths.socket.path, withDestinationPath: root.appendingPathComponent("elsewhere").path)
        XCTAssertThrowsError(try CollectorRuntime(paths: paths, observer: FixtureObserver(), sampler: FixtureSampler(), launchdSession: "Fixture"))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: paths.socket.path))
        // The lock was released after each refusal, so a clean start works.
        try FileManager.default.removeItem(at: paths.socket)
        try startFixture(paths).stop()
    }

    func testStaleSocketFromCrashedCollectorIsReplacedUnderLock() throws {
        let paths = CollectorPaths(root: root)
        try SafePath.ensurePrivateDirectory(paths.runtimeDirectory)
        // Simulate a crash: a bound socket left behind with no listener.
        var address = try UnixSocket.address(paths.socket.path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertEqual(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }, 0)
        close(fd)
        XCTAssertEqual(SafePath.inspectSocket(paths.socket), .ownedSocket)
        XCTAssertThrowsError(try LocalCollectorClient(paths: paths)) { XCTAssertEqual(($0 as? MonitorClientError)?.kind, .unavailable) }
        let runtime = try startFixture(paths); defer { runtime.stop() }
        XCTAssertNoThrow(try LocalCollectorClient(paths: paths).hello())
    }

    func testServerDeadlineSizeLimitAndPeerDisconnects() throws {
        let paths = CollectorPaths(root: root)
        let runtime = try startFixture(paths); defer { runtime.stop() }
        runtime.server.requestDeadline = 0.3
        let partial = try RawSocket(path: paths.socket.path)
        partial.send(#"{"v":1,"id":"p""#)
        let started = Date()
        XCTAssertEqual(try partial.response()?.error?.code, .timeout)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)

        let big = try RawSocket(path: paths.socket.path)
        big.send(Data(repeating: 0x61, count: MonitorProtocol.maxRequestBytes + 10) + Data([0x0A]))
        XCTAssertEqual(try big.response()?.error?.code, .tooLarge)

        let denied = try RawSocket(path: paths.socket.path)
        denied.send(#"{"v":1,"id":"d","method":"restart","label":"x"}"# + "\n" + #"{"v":1,"id":"e","method":"hello"}"# + "\n")
        let channel = FrameChannel(readFD: denied.fd, writeFD: -1)
        let first = try MonitorJSON.decoder().decode(MonitorResponse.self, from: XCTUnwrap(channel.readFrame(maxBytes: 1 << 24, idle: 3, deadline: 3)))
        let second = try MonitorJSON.decoder().decode(MonitorResponse.self, from: XCTUnwrap(channel.readFrame(maxBytes: 1 << 24, idle: 3, deadline: 3)))
        XCTAssertEqual(first.id, "d"); XCTAssertEqual(first.error?.code, .readOnly)
        XCTAssertEqual(second.id, "e"); XCTAssertTrue(second.ok)

        // Clients that vanish mid-response (EPIPE) must not take the collector down.
        for _ in 0..<20 {
            let rude = try RawSocket(path: paths.socket.path)
            // Prove the server accepted this peer before opening the next one. Otherwise this
            // 20-peer burst can fill listen's 16-slot backlog before testing a response at all.
            rude.send(#"{"v":1,"id":"ready","method":"hello"}"# + "\n")
            XCTAssertTrue(try XCTUnwrap(rude.response()).ok)
            rude.send(#"{"v":1,"id":"s","method":"snapshot"}"# + "\n")
            shutdown(rude.fd, SHUT_RDWR)
        }
        waitFor { runtime.server.activeConnections == 0 }
        XCTAssertNoThrow(try LocalCollectorClient(paths: paths).snapshot())
    }

    func testCloseFromAnotherThreadUnblocksPendingCall() throws {
        // A peer that accepts but never answers: the local client must be cancellable.
        let paths = CollectorPaths(root: root)
        try SafePath.ensurePrivateDirectory(paths.runtimeDirectory)
        var address = try UnixSocket.address(paths.socket.path)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0); defer { close(listener); unlink(paths.socket.path) }
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        listen(listener, 1)
        let client = try LocalCollectorClient(paths: paths, timeout: 30)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { client.close() }
        let started = Date()
        XCTAssertThrowsError(try client.hello()) { XCTAssertEqual(($0 as? MonitorClientError)?.kind, .unavailable) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertThrowsError(try client.hello(), "closed client stays closed")
    }

    func testSSHClientFailureNeverFallsBackToLocal() throws {
        let paths = CollectorPaths(root: root)
        let runtime = try startFixture(paths); defer { runtime.stop() }
        // A failing ssh (exit 255 equivalent) reports a transport error even though a local collector is running.
        let failing = try SSHCollectorClient(executable: "/bin/sh", arguments: ["-c", "echo 'Host key verification failed.' >&2; exit 255"], timeout: 5)
        XCTAssertThrowsError(try failing.hello()) { error in
            XCTAssertEqual((error as? MonitorClientError)?.kind, .unavailable)
            XCTAssertTrue((error as? LocalizedError)?.errorDescription?.contains("호스트 키 확인") == true)
        }
        // A hung transport is cancelled by close() from another thread.
        let hung = try SSHCollectorClient(executable: "/bin/sleep", arguments: ["30"], timeout: 30)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { hung.close() }
        let started = Date()
        XCTAssertThrowsError(try hung.hello())
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        // Garbage on stdout is a protocol violation, not data.
        let noisy = try SSHCollectorClient(executable: "/bin/sh", arguments: ["-c", "echo 'Welcome to host'; sleep 5"], timeout: 5)
        XCTAssertThrowsError(try noisy.hello()) { XCTAssertEqual(($0 as? MonitorClientError)?.kind, .protocolError) }
        noisy.close()
    }

    /// Runs the bridge in-process on pipes and returns every stdout line.
    func runBridge(paths: CollectorPaths, input: String) throws -> (status: Int32, lines: [Data]) {
        var inFDs: [Int32] = [0, 0], outFDs: [Int32] = [0, 0]
        pipe(&inFDs); pipe(&outFDs)
        let readEnd = inFDs[0], writeEnd = outFDs[1]
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var status: Int32 = -1 }
        let box = Box()
        Thread {
            box.status = MonitorBridge.run(input: readEnd, output: writeEnd, paths: paths, timeout: 3, requestDeadline: 1)
            close(writeEnd); close(readEnd); done.signal()
        }.start()
        let bytes = Array(input.utf8)
        _ = bytes.withUnsafeBufferPointer { write(inFDs[1], $0.baseAddress, $0.count) }
        close(inFDs[1])
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true { let n = read(outFDs[0], &chunk, chunk.count); if n <= 0 { break }; output.append(contentsOf: chunk[0..<n]) }
        close(outFDs[0])
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        return (box.status, output.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast().map { Data($0) })
    }

    func testBridgeStdoutIsProtocolJSONOnly() throws {
        let paths = CollectorPaths(root: root)
        let runtime = try startFixture(paths); defer { runtime.stop() }
        let input = [#"{"v":1,"id":"1","method":"hello"}"#, #"{"v":1,"id":"2","method":"stop","label":"x"}"#, "garbage",
                     #"{"v":1,"id":"3","method":"snapshot"}"#, #"{"v":1,"id":"4","method":"exec","argv":["/bin/sh"]}"#].joined(separator: "\n") + "\n"
        let result = try runBridge(paths: paths, input: input)
        XCTAssertEqual(result.status, 0)
        let responses = try result.lines.map { try MonitorJSON.decoder().decode(MonitorResponse.self, from: $0) }
        XCTAssertEqual(responses.map(\.id), ["1", "2", nil, "3", "4"])
        XCTAssertEqual(responses.map(\.ok), [true, false, false, true, false])
        XCTAssertEqual(responses[1].error?.code, .readOnly); XCTAssertEqual(responses[2].error?.code, .invalidRequest); XCTAssertEqual(responses[4].error?.code, .readOnly)
        XCTAssertEqual(responses[3].snapshot?.serverID, responses[0].hello?.server.serverID)
        // Partial trailing frame: error line then non-zero exit, still JSON only.
        let truncated = try runBridge(paths: paths, input: #"{"v":1,"id":"5","method":"hel"#)
        XCTAssertEqual(truncated.status, 2)
        XCTAssertEqual(try truncated.lines.map { try MonitorJSON.decoder().decode(MonitorResponse.self, from: $0).error?.code }, [.invalidRequest])
    }

    func testBridgeWithoutCollectorAnswersUnavailableAndRunsNothingElse() throws {
        let paths = CollectorPaths(root: root)
        let result = try runBridge(paths: paths, input: #"{"v":1,"id":"a","method":"snapshot"}"# + "\n" + #"{"v":1,"id":"b","method":"hello"}"# + "\n")
        XCTAssertEqual(result.status, 0)
        let responses = try result.lines.map { try MonitorJSON.decoder().decode(MonitorResponse.self, from: $0) }
        XCTAssertEqual(responses.map(\.id), ["a", "b"])
        XCTAssertEqual(responses.compactMap(\.error?.code), [.collectorUnavailable, .collectorUnavailable])
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.serverIDFile.path), "bridge must not create collector state")
    }
}

final class MonitoringPathsTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = try makePrivateRoot() }
    override func tearDown() { cleanup(root) }

    func testPrivateDirectoryChecks() throws {
        let good = root.appendingPathComponent("a/b/c")
        XCTAssertNoThrow(try SafePath.ensurePrivateDirectory(good))
        var info = stat(); lstat(good.path, &info); XCTAssertEqual(info.st_mode & 0o777, 0o700)
        let open = root.appendingPathComponent("open"); mkdir(open.path, 0o755); chmod(open.path, 0o755)
        XCTAssertThrowsError(try SafePath.ensurePrivateDirectory(open))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: good)
        XCTAssertThrowsError(try SafePath.ensurePrivateDirectory(link))
        // A group/other-writable ancestor without the sticky bit is not trusted.
        let shared = root.appendingPathComponent("shared"); mkdir(shared.path, 0o777); chmod(shared.path, 0o777)
        XCTAssertThrowsError(try SafePath.ensurePrivateDirectory(shared.appendingPathComponent("x/y")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("x").path), "nothing is created under an untrusted ancestor")
        chmod(shared.path, 0o1777)
        XCTAssertNoThrow(try SafePath.ensurePrivateDirectory(shared.appendingPathComponent("x")))
    }

    func testServerIDFileCreateReloadCorruptAndFIFO() throws {
        let url = root.appendingPathComponent("server-id")
        let id = try ServerIDFile.loadOrCreate(url)
        XCTAssertEqual(try ServerIDFile.loadOrCreate(url), id)
        try Data("not-a-uuid".utf8).write(to: url)
        XCTAssertThrowsError(try ServerIDFile.loadOrCreate(url))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "not-a-uuid", "damaged identity is reported, not replaced")
        let fifo = root.appendingPathComponent("fifo-id")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let started = Date()
        XCTAssertThrowsError(try ServerIDFile.load(fifo))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testLockIsExclusiveAndReleaseIdempotent() throws {
        let url = root.appendingPathComponent("lock")
        let lock = try SingleInstanceLock(acquire: url)
        XCTAssertThrowsError(try SingleInstanceLock(acquire: url)) { XCTAssertEqual($0 as? CollectorSetupError, .alreadyRunning) }
        DispatchQueue.concurrentPerform(iterations: 8) { _ in lock.release() }
        XCTAssertNoThrow(try SingleInstanceLock(acquire: url).release())
    }

    func testLongRootsUseDistinctStableFallbackSockets() {
        let long = String(repeating: "x", count: 90)
        let a = CollectorPaths(root: root.appendingPathComponent(long + "a")), b = CollectorPaths(root: root.appendingPathComponent(long + "b"))
        XCTAssertNotEqual(a.socket, b.socket)
        XCTAssertLessThanOrEqual(a.socket.path.utf8.count, CollectorPaths.socketPathLimit)
        XCTAssertEqual(a, CollectorPaths(root: root.appendingPathComponent(long + "a")))
        XCTAssertEqual(CollectorPaths(root: root).socket, root.appendingPathComponent("run/collector.sock"))
        XCTAssertTrue(try CollectorPaths.standard().root.path.hasSuffix("/Library/Application Support/LaunchBoard"))
    }

    func testServerConfigStoreRoundTrip() throws {
        let store = ServerConfigStore(url: root.appendingPathComponent("cfg/servers.json"))
        XCTAssertEqual(try store.load(), [])
        let servers = [ServerDescriptor(name: "mini", transport: .ssh(SSHTransportConfig(host: "mini", user: "dev")), pinnedServerID: ServerID(UUID()))]
        try store.save(servers)
        XCTAssertEqual(try store.load(), servers)
        var info = stat(); stat(store.url.path, &info); XCTAssertEqual(info.st_mode & 0o777, 0o600)
        try Data("{".utf8).write(to: store.url)
        XCTAssertThrowsError(try store.load())
    }
}
