import Foundation
import Darwin

/// The two MCP permissions. Both default to off; the app's settings write them and `launchboard mcp` reads them on every call,
/// so a change applies to running MCP sessions too, whether or not the app is open.
public struct MCPSettings: Codable, Equatable, Sendable {
    public var allowControl: Bool
    public var allowLogs: Bool
    public init(allowControl: Bool = false, allowLogs: Bool = false) { self.allowControl = allowControl; self.allowLogs = allowLogs }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        allowControl = try container.decodeIfPresent(Bool.self, forKey: .allowControl) ?? false
        allowLogs = try container.decodeIfPresent(Bool.self, forKey: .allowLogs) ?? false
    }
    public static let off = MCPSettings()
}

/// `mcp-settings.json` in the collector data root (next to `servers.json`). A missing file means both permissions off;
/// a file that cannot be read safely is reported and also treated as off, never as on.
public struct MCPSettingsStore: Sendable {
    public static let maxBytes = 4_096
    public let url: URL
    public init(url: URL) { self.url = url }
    public init(paths: CollectorPaths) { url = paths.root.appendingPathComponent("mcp-settings.json") }

    public func load() throws -> MCPSettings {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return .off }
            throw MonitorClientError.configuration("MCP 설정 파일을 열지 못했습니다(일반 파일이 아니거나 심볼릭 링크).")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { throw MonitorClientError.configuration("MCP 설정 파일이 현재 사용자 소유의 일반 파일이 아닙니다.") }
        // Another account able to write it could grant control; refuse a group/other-writable file.
        guard (info.st_mode & 0o022) == 0 else { throw MonitorClientError.configuration("MCP 설정 파일에 다른 사용자 쓰기 권한이 있어 무시했습니다.") }
        guard info.st_size <= Self.maxBytes else { throw MonitorClientError.configuration("MCP 설정 파일이 너무 큽니다.") }
        var buffer = [UInt8](repeating: 0, count: Self.maxBytes + 1)
        let count = read(fd, &buffer, buffer.count)
        guard count >= 0, count <= Self.maxBytes else { throw MonitorClientError.configuration("MCP 설정 파일을 읽지 못했습니다.") }
        do { return try JSONDecoder().decode(MCPSettings.self, from: Data(buffer[0..<count])) }
        catch { throw MonitorClientError.configuration("MCP 설정 파일을 해석하지 못했습니다. 설정 화면에서 다시 저장하세요.") }
    }
    /// Effective value: unreadable means off, with the reason.
    public func effective() -> (settings: MCPSettings, problem: String?) {
        do { return (try load(), nil) } catch { return (.off, (error as? LocalizedError)?.errorDescription ?? "MCP 설정을 읽지 못했습니다.") }
    }
    public func save(_ settings: MCPSettings) throws {
        let directory = url.deletingLastPathComponent()
        try SafePath.ensurePrivateDirectory(directory)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.replace(url, with: try encoder.encode(settings))
    }
}

/// One MCP action as kept in `mcp-events.jsonl`. Holds the service ID, the tool and a short result; never log text or paths.
public struct MCPAuditEntry: Codable, Equatable, Sendable {
    /// `requested` is written when a control, log or ‘내 서비스’ tool is entered, before any validation; a record that cannot be written stops
    /// the tool. `changed`/`unchanged` close a ‘내 서비스’ edit (D-0036): the list was saved, or it already was as asked and nothing was written.
    public enum Outcome: String, Codable, Sendable { case requested, denied, commandSent, commandFailed, confirmed, unconfirmed, logRead, changed, unchanged }
    /// Unique per record, so a reader can tell records apart without relying on timestamps.
    public let id: UUID?
    public let date: Date
    public let tool: String
    public let serviceID: String?
    public let outcome: Outcome
    public let text: String
    public let client: String?
    public init(id: UUID? = UUID(), date: Date = Date(), tool: String, serviceID: String?, outcome: Outcome, text: String, client: String? = nil) {
        self.id = id; self.date = date; self.tool = tool; self.serviceID = serviceID; self.outcome = outcome; self.text = String(text.prefix(400)); self.client = client.map { String($0.prefix(64)) }
    }
    /// Identity for de-duplication; a record without an id (none are written that way) falls back to its content.
    public var key: String { id?.uuidString ?? "\(date.timeIntervalSince1970)|\(tool)|\(serviceID ?? "")|\(outcome.rawValue)|\(text)" }
    /// Same vocabulary as the app's own event history.
    public var eventOutcome: EventOutcome {
        switch outcome {
        case .denied, .commandFailed: return .commandFailed
        case .commandSent: return .commandSent
        case .confirmed, .changed: return .confirmed
        case .unconfirmed: return .unconfirmed
        case .requested, .logRead, .unchanged: return .observed
        }
    }
}

