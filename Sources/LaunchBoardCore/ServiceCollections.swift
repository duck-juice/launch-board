import Foundation
import Darwin
import CryptoKit

public struct ServiceGroup: Codable, Equatable, Identifiable {
    public var id = UUID()
    public var name: String
    public var members: Set<String> = []
    public var filter: String { "group:" + id.uuidString }
    public init(id: UUID = UUID(), name: String, members: Set<String> = []) { self.id = id; self.name = name; self.members = members }
}

public struct ServiceCollections: Codable, Equatable {
    /// 2 added `dismissed` (D-0025). A version 1 file has none and reads as an empty set, and a read never rewrites it.
    ///
    /// This file is shared: the collector of the same Mac reads and edits it for server groups, and an app or collector from before D-0025
    /// accepts only version 1. So a file is written as version 2 only when it holds a dismissed service; while `dismissed` is empty it is
    /// written as version 1 exactly as before, and the people who never use "다음에 묻지 않기" never meet the difference. Once a service
    /// is dismissed, older software refuses the file ("지원하지 않거나 …", the file is kept as it is) until it is updated.
    public static let currentVersion = 2
    public var version = ServiceCollections.currentVersion
    public var mine: Set<String> = []
    public var groups: [ServiceGroup] = []
    /// Services the person told the setup assistant not to offer again. Keyed like `mine`. Nothing else reads it: a dismissed service is
    /// still on the board and can be marked as mine like any other.
    public var dismissed: Set<String> = []
    public init(version: Int = ServiceCollections.currentVersion, mine: Set<String> = [], groups: [ServiceGroup] = [], dismissed: Set<String> = []) {
        self.version = version; self.mine = mine; self.groups = groups; self.dismissed = dismissed
    }
    private enum CodingKeys: String, CodingKey { case version, mine, groups, dismissed }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        mine = try container.decode(Set<String>.self, forKey: .mine)
        groups = try container.decode([ServiceGroup].self, forKey: .groups)
        dismissed = try container.decodeIfPresent(Set<String>.self, forKey: .dismissed) ?? []
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // The version on disk is the lowest one that can hold the content (see `currentVersion`), not the in-memory one.
        try container.encode(dismissed.isEmpty ? 1 : Self.currentVersion, forKey: .version)
        try container.encode(mine, forKey: .mine)
        try container.encode(groups, forKey: .groups)
        // Left out while empty, so a version 1 file has the keys an older app wrote and no more.
        if !dismissed.isEmpty { try container.encode(dismissed, forKey: .dismissed) }
    }
    /// Whether this app can read a file of that version: the current one and the one before it.
    public static func reads(version: Int) -> Bool { version == 1 || version == currentVersion }
    /// The own-services list and groups the demo starts with, per data set.
    public static func demoSeed(for scenario: DemoScenario) -> ServiceCollections {
        switch scenario {
        case .sample:
            let api = "local|gui/501/dev.example.atlas", database = "local|gui/501/dev.example.database", backup = "local|gui/501/dev.example.backup"
            return ServiceCollections(mine: [api, database, backup],
                                      groups: [ServiceGroup(name: "개발 환경", members: [api, database]),
                                               ServiceGroup(name: "백그라운드 작업", members: [backup])])
        case .ops:
            let omlx = "local|gui/501/dev.omlx.server", llama = "local|gui/501/dev.example.llama-server", iperf = "local|gui/501/homebrew.mxcl.iperf3"
            let gateway = "local|gui/501/ai.hermes.gateway", cron = "local|gui/501/ai.hermes.cron"
            return ServiceCollections(mine: [omlx, gateway, cron, iperf, llama],
                                      groups: [ServiceGroup(name: "LLM 서빙", members: [omlx, llama]),
                                               ServiceGroup(name: "Slack 자동화", members: [gateway, cron])])
        }
    }
    public mutating func saveGroup(id: UUID?, name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw BoardError.message("그룹 이름은 1–60자로 입력하세요.")
        }
        guard !groups.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            throw BoardError.message("같은 이름의 그룹이 있습니다.")
        }
        if let id {
            guard let i = groups.firstIndex(where: { $0.id == id }) else { throw BoardError.message("그룹이 다른 창에서 삭제됐습니다.") }
            groups[i].name = name
        } else { groups.append(ServiceGroup(name: name)) }
    }
}
/// Each edit reloads under a cross-process lock, so two installed app copies do not overwrite unrelated edits.
public struct ServiceCollectionStore {
    public let url: URL
    /// A test instrument, not part of the app: called with the new revision after a successful write, so a test can count saves. Nothing in
    /// the app sets it, and nothing may depend on it.
    ///
    /// The contract is only this: it is called once for each `change` that wrote, after the file lock was released, on the calling thread.
    /// It does **not** promise order or recency. Two saves that overlap (two threads, or two app instances sharing the file) can call their
    /// hooks in the other order, so a call may carry a revision that is no longer the latest, and the revision is not the file's current one
    /// by the time the hook runs. A hook that must know the current revision reads the file (`loadSnapshot`). It is not called for a change
    /// that was refused (revision mismatch, lock busy, an edit that threw).
    public let didSave: (@Sendable (String) -> Void)?
    public init(url: URL, didSave: (@Sendable (String) -> Void)? = nil) { self.url = url; self.didSave = didSave }
    /// The file in a collector data root. The app (standard root), the collector and `launchboard mcp` all use this one file.
    public static func url(root: URL) -> URL { root.appendingPathComponent("Collections/groups.json") }
    public static let maxBytes = 4_194_304
    /// Refusal texts a caller can tell apart (MCP maps them to error codes); the app shows them as they are.
    public static let conflictMessage = "그룹이 다른 창에서 변경됐습니다. 다시 불러온 후 시도하세요."
    public static let busyMessage = "다른 창에서 그룹을 저장 중입니다. 다시 시도하세요."
    public static func revision(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    public func loadSnapshot() throws -> (value: ServiceCollections, revision: String) {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return (ServiceCollections(), Self.revision(Data())) }
            throw BoardError.message("그룹 파일을 읽지 못했습니다.")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size >= 0, info.st_size <= Self.maxBytes else {
            throw BoardError.message("그룹 파일 형식·소유자·크기를 확인하세요.")
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw BoardError.message("그룹 파일을 안전하게 열지 못했습니다.") }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == getuid(),
              opened.st_dev == info.st_dev, opened.st_ino == info.st_ino, opened.st_size >= 0, opened.st_size <= Self.maxBytes else {
            throw BoardError.message("그룹 파일이 읽는 동안 바뀌었습니다.")
        }
        var bytes = [UInt8](repeating: 0, count: Int(opened.st_size) + 1)
        var count = 0
        let capacity = bytes.count
        while count < capacity {
            let n = bytes.withUnsafeMutableBytes { raw in read(fd, raw.baseAddress! + count, capacity - count) }
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw BoardError.message("그룹 파일을 읽지 못했습니다.") }
            if n == 0 { break }
            count += n
        }
        guard count == opened.st_size else { throw BoardError.message("그룹 파일이 읽는 동안 바뀌었습니다.") }
        let data = Data(bytes.prefix(count))
        var value = try JSONDecoder().decode(ServiceCollections.self, from: data)
        guard ServiceCollections.reads(version: value.version), Set(value.groups.map(\.id)).count == value.groups.count else {
            throw BoardError.message("지원하지 않거나 중복된 그룹 데이터입니다. 기존 파일은 보존됩니다.")
        }
        // A version 1 file is migrated in memory only (its `dismissed` is empty); the revision is still that of the bytes on disk.
        value.version = ServiceCollections.currentVersion
        return (value, Self.revision(data))
    }
    public func load() throws -> ServiceCollections { try loadSnapshot().value }
    public func change(expectedRevision: String? = nil, _ edit: (inout ServiceCollections) throws -> Void) throws -> (value: ServiceCollections, revision: String) {
        let saved = try changeLocked(expectedRevision: expectedRevision, skipUnchanged: false, edit)
        // After the lock is released (the defers of `changeLocked` have run): a callback that is slow, or that saves again, neither holds up
        // another writer nor fails on the lock this call just let go of.
        didSave?(saved.revision)
        return (saved.value, saved.revision)
    }
    /// Like `change`, but an edit that leaves the content as it was writes nothing: the file, its revision and `didSave` stay untouched.
    /// (A rewrite of equal content is not a no-op: `Set` encodes in a per-process order, so the bytes and the revision would change.)
    public func changeIfNeeded(expectedRevision: String? = nil, _ edit: (inout ServiceCollections) throws -> Void) throws -> (value: ServiceCollections, revision: String, written: Bool) {
        let saved = try changeLocked(expectedRevision: expectedRevision, skipUnchanged: true, edit)
        if saved.written { didSave?(saved.revision) }
        return saved
    }

    private func changeLocked(expectedRevision: String?, skipUnchanged: Bool, _ edit: (inout ServiceCollections) throws -> Void) throws -> (value: ServiceCollections, revision: String, written: Bool) {
        try SafePath.ensurePrivateDirectory(url.deletingLastPathComponent())
        let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw BoardError.message("그룹 저장 잠금을 열지 못했습니다.") }
        defer { close(fd) }
        var lockInfo = stat()
        guard fstat(fd, &lockInfo) == 0, lockInfo.st_mode & S_IFMT == S_IFREG, lockInfo.st_uid == getuid() else {
            throw BoardError.message("그룹 잠금 파일의 형식·소유자를 확인하세요.")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw BoardError.message(Self.busyMessage) }
        defer { flock(fd, LOCK_UN) }
        let snapshot = try loadSnapshot()
        if let expectedRevision, expectedRevision != snapshot.revision { throw BoardError.message(Self.conflictMessage) }
        var value = snapshot.value
        try edit(&value)
        if skipUnchanged, value == snapshot.value { return (value, snapshot.revision, false) }
        let data = try JSONEncoder().encode(value)
        guard data.count <= Self.maxBytes else { throw BoardError.message("그룹 데이터가 저장 한도를 넘었습니다.") }
        try data.write(to: url, options: .atomic)
        return (value, Self.revision(data), true)
    }
}
