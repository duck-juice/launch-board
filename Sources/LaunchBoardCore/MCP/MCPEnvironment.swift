import Foundation
import Darwin

/// This Mac's definition files, logs and launchctl, behind a protocol so tests use a fake and never touch real services.
public protocol MCPLocalHost: Sendable {
    var home: URL { get }
    var uid: UInt32 { get }
    func definition(domain: String, label: String) -> LocalDefinitionLookup
    /// A fresh direct observation (the app's local scan), used before and after control.
    func load() throws -> Snapshot
    func control(_ action: ServiceAction, _ service: Service) throws
    func logTail(_ path: String, maxBytes: Int) throws -> String
    func signature(_ path: String) -> CodeSignature
    func pause(_ seconds: TimeInterval)
}

/// The real host: the same scan, policy, launchctl calls and log reader as the app.
public struct SystemMCPLocalHost: MCPLocalHost {
    public let home: URL
    public let uid: UInt32
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, uid: UInt32 = getuid()) { self.home = home.standardizedFileURL; self.uid = uid }
    public func definition(domain: String, label: String) -> LocalDefinitionLookup {
        LocalDefinitions.find(domain: domain, label: label, roots: ServiceLoader.standardRoots(domain: "gui/\(uid)", home: home))
    }
    public func load() throws -> Snapshot { try ServiceLoader.load() }
    public func control(_ action: ServiceAction, _ service: Service) throws { try ServiceLoader.control(action, service: service) }
    public func logTail(_ path: String, maxBytes: Int) throws -> String { try ServiceLoader.logTail(path, maxBytes: maxBytes) }
    public func signature(_ path: String) -> CodeSignature { SystemProvenanceInspector(home: home).signature(path) }
    public func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }
}

/// Everything the tools read or change, injectable for tests.
public struct MCPEnvironment: @unchecked Sendable {
    /// Configured remote servers (`servers.json`).
    public var remoteServers: () throws -> [ServerDescriptor]
    /// Opens a verified connection (identity pin, protocol, capabilities) to the local collector or a pinned SSH server.
    /// The second argument is the per-request timeout, already cut to what is left of the tool call's budget.
    public var connect: (ServerDescriptor, TimeInterval) throws -> MonitorConnection
    /// nil: collector data only, no definition files, logs or control (synthetic collector roots).
    public var local: MCPLocalHost?
    public var settings: () -> (settings: MCPSettings, problem: String?)
    /// Appends one MCP record. Throws when it cannot be written; control and log tools then stop before acting.
    public var record: (MCPAuditEntry) throws -> Void
    public var records: () -> [MCPAuditEntry]
    /// The ‘내 서비스’ file (`ServiceCollectionStore.url(root:)` of the collector data root): the one the app and the collector use. nil: the
    /// ‘내 서비스’ tools refuse.
    public var collections: ServiceCollectionStore?
    public init(remoteServers: @escaping () throws -> [ServerDescriptor], connect: @escaping (ServerDescriptor, TimeInterval) throws -> MonitorConnection, local: MCPLocalHost?,
                settings: @escaping () -> (settings: MCPSettings, problem: String?), record: @escaping (MCPAuditEntry) throws -> Void = { _ in }, records: @escaping () -> [MCPAuditEntry] = { [] },
                collections: ServiceCollectionStore? = nil) {
        self.remoteServers = remoteServers; self.connect = connect; self.local = local; self.settings = settings; self.record = record; self.records = records
        self.collections = collections
    }

    /// The real environment for `launchboard mcp`. Diagnostics go to stderr.
    public static func live(paths: CollectorPaths, collectorOnly: Bool) -> MCPEnvironment {
        let settings = MCPSettingsStore(paths: paths)
        let audit = MCPAuditLog(paths: paths)
        return MCPEnvironment(
            remoteServers: { try ServerConfigStore(url: paths.serversFile).load() },
            connect: { try MonitorConnection.open($0, paths: paths, timeout: $1) },
            local: collectorOnly ? nil : SystemMCPLocalHost(),
            settings: { settings.effective() },
            record: { entry in
                do { try audit.append(entry) }
                catch {
                    FileHandle.standardError.write(Data("launchboard mcp: 기록 실패 · \((error as? LocalizedError)?.errorDescription ?? "\(error)")\n".utf8))
                    throw error
                }
            },
            records: { (try? audit.entries()) ?? [] },
            // Also in --collector-only mode: the file lives in the given root, so a synthetic root gets its own list (D-0036).
            collections: ServiceCollectionStore(url: ServiceCollectionStore.url(root: paths.root)))
    }
}