/// Append-only JSON-lines record of MCP control and log access in the collector data root, read by the app into its event history.
/// Bounded: past `maxBytes` the newest half is kept. Writers and the trim share one lock file.
public struct MCPAuditLog: Sendable {
    public static let maxBytes = 262_144
    public let url: URL
    public init(url: URL) { self.url = url }
    public init(paths: CollectorPaths) { url = paths.root.appendingPathComponent("mcp-events.jsonl") }

    public func append(_ entry: MCPAuditEntry) throws {
        try SafePath.ensurePrivateDirectory(url.deletingLastPathComponent())
        var line = try MonitorJSON.encoder().encode(entry); line.append(0x0A)
        try withLock {
            let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw MonitorClientError.configuration("MCP 기록 파일을 열지 못했습니다.") }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { throw MonitorClientError.configuration("MCP 기록 파일이 일반 파일이 아닙니다.") }
            guard PrivateFile.writeAll(fd, line) else { throw MonitorClientError.configuration("MCP 기록을 쓰지 못했습니다.") }
            if info.st_size + off_t(line.count) > Self.maxBytes { try trim() }
        }
    }
    /// Entries in file order (oldest first); malformed lines are skipped.
    public func entries() throws -> [MCPAuditEntry] {
        guard let data = try PrivateFile.read(url, maxBytes: Self.maxBytes * 2) else { return [] }
        let decoder = MonitorJSON.decoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(MCPAuditEntry.self, from: Data($0)) }
    }
    /// Modification time and size, for cheap change detection; nil when the file does not exist.
    public struct Version: Equatable, Sendable { public let modified: Date; public let size: Int64 }
    public func version() -> Version? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Version(modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9), size: Int64(info.st_size))
    }
    private func trim() throws {
        guard let data = try PrivateFile.read(url, maxBytes: Self.maxBytes * 2) else { return }
        var kept = data.suffix(Self.maxBytes / 2)
        if let newline = kept.firstIndex(of: 0x0A) { kept = kept[kept.index(after: newline)...] }
        try PrivateFile.replace(url, with: Data(kept))
    }
    private func withLock<T>(_ body: () throws -> T) throws -> T {
        let lock = url.appendingPathExtension("lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MonitorClientError.configuration("MCP 기록 잠금 파일을 열지 못했습니다.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw MonitorClientError.configuration("MCP 기록 잠금을 얻지 못했습니다.") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

/// Small private-file helpers shared by the MCP settings and record files.
enum PrivateFile {
    /// nil when the file does not exist. Refuses symlinks, non-regular files and files of another owner.
    static func read(_ url: URL, maxBytes: Int) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw MonitorClientError.configuration("\(url.lastPathComponent) 파일을 열지 못했습니다.")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { throw MonitorClientError.configuration("\(url.lastPathComponent)이(가) 일반 파일이 아닙니다.") }
        // Read only the newest `maxBytes` of a larger file.
        if info.st_size > off_t(maxBytes) { lseek(fd, info.st_size - off_t(maxBytes), SEEK_SET) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count < maxBytes {
            let count = Darwin.read(fd, &buffer, min(buffer.count, maxBytes - data.count))
            if count < 0 { if errno == EINTR { continue }; throw MonitorClientError.configuration("\(url.lastPathComponent) 파일을 읽지 못했습니다.") }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }
    /// Fully written, fsynced 0600 temp file renamed over the target.
    static func replace(_ url: URL, with contents: Data) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(8)).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MonitorClientError.configuration("\(url.lastPathComponent) 임시 파일을 만들지 못했습니다.") }
        var published = false
        defer { if !published { unlink(temp.path) } }
        let written = writeAll(fd, contents)
        let synced = fchmod(fd, 0o600) == 0 && fsync(fd) == 0
        close(fd)
        guard written, synced, rename(temp.path, url.path) == 0 else { throw MonitorClientError.configuration("\(url.lastPathComponent) 파일을 쓰지 못했습니다.") }
        published = true
    }
    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { bytes -> Bool in
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}
