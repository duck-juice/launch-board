import XCTest
import Darwin
@testable import LaunchBoardCore

/// Runs the built `launchboard mcp` as a child process over stdio against a synthetic collector (`--fixture`) in a private root.
/// No launchctl, no real services, no SSH; `--collector-only` keeps definition files, logs and control out.
final class MCPIntegrationTests: XCTestCase {
    var root: URL!
    var collector: Process?
    var server: Process?

    override func tearDown() {
        for process in [server, collector].compactMap({ $0 }) where process.isRunning { process.terminate(); process.waitUntilExit() }
        if let root { cleanup(root) }
    }

    func product(_ name: String) throws -> URL {
        // swift test builds the executables next to the test bundle.
        let url = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent(name)
        guard FileManager.default.isExecutableFile(atPath: url.path) else { throw XCTSkip("\(name) not built next to the tests") }
        return url
    }

    func testStdioSessionAgainstSyntheticCollector() throws {
        root = try makePrivateRoot()
        let paths = CollectorPaths(root: root)
        let collector = Process()
        collector.executableURL = try product("launchboard-collector")
        collector.arguments = ["--fixture", "--root", root.path, "--interval", "0.2"]
        collector.standardError = FileHandle.nullDevice
        try collector.run()
        self.collector = collector
        var ready = false
        for _ in 0..<100 {
            if case .running = CollectorProbe.probe(paths: paths) { ready = true; break }
            usleep(50_000)
        }
        XCTAssertTrue(ready, "fixture collector did not start")
        usleep(600_000)   // a few samples, so CPU intervals exist

        let server = Process()
        server.executableURL = try product("launchboard-cli")
        server.arguments = ["mcp", "--root", root.path, "--collector-only"]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        server.standardInput = input; server.standardOutput = output; server.standardError = errors
        try server.run()
        self.server = server
        let reader = LineReader(output.fileHandleForReading)

        func request(_ id: Int, _ method: String, _ params: JSONValue = [:]) throws -> JSONValue {
            input.fileHandleForWriting.write(JSONValue.object(["jsonrpc": "2.0", "id": .int(Int64(id)), "method": .string(method), "params": params]).serialized() + Data("\n".utf8))
            let line = try XCTUnwrap(reader.next(timeout: 20), "no response to \(method)")
            let response = try JSONDecoder().decode(JSONValue.self, from: line)
            XCTAssertEqual(response["id"], .int(Int64(id)))
            return response
        }
        func tool(_ id: Int, _ name: String, _ arguments: JSONValue = [:]) throws -> JSONValue {
            let result = try XCTUnwrap(request(id, "tools/call", ["name": .string(name), "arguments": arguments])["result"], name)
            XCTAssertEqual(result["content"]?.array?.count, 2, name)
            return result
        }

        let initialize = try request(1, "initialize", ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "integration", "version": "1"]])
        XCTAssertEqual(initialize["result"]?["protocolVersion"], "2025-11-25")
        input.fileHandleForWriting.write(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8) + Data("\n".utf8))
        let tools = try XCTUnwrap(request(2, "tools/list")["result"]?["tools"]?.array)
        XCTAssertEqual(tools.count, 11)
        XCTAssertEqual(Set(tools.compactMap { $0["name"]?.string }).isSuperset(of: ["list_my_services", "add_my_service", "remove_my_service"]), true)

        let servers = try tool(3, "list_servers")
        XCTAssertEqual(servers["isError"], false)
        XCTAssertEqual(servers["structuredContent"]?["servers"]?.array?.first?["connection"], "ok")
        XCTAssertEqual(servers["structuredContent"]?["servers"]?.array?.first?["collectorVersion"], .string(CollectorAgent.version))

        let list = try tool(4, "list_services", ["server": "local"])
        let rows = try XCTUnwrap(list["structuredContent"]?["services"]?.array)
        XCTAssertEqual(rows.count, MonitorFixture.specs.count)
        XCTAssertTrue(rows.allSatisfy { $0["health"] == "unknown" })
        XCTAssertEqual(try tool(5, "list_services", ["state": "failed"])["structuredContent"]?["services"]?.array?.map { $0["label"] }, ["dev.launchboard.fixture.failed"])

        let detail = try tool(6, "get_service", ["service_id": .string("\(MonitorFixture.domain)/dev.launchboard.fixture.busy")])
        XCTAssertEqual(detail["isError"], false)
        XCTAssertEqual(detail["structuredContent"]?["state"], "running")
        XCTAssertEqual(detail["structuredContent"]?["history"]?["available"], true)
        XCTAssertEqual(detail["structuredContent"]?["controlPolicy"]?["allowed"], false)

        let summary = try tool(7, "summarize")
        XCTAssertEqual(summary["isError"], false)
        XCTAssertNotNil(summary["structuredContent"]?["servers"]?.array?.first?["attention"])

        let log = try tool(8, "read_log", ["service_id": .string("\(MonitorFixture.domain)/dev.launchboard.fixture.busy"), "stream": "stdout"])
        XCTAssertEqual(log["isError"], true)
        let stop = try tool(9, "stop_service", ["service_id": .string("\(MonitorFixture.domain)/dev.launchboard.fixture.busy")])
        XCTAssertEqual(stop["isError"], true, "collector-only mode never controls")

        // ‘내 서비스’ (D-0036): the list of this synthetic root only, checked against the fixture collector's observation.
        let busy = "\(MonitorFixture.domain)/dev.launchboard.fixture.busy"
        XCTAssertEqual(try tool(20, "list_my_services")["structuredContent"]?["mineCount"], 0)
        let added = try tool(21, "add_my_service", ["service_id": .string(busy), "group": "합성 그룹"])
        XCTAssertEqual(added["isError"], false)
        XCTAssertEqual(added["structuredContent"]?["observed"], true)
        XCTAssertEqual(try tool(22, "add_my_service", ["service_id": .string(busy)])["structuredContent"]?["changed"], false)
        XCTAssertEqual(try tool(23, "add_my_service", ["service_id": .string("\(MonitorFixture.domain)/dev.launchboard.fixture.absent")])["structuredContent"]?["error"]?["code"], "not_observed")
        let listed = try tool(24, "list_my_services")["structuredContent"]
        XCTAssertEqual(listed?["mine"]?.array?.map { $0["key"] }, [.string("local|" + busy)])
        XCTAssertEqual(listed?["groups"]?.array?.first?["name"], "합성 그룹")
        XCTAssertEqual(try tool(25, "remove_my_service", ["service_id": .string(busy)])["structuredContent"]?["changed"], true)
        XCTAssertEqual(try tool(26, "list_my_services")["structuredContent"]?["mineCount"], 0)
        XCTAssertEqual(try ServiceCollectionStore(url: ServiceCollectionStore.url(root: root)).load().groups.first?.members, ["local|" + busy], "the group keeps it")

        XCTAssertEqual(try request(10, "nope")["error"]?["code"], .int(-32601))
        input.fileHandleForWriting.write(Data("{garbage\n".utf8))
        let parse = try JSONDecoder().decode(JSONValue.self, from: try XCTUnwrap(reader.next(timeout: 10)))
        XCTAssertEqual(parse["error"]?["code"], .int(-32700))

        try input.fileHandleForWriting.close()
        server.waitUntilExit()
        XCTAssertEqual(server.terminationStatus, 0)
        XCTAssertNil(reader.next(timeout: 1), "stdout carries protocol messages only")
        // Reads leave no record; the refused log read and control request do.
        let recorded = try MCPAuditLog(paths: paths).entries()
        XCTAssertEqual(recorded.map(\.outcome), [.requested, .denied, .requested, .denied,
                                                  .requested, .changed, .requested, .unchanged, .requested, .denied, .requested, .changed])
        XCTAssertEqual(recorded.map(\.tool), ["read_log", "read_log", "stop_service", "stop_service"] + Array(repeating: "add_my_service", count: 6) + ["remove_my_service", "remove_my_service"])
        XCTAssertEqual(recorded.first?.client, "integration")
    }
}

