import XCTest
import Darwin
@testable import LaunchBoardCore

final class ListeningPortsTests: XCTestCase {
    func testObservesOwnEphemeralLoopbackListener() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, 0); XCTAssertEqual(listen(fd, 1), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        XCTAssertEqual(result, 0)
        let ports = try XCTUnwrap(ListeningPorts.observe())
        XCTAssertTrue(ports[Int(getpid())]?.contains(TCPListener(address: "127.0.0.1", port: Int(UInt16(bigEndian: address.sin_port)))) == true)
    }
    func testIPv4IPv6DeduplicationAndPIDIsolation() throws {
        let result = try XCTUnwrap(ListeningPorts.parse("p42\nf7\nn127.0.0.1:8080\nf8\nn[::1]:8080\nn127.0.0.1:8080\np43\nn*:5432\n"))
        XCTAssertEqual(result[42]?.count, 2)
        XCTAssertEqual(result[43], [TCPListener(address: "*", port: 5432)])
        XCTAssertNil(result[44])
    }
    func testWarningsMalformedPortsAndConnectionsAreNotEmptySuccess() {
        for text in ["lsof: permission denied\n", "p42\nn127.0.0.1:abc", "p42\nn*:70000", "n*:80", "p42\nn127.0.0.1:1->127.0.0.1:2"] {
            XCTAssertNil(ListeningPorts.parse(text))
        }
        XCTAssertEqual(ListeningPorts.parse(""), [:])
    }
    func testUnknownEmptyAndStoppedRemainDistinct() {
        let service = Service(label: "test", domain: "gui/501", runtime: RuntimeEntry(pid: 42, exit: 0))
        XCTAssertNil(ListeningPorts.attaching(nil, to: [service])[0].tcpListeners)
        XCTAssertEqual(ListeningPorts.attaching([:], to: [service])[0].tcpListeners, [])
        let stopped = Service(label: "stopped", domain: "gui/501")
        XCTAssertNil(ListeningPorts.attaching([:], to: [stopped])[0].tcpListeners)
    }
    func testOldSnapshotDecodesUnknownAndNewSnapshotRoundTrips() throws {
        let original = ServiceSnapshot(domain: "gui/501", label: "test", state: .running, observed: true, pid: 42,
                                       lastExitStatus: 0, scheduled: false, hasDefinition: true, metrics: nil,
                                       tcpListeners: [TCPListener(address: "[::1]", port: 8080)])
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ServiceSnapshot.self, from: data)
        XCTAssertEqual(Service(snapshot: decoded).tcpListeners, original.tcpListeners)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "tcpListeners")
        XCTAssertNil(try JSONDecoder().decode(ServiceSnapshot.self, from: JSONSerialization.data(withJSONObject: old)).tcpListeners)
    }
    func testWireValidationRejectsInvalidListeners() throws {
        func snapshot(_ listeners: [TCPListener]?, pid: Int? = 42) -> MonitorSnapshot {
            MonitorSnapshot(serverID: ServerID(UUID()), collectorSessionID: CollectorSessionID(), sequence: 1,
                            observedAt: Date(), generatedAt: Date(),
                            collection: CollectionStatus(state: .ok, lastAttemptAt: nil, lastSuccessAt: nil, consecutiveFailures: 0, lastError: nil),
                            store: StoreStatus(available: true, lastError: nil, lastWriteAt: nil, rawRetentionSeconds: 1,
                                               aggregateRetentionSeconds: 1, maxRawRows: 1, maxAggregateRows: 1),
                            services: [ServiceSnapshot(domain: "gui/501", label: "test", state: .running, observed: true,
                                                       pid: pid, lastExitStatus: 0, scheduled: false, hasDefinition: true,
                                                       metrics: nil, tcpListeners: listeners)], definitionWarnings: 0, emptyDefinitions: 0)
        }
        XCTAssertNoThrow(try MonitorValidation.check(snapshot(nil))) // older collectors
        XCTAssertNoThrow(try MonitorValidation.check(snapshot([])))
        XCTAssertNoThrow(try MonitorValidation.check(snapshot([TCPListener(address: "[::1]", port: 8080)])))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot([TCPListener(address: "*", port: 0)])))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot([TCPListener(address: "bad\naddress", port: 80)])))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot([TCPListener(address: "*", port: 80)], pid: nil)))
        XCTAssertThrowsError(try MonitorValidation.check(snapshot(Array(repeating: TCPListener(address: "*", port: 80), count: 1_025))))
    }
}
