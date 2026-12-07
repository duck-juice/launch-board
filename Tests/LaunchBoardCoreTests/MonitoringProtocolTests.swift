import XCTest
import Darwin
@testable import LaunchBoardCore

final class MonitoringProtocolTests: XCTestCase {
    func parse(_ text: String) -> Result<MonitorProtocol.Parsed, MonitorResponse> { MonitorProtocol.parse(Data(text.utf8)) }
    func code(_ text: String) -> MonitorErrorCode? {
        if case let .failure(response) = parse(text) { return response.error?.code }
        return nil
    }

    func testReadMethodsParse() throws {
        XCTAssertEqual(try parse(#"{"v":1,"id":"a","method":"hello"}"#).get(), MonitorProtocol.Parsed(id: "a", method: .hello, client: nil))
        XCTAssertEqual(try parse(#"{"v":1,"id":"b","method":"snapshot","client":"t"}"#).get().method, .snapshot)
        let history = try parse(#"{"v":1,"id":"c","method":"history","history":{"domain":"gui/501","label":"x","since":"2026-10-15T00:00:00.000Z","resolution":"raw"}}"#).get()
        guard case let .history(query) = history.method else { return XCTFail("not history") }
        XCTAssertEqual(query.maxPoints, HistoryQuery.defaultMaxPoints)
    }

    func testWriteAndUnknownOperationsAreDenied() {
        for method in ["start", "stop", "restart", "kickstart", "bootout", "bootstrap", "exec", "kill", "logs", "environment", "Stop", "control"] {
            XCTAssertEqual(code(#"{"v":1,"id":"x","method":"\#(method)"}"#), .readOnly, method)
        }
        XCTAssertEqual(code(#"{"v":1,"id":"x","method":"madeUp"}"#), .unknownMethod)
        if case let .failure(response) = parse(#"{"v":1,"id":"keep","method":"stop","label":"x"}"#) { XCTAssertEqual(response.id, "keep") } else { XCTFail() }
    }

    func testMalformedVersionAndBounds() {
        XCTAssertEqual(code("not json"), .invalidRequest)
        XCTAssertEqual(code(#"{"v":1,"method":"hello"}"#), .invalidRequest)
        XCTAssertEqual(code(#"{"v":1,"id":"","method":"hello"}"#), .invalidRequest)
        XCTAssertEqual(code(#"{"v":2,"id":"x","method":"hello"}"#), .versionMismatch)
        XCTAssertEqual(code(#"{"v":0,"id":"x","method":"hello"}"#), .versionMismatch)
        XCTAssertEqual(code(#"{"v":1,"id":"x","method":"history"}"#), .invalidRequest)
        XCTAssertEqual(code(#"{"v":1,"id":"x","method":"history","history":{"domain":"gui/501","label":"","since":"2026-10-15T00:00:00Z","resolution":"raw"}}"#), .invalidRequest)
        XCTAssertEqual(code(#"{"v":1,"id":"x","method":"history","history":{"domain":"gui/501","label":"a","since":"2026-10-15T00:00:00Z","until":"2026-10-14T00:00:00Z","resolution":"raw"}}"#), .invalidRequest)
        XCTAssertEqual(code(#"{"v":1,"id":"x","method":"history","history":{"domain":"gui/501","label":"a","since":"2026-10-15T00:00:00Z","resolution":"raw","maxPoints":0}}"#), .invalidRequest)
        XCTAssertEqual(code(#"{"v":1,"id":"x","method":"history","history":{"domain":"gui/501","label":"a","since":"2026-10-15T00:00:00Z","resolution":"weekly"}}"#), .invalidRequest)
        if case let .success(parsed) = parse(#"{"v":1,"id":"x","method":"history","history":{"domain":"gui/501","label":"a","since":"2026-10-15T00:00:00Z","resolution":"raw","maxPoints":99999999}}"#),
           case let .history(query) = parsed.method { XCTAssertEqual(query.maxPoints, HistoryQuery.maxPointsLimit) } else { XCTFail() }
        let big = #"{"v":1,"id":"x","method":"hello","client":""# + String(repeating: "a", count: MonitorProtocol.maxRequestBytes) + #""}"#
        XCTAssertEqual(code(big), .tooLarge)
    }

    func testResponsesAreSingleLines() throws {
        let response = MonitorResponse.failure(id: "x", .invalidRequest, "줄\n바꿈")
        let line = try MonitorJSON.line(response)
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1)
        XCTAssertEqual(line.last, 0x0A)
        XCTAssertEqual(try MonitorJSON.decoder().decode(MonitorResponse.self, from: line.dropLast()), response)
    }

    func pipePair() -> (read: Int32, write: Int32) {
        var fds: [Int32] = [0, 0]; pipe(&fds)
        _ = fcntl(fds[1], F_SETNOSIGPIPE, 1)
        return (fds[0], fds[1])
    }

    func testFrameChannelReassemblesPartialFramesAndSplitsBatches() throws {
        let (r, w) = pipePair(); defer { close(r) }
        let channel = FrameChannel(readFD: r, writeFD: -1)
        DispatchQueue.global().async {
            write(w, "{\"a\":", 5); usleep(30_000)
            write(w, "1}\n{\"b\":2}\n", 11)
            close(w)
        }
        XCTAssertEqual(try channel.readFrame(maxBytes: 100, idle: 2, deadline: 2), Data("{\"a\":1}".utf8))
        XCTAssertEqual(try channel.readFrame(maxBytes: 100, idle: 2, deadline: 2), Data("{\"b\":2}".utf8))
        XCTAssertNil(try channel.readFrame(maxBytes: 100, idle: 2, deadline: 2))
    }

    func testFrameChannelDeadlineSizeAndTruncation() {
        do {
            let (r, w) = pipePair(); defer { close(r); close(w) }
            write(w, "{\"partial\"", 10)
            let started = Date()
            XCTAssertThrowsError(try FrameChannel(readFD: r, writeFD: -1).readFrame(maxBytes: 100, idle: nil, deadline: 0.2)) { XCTAssertEqual($0 as? FrameError, .timeout) }
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        }
        do {
            let (r, w) = pipePair(); defer { close(r); close(w) }
            XCTAssertThrowsError(try FrameChannel(readFD: r, writeFD: -1).readFrame(maxBytes: 100, idle: 0.1, deadline: 5)) { XCTAssertEqual($0 as? FrameError, .timeout) }
        }
        do {
            let (r, w) = pipePair(); defer { close(r); close(w) }
            let bytes = [UInt8](repeating: 0x61, count: 200)
            write(w, bytes, bytes.count)
            XCTAssertThrowsError(try FrameChannel(readFD: r, writeFD: -1).readFrame(maxBytes: 100, idle: 1, deadline: 1)) { XCTAssertEqual($0 as? FrameError, .tooLarge) }
        }
        do {
            let (r, w) = pipePair(); defer { close(r) }
            write(w, "abc", 3); close(w)
            XCTAssertThrowsError(try FrameChannel(readFD: r, writeFD: -1).readFrame(maxBytes: 100, idle: 1, deadline: 1)) { XCTAssertEqual($0 as? FrameError, .incomplete) }
        }
        do {
            // Writing to a closed reader is an error, not a SIGPIPE crash.
            let (r, w) = pipePair(); close(r); defer { close(w) }
            XCTAssertThrowsError(try FrameChannel(readFD: -1, writeFD: w).writeFrame(Data("x\n".utf8), deadline: 1))
        }
    }

    func testSSHArgumentsAreStrictAndQuoted() throws {
        let config = SSHTransportConfig(host: "mac-mini.tailnet", user: "dev", port: 2222, remoteCommand: ["/Applications/Launch Board.app/Contents/Helpers/launchboard", "bridge"])
        let arguments = try config.sshArguments()
        for option in ["BatchMode=yes", "StrictHostKeyChecking=yes", "ForwardAgent=no", "ClearAllForwardings=yes", "PermitLocalCommand=no", "RequestTTY=no"] {
            XCTAssertTrue(arguments.contains(option), option)
        }
        XCTAssertEqual(Array(arguments.suffix(3)), ["--", "mac-mini.tailnet", SSHTransportConfig.standardAppBridgeCommand.map(SSHTransportConfig.shellQuote).joined(separator: " ")])
        XCTAssertTrue(arguments.contains("-l") && arguments.contains("dev") && arguments.contains("2222"))
        XCTAssertEqual(SSHTransportConfig.shellQuote("it's"), "'it'\\''s'")
        for host in ["-oProxyCommand=evil", "a b", "host;rm", "", "user@host", "h\nx"] {
            XCTAssertThrowsError(try SSHTransportConfig(host: host).sshArguments(), host)
        }
        XCTAssertThrowsError(try SSHTransportConfig(host: "h", user: "-x").sshArguments())
        XCTAssertThrowsError(try SSHTransportConfig(host: "h", port: 0).sshArguments())
        XCTAssertThrowsError(try SSHTransportConfig(host: "h", identityFile: "relative/key").sshArguments())
        XCTAssertThrowsError(try SSHTransportConfig(host: "h", remoteCommand: []).sshArguments())
        XCTAssertThrowsError(try SSHTransportConfig(host: "h", remoteCommand: ["a\nb"]).sshArguments())
    }

    func testFixedLocationResolverPrecedenceAndFailures() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-resolver-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let system = root.appendingPathComponent("Applications/Launch Board.app")
        let user = root.appendingPathComponent("User Applications/Launch Board.app")
        func helper(_ app: URL, text: String) throws {
            let path = app.appendingPathComponent("Contents/Helpers/launchboard")
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\nprintf '%s\\n' \(SSHTransportConfig.shellQuote(text))\n".write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        func run() throws -> (Int32, String, String) {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", SSHTransportConfig.standardAppBridgeScript(systemApp: system.path, userAppExpression: SSHTransportConfig.shellQuote(user.path))]
            let out = Pipe(), err = Pipe(); process.standardOutput = out; process.standardError = err
            try process.run(); process.waitUntilExit()
            return (process.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        try helper(user, text: "user")
        XCTAssertEqual(try run().1.trimmingCharacters(in: .whitespacesAndNewlines), "user")
        try helper(system, text: "system")
        XCTAssertEqual(try run().1.trimmingCharacters(in: .whitespacesAndNewlines), "system")
        let systemHelper = system.appendingPathComponent("Contents/Helpers/launchboard")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: systemHelper.path)
        let denied = try run(); XCTAssertEqual(denied.0, 126); XCTAssertTrue(denied.2.contains("LB_HELPER_UNEXECUTABLE"))
        XCTAssertTrue(SSHFailureGuidance.describe(denied.2).contains("실행할 수 없습니다"))
        try FileManager.default.removeItem(at: systemHelper)
        let missing = try run(); XCTAssertEqual(missing.0, 127); XCTAssertTrue(missing.2.contains("LB_HELPER_UNLOCATED"))
        try FileManager.default.removeItem(at: system); try FileManager.default.removeItem(at: user)
        XCTAssertTrue(try run().2.contains("LB_APP_UNLOCATED"))
    }

    func testDescriptorCodableAndPinCopy() throws {
        let descriptor = ServerDescriptor(name: "mini", transport: .ssh(SSHTransportConfig(host: "mini")))
        let decoded = try JSONDecoder().decode(ServerDescriptor.self, from: JSONEncoder().encode(descriptor))
        XCTAssertEqual(decoded, descriptor)
        let hello = MonitorHello(server: testIdentity(), collector: testSession())
        let pinned = descriptor.pinned(to: hello)
        XCTAssertEqual(pinned.pinnedServerID, hello.server.serverID)
        XCTAssertEqual(pinned.pinnedUserName, "fixture"); XCTAssertEqual(pinned.pinnedUID, 501); XCTAssertEqual(pinned.pinnedDomain, "gui/501")
    }

    func testConnectionVerificationRejectsMismatches() {
        let hello = MonitorHello(server: testIdentity(), collector: testSession())
        let open = ServerDescriptor(name: "x", transport: .local)
        XCTAssertNoThrow(try MonitorConnection.verify(hello, descriptor: open))
        XCTAssertNoThrow(try MonitorConnection.verify(hello, descriptor: open.pinned(to: hello)))
        var other = open; other.pinnedServerID = ServerID(UUID())
        XCTAssertThrowsError(try MonitorConnection.verify(hello, descriptor: other)) { XCTAssertEqual(($0 as? MonitorClientError)?.kind, .identityMismatch) }
        var account = open.pinned(to: hello); account.pinnedUserName = "someone-else"
        XCTAssertThrowsError(try MonitorConnection.verify(hello, descriptor: account)) { XCTAssertEqual(($0 as? MonitorClientError)?.kind, .identityMismatch) }
        var domain = open.pinned(to: hello); domain.pinnedDomain = "gui/502"
        XCTAssertThrowsError(try MonitorConnection.verify(hello, descriptor: domain))
        let future = MonitorHello(protocolVersion: 3, minimumProtocolVersion: 2, server: testIdentity(), collector: testSession())
        XCTAssertThrowsError(try MonitorConnection.verify(future, descriptor: open)) { XCTAssertEqual(($0 as? MonitorClientError)?.kind, .versionMismatch) }
        let writable = MonitorHello(server: testIdentity(), collector: testSession(), readOnly: false)
        XCTAssertThrowsError(try MonitorConnection.verify(writable, descriptor: open))
        let noHistory = MonitorHello(server: testIdentity(), collector: testSession(), capabilities: ["snapshot"])
        XCTAssertThrowsError(try MonitorConnection.verify(noHistory, descriptor: open))
    }

    func testValidationRejectsOutOfRangeWireValues() throws {
        func snapshot(cpu: Double?, quality: CPUSampleQuality = .valid, pid: Int32 = 5) -> MonitorSnapshot {
            let metrics = ServiceMetrics(pid: pid, processStart: nil, sampledAt: Date(), cpuPercent: cpu, cpuQuality: quality, intervalSeconds: 10, rssBytes: 1,
                                         cpuAverage1m: nil, cpuMax1m: nil, cpuCoverage1mSeconds: 0)
            return MonitorSnapshot(serverID: ServerID(UUID()), collectorSessionID: CollectorSessionID(), sequence: 1, observedAt: nil, generatedAt: Date(),
                                   collection: CollectionStatus(state: .ok, lastAttemptAt: nil, lastSuccessAt: nil, consecutiveFailures: 0, lastError: nil),
                                   store: StoreStatus(available: true, lastError: nil, lastWriteAt: nil, rawRetentionSeconds: 1, aggregateRetentionSeconds: 1, maxRawRows: 1, maxAggregateRows: 1),
                                   services: [ServiceSnapshot(domain: "gui/501", label: "a", state: .running, observed: true, pid: Int(pid), lastExitStatus: 0, scheduled: false, hasDefinition: true, metrics: metrics)],
                                   definitionWarnings: 0, emptyDefinitions: 0)
        }
        XCTAssertNoThrow(try MonitorValidation.check(snapshot(cpu: 350)))
        XCTAssertNoThrow(try MonitorValidation.check(snapshot(cpu: nil, quality: .gap)))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(cpu: -1)))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(cpu: 1e300)))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(cpu: .infinity)))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(cpu: 5, quality: .gap)))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(cpu: 5, pid: 0)))
        // A huge JSON number decodes to a finite but absurd Double and is rejected before display.
        let json = String(decoding: try MonitorJSON.encoder().encode(snapshot(cpu: 1)), as: UTF8.self).replacingOccurrences(of: "\"cpuPercent\":1", with: "\"cpuPercent\":1e308")
        XCTAssertThrowsError(try MonitorValidation.check(try MonitorJSON.decoder().decode(MonitorSnapshot.self, from: Data(json.utf8))))
    }
}