/// Codex review r2 #1: the local collector client connects without blocking and every wait is bounded by its timeout.
final class LocalConnectTests: XCTestCase {
    func testLocalConnectRefusedOrSilentCollectorEndsWithinTimeout() throws {
        let root = try makePrivateRoot(); defer { cleanup(root) }
        let paths = CollectorPaths(root: root)
        XCTAssertEqual(mkdir(paths.runtimeDirectory.path, 0o700), 0)
        var address = try UnixSocket.address(paths.socket.path)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listener) }
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(listener, 1), 0)
        // A collector that accepts nothing and never answers: hello ends at the timeout.
        var started = Date()
        let client = try LocalCollectorClient(paths: paths, timeout: 0.3)
        XCTAssertThrowsError(try client.hello())
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        client.close()
        // Its backlog full: connect fails at once instead of waiting.
        var extra: [LocalCollectorClient] = []
        started = Date()
        var refused = false
        for _ in 0..<64 {
            do { extra.append(try LocalCollectorClient(paths: paths, timeout: 0.3)) } catch { refused = true; break }
        }
        XCTAssertTrue(refused, "a full backlog is refused")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        extra.forEach { $0.close() }
    }
}

/// Reads newline-delimited messages with a timeout on a background thread.
final class LineReader: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSCondition()
    private var buffer = Data()
    private var closed = false
    init(_ handle: FileHandle) {
        self.handle = handle
        Thread.detachNewThread { [self] in
            while true {
                let data = handle.availableData
                lock.lock()
                if data.isEmpty { closed = true } else { buffer.append(data) }
                lock.broadcast(); lock.unlock()
                if data.isEmpty { return }
            }
        }
    }
    func next(timeout: TimeInterval) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock(); defer { lock.unlock() }
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                return Data(line)
            }
            if closed || !lock.wait(until: deadline) { return nil }
        }
    }
}
