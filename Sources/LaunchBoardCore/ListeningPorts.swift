import Foundation

/// TCP LISTEN endpoints belonging to the service's representative PID. Never an active network probe.
public struct TCPListener: Codable, Equatable, Hashable, Sendable {
    public let address: String
    public let port: Int
    public init(address: String, port: Int) { self.address = address; self.port = port }
    public var display: String { "\(address):\(port)" }
}
public enum ListeningPorts {
    /// nil means failed/unavailable; an empty result means none observed with this account's visibility.
    public static func observe() -> [Int: [TCPListener]]? {
        guard let result = try? Shell.run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"], timeout: 3) else { return nil }
        if result.code == 1 && result.output.isEmpty { return [:] }
        guard result.code == 0 else { return nil }
        return parse(result.output)
    }
    public static func parse(_ output: String) -> [Int: [TCPListener]]? {
        var pid: Int?
        var result: [Int: Set<TCPListener>] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            switch line.first {
            case "p":
                guard let value = Int(line.dropFirst()), value > 0, value <= Int(Int32.max) else { return nil }
                pid = value
            case "f": break // lsof includes the file-descriptor field on some platforms.
            case "n":
                let endpoint = line.dropFirst()
                guard let pid, !endpoint.contains("->"), let colon = endpoint.lastIndex(of: ":"),
                      let port = Int(endpoint[endpoint.index(after: colon)...]), (1...65_535).contains(port) else { return nil }
                let address = String(endpoint[..<colon])
                guard !address.isEmpty, address.count <= 128 else { return nil }
                result[pid, default: []].insert(TCPListener(address: address, port: port))
            default: return nil // Includes warnings/errors mixed into output; do not claim an empty/successful scan.
            }
        }
        return result.mapValues { $0.sorted { $0.port == $1.port ? $0.address < $1.address : $0.port < $1.port } }
    }
    public static func attaching(_ ports: [Int: [TCPListener]]?, to services: [Service]) -> [Service] {
        services.map { original in
            var item = original
            if item.observed, let pid = item.runtime?.pid, let ports { item.tcpListeners = ports[pid] ?? [] }
            else { item.tcpListeners = nil }
            return item
        }
    }
}
