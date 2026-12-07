import Foundation
import Darwin
@testable import LaunchBoardCore

/// Short private temporary root (0700) so socket paths stay under the sun_path limit. Removed by `cleanup`.
func makePrivateRoot() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("lb-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
    guard mkdir(url.path, 0o700) == 0 else { throw CollectorSetupError.paths("temp root") }
    return url
}
func cleanup(_ url: URL) { try? FileManager.default.removeItem(at: url) }

/// Manually advanced clocks for deterministic engine tests.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var mono: UInt64 = 1_000_000_000_000
    private var wall = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: Double) { lock.lock(); mono += UInt64(seconds * 1e9); wall = wall.addingTimeInterval(seconds); lock.unlock() }
    var monotonic: UInt64 { lock.lock(); defer { lock.unlock() }; return mono }
    var date: Date { lock.lock(); defer { lock.unlock() }; return wall }
}

/// Scripted observer: returns the queued result for each tick, repeating the last.
final class ScriptedObserver: ServiceObserving, @unchecked Sendable {
    private let lock = NSLock()
    var results: [Result<ObservedServices, Error>]
    init(_ results: [Result<ObservedServices, Error>]) { self.results = results }
    func observe() throws -> ObservedServices {
        lock.lock(); defer { lock.unlock() }
        let next = results.count > 1 ? results.removeFirst() : results[0]
        return try next.get()
    }
}

/// Scripted sampler keyed by PID; values set by the test between ticks.
final class ScriptedSampler: ProcessSampling, @unchecked Sendable {
    private let lock = NSLock()
    var samples: [Int32: ProcessSample] = [:]
    func set(_ sample: ProcessSample?, pid: Int32) { lock.lock(); samples[pid] = sample; lock.unlock() }
    func sample(pid: Int32) -> ProcessSample? { lock.lock(); defer { lock.unlock() }; return samples[pid] }
}

func runningService(_ label: String, pid: Int) -> Service {
    Service(label: label, domain: "gui/501", path: "/synthetic/\(label).plist", runtime: RuntimeEntry(pid: pid, exit: 0), logs: ["/synthetic/\(label).log"])
}

func testIdentity(_ id: ServerID = ServerID(UUID())) -> ServerIdentity {
    ServerIdentity(serverID: id, hostName: "fixture-host", userName: "fixture", uid: 501, domain: "gui/501", launchdSession: "Aqua", osVersion: "test")
}

func testSession(interval: Double = 10) -> CollectorSessionInfo {
    CollectorSessionInfo(sessionID: CollectorSessionID(), startedAt: Date(timeIntervalSince1970: 1_800_000_000), version: "test", pid: 1, sampleIntervalSeconds: interval)
}

/// Raw socket client for framing tests (bypasses the typed client on purpose).
final class RawSocket {
    let fd: Int32
    init(path: String) throws {
        var address = try UnixSocket.address(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        UnixSocket.prepare(fd)
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard result == 0 else { Darwin.close(fd); throw MonitorClientError.transport("connect") }
    }
    func send(_ bytes: Data) { bytes.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) } }
    func send(_ text: String) { send(Data(text.utf8)) }
    func response(timeout: TimeInterval = 5) throws -> MonitorResponse? {
        guard let frame = try FrameChannel(readFD: fd, writeFD: fd).readFrame(maxBytes: MonitorProtocol.maxResponseBytes, idle: timeout, deadline: timeout) else { return nil }
        return try MonitorJSON.decoder().decode(MonitorResponse.self, from: frame)
    }
    deinit { Darwin.close(fd) }
}
