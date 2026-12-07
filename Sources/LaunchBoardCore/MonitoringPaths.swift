import Foundation
import Darwin

/// Per-user locations shared by the collector, the CLI/bridge and the GUI. Home comes from the account database, not $HOME,
/// so a GUI LaunchAgent and an SSH session of the same user agree on the socket.
public struct CollectorPaths: Sendable, Equatable {
    public static let socketPathLimit = 103   // sockaddr_un.sun_path is 104 bytes including the terminator
    public static let defaultRemoteCommand = ["/Applications/Launch Board.app/Contents/Helpers/launchboard", "bridge"]
    public let root: URL
    public let runtimeDirectory: URL
    public var socket: URL { runtimeDirectory.appendingPathComponent("collector.sock") }
    public var lock: URL { runtimeDirectory.appendingPathComponent("collector.lock") }
    public var database: URL { root.appendingPathComponent("metrics.sqlite") }
    public var serverIDFile: URL { root.appendingPathComponent("server-id") }
    public var serversFile: URL { root.appendingPathComponent("servers.json") }
    /// `runtimeDirectory` defaults to `root/run`. When that socket path would not fit, the per-user Darwin temp directory is used with a
    /// name derived from the root path, so different roots never share a socket and GUI/SSH sessions of one user agree.
    public init(root: URL, runtimeDirectory: URL? = nil) {
        self.root = root
        let preferred = runtimeDirectory ?? root.appendingPathComponent("run")
        if runtimeDirectory == nil, preferred.appendingPathComponent("collector.sock").path.utf8.count > Self.socketPathLimit, let temp = Self.userTemporaryDirectory() {
            self.runtimeDirectory = temp.appendingPathComponent("LaunchBoard-" + Self.stableHash(root.standardizedFileURL.path))
        } else {
            self.runtimeDirectory = preferred
        }
    }
    /// FNV-1a 64-bit, hex. Deterministic across processes (unlike Hasher).
    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return String(hash, radix: 16)
    }
    public static func standard() throws -> CollectorPaths {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { throw CollectorSetupError.paths("사용자 홈 디렉토리를 확인하지 못했습니다.") }
        let home = URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        return CollectorPaths(root: home.appendingPathComponent("Library/Application Support/LaunchBoard", isDirectory: true))
    }
    /// Darwin per-user temp directory (same for GUI and SSH sessions of one user).
    static func userTemporaryDirectory() -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), isDirectory: true)
    }
}

public enum CollectorSetupError: LocalizedError, Equatable {
    case paths(String), unsafePath(String), alreadyRunning, serverID(String), socket(String)
    public var errorDescription: String? {
        switch self {
        case let .paths(text), let .unsafePath(text), let .serverID(text), let .socket(text): return text
        case .alreadyRunning: return "다른 수집기가 이미 실행 중입니다. 수집 루프와 저장소 writer는 하나만 허용합니다."
        }
    }
}

/// Filesystem checks used before trusting a directory, socket or lock. Never follows symlinks and never deletes what it did not create.
public enum SafePath {
    /// Creates `url` (0700) when missing; refuses a symlink, a non-directory, another owner, or group/other access.
    /// Missing parents are created one level at a time only below an ancestor chain that passes `checkTrustedAncestors`.
    public static func ensurePrivateDirectory(_ url: URL, uid: uid_t = getuid()) throws {
        try checkTrustedAncestors(of: url, uid: uid)
        if mkdir(url.path, 0o700) != 0, errno != EEXIST {
            guard errno == ENOENT else { throw CollectorSetupError.unsafePath("디렉토리를 만들지 못했습니다: \(url.lastPathComponent)") }
            var missing: [URL] = []
            var cursor = url
            while cursor.path != "/" {
                var info = stat()
                if lstat(cursor.path, &info) == 0 { break }
                missing.insert(cursor, at: 0)
                cursor = cursor.deletingLastPathComponent()
            }
            for directory in missing where mkdir(directory.path, 0o700) != 0 && errno != EEXIST {
                throw CollectorSetupError.unsafePath("디렉토리를 만들지 못했습니다: \(directory.lastPathComponent)")
            }
            try checkTrustedAncestors(of: url, uid: uid)
        }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CollectorSetupError.unsafePath("디렉토리 상태를 읽지 못했습니다: \(url.lastPathComponent)") }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw CollectorSetupError.unsafePath("\(url.lastPathComponent)이(가) 디렉토리가 아니거나 심볼릭 링크입니다.") }
        guard info.st_uid == uid else { throw CollectorSetupError.unsafePath("\(url.lastPathComponent) 디렉토리 소유자가 현재 사용자가 아닙니다.") }
        guard (info.st_mode & 0o077) == 0 else { throw CollectorSetupError.unsafePath("\(url.lastPathComponent) 디렉토리에 다른 사용자 접근 권한이 있습니다. 0700으로 바꾼 뒤 다시 시도하세요.") }
    }
    /// Every existing ancestor (after resolving symlinks such as /var → /private/var) must be owned by root or `uid`,
    /// and may be writable by others only with the sticky bit (like /tmp). Otherwise another account could swap path components.
    public static func checkTrustedAncestors(of url: URL, uid: uid_t = getuid()) throws {
        var existing = url.deletingLastPathComponent()
        var info = stat()
        while existing.path != "/", lstat(existing.path, &info) != 0 { existing = existing.deletingLastPathComponent() }
        guard let resolved = realpath(existing.path, nil) else { throw CollectorSetupError.unsafePath("상위 경로를 확인하지 못했습니다.") }
        defer { free(resolved) }
        var cursor = URL(fileURLWithPath: String(decoding: UnsafeRawBufferPointer(start: resolved, count: strlen(resolved)), as: UTF8.self))
        while true {
            guard lstat(cursor.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw CollectorSetupError.unsafePath("상위 경로가 디렉토리가 아닙니다: \(cursor.path)") }
            guard info.st_uid == 0 || info.st_uid == uid else { throw CollectorSetupError.unsafePath("다른 사용자 소유 상위 경로는 신뢰하지 않습니다: \(cursor.path)") }
            if (info.st_mode & 0o022) != 0, (info.st_mode & S_ISVTX) == 0 { throw CollectorSetupError.unsafePath("다른 사용자가 쓸 수 있는 상위 경로는 신뢰하지 않습니다: \(cursor.path)") }
            if cursor.path == "/" { return }
            cursor = cursor.deletingLastPathComponent()
        }
    }
    public enum Existing: Equatable { case missing, ownedSocket, other(String) }
    public static func inspectSocket(_ url: URL, uid: uid_t = getuid()) -> Existing {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT ? .missing : .other("상태 확인 실패") }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else { return .other("소켓이 아닌 파일") }
        guard info.st_uid == uid else { return .other("다른 사용자 소유 소켓") }
        return .ownedSocket
    }
}

/// Persistent server identity. Created once by the collector; a damaged file is reported, not silently replaced,
/// because a new identity would make pinned clients reject this server.
public enum ServerIDFile {
    /// Publishes a new ID atomically: a fully written, fsynced temp file is hard-linked into place (link fails if an ID already exists),
    /// so a crash never leaves an empty or partial identity file and an existing ID is never overwritten.
    public static func loadOrCreate(_ url: URL) throws -> ServerID {
        if let existing = try load(url) { return existing }
        let id = ServerID(UUID())
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(8)).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CollectorSetupError.serverID("서버 ID 임시 파일을 만들지 못했습니다.") }
        defer { unlink(temp.path) }
        let bytes = Array((id.description + "\n").utf8)
        let written = write(fd, bytes, bytes.count)
        let synced = fsync(fd) == 0
        close(fd)
        guard written == bytes.count, synced else { throw CollectorSetupError.serverID("서버 ID 파일을 쓰지 못했습니다.") }
        if link(temp.path, url.path) != 0 {
            guard errno == EEXIST, let raced = try load(url) else { throw CollectorSetupError.serverID("서버 ID 파일을 게시하지 못했습니다.") }
            return raced
        }
        let dir = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dir >= 0 { _ = fsync(dir); close(dir) }
        return id
    }
    public static func load(_ url: URL) throws -> ServerID? {
        // O_NONBLOCK: a FIFO planted at this path must not block the collector before the type check below.
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw CollectorSetupError.serverID("서버 ID 파일을 읽지 못했습니다.")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_size < 128 else { throw CollectorSetupError.serverID("서버 ID 파일 형식이 올바르지 않습니다. 파일을 확인하세요(자동 교체하지 않음).") }
        var buffer = [UInt8](repeating: 0, count: 128)
        let count = read(fd, &buffer, buffer.count)
        guard count > 0, let id = ServerID(String(decoding: buffer[0..<count], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CollectorSetupError.serverID("서버 ID 파일 형식이 올바르지 않습니다. 파일을 확인하세요(자동 교체하지 않음).")
        }
        return id
    }
}

/// Exclusive `flock` held for the collector's lifetime. Only the holder may remove a stale socket.
public final class SingleInstanceLock: @unchecked Sendable {
    private let guardLock = NSLock()
    private var fd: Int32
    public let url: URL
    public init(acquire url: URL) throws {
        self.url = url
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CollectorSetupError.unsafePath("잠금 파일을 열지 못했습니다(심볼릭 링크 거부).") }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { close(fd); throw CollectorSetupError.unsafePath("잠금 파일이 일반 파일이 아니거나 소유자가 다릅니다.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno; close(fd)
            if code == EWOULDBLOCK { throw CollectorSetupError.alreadyRunning }
            throw CollectorSetupError.unsafePath("잠금을 얻지 못했습니다.")
        }
        _ = ftruncate(fd, 0)
        let text = Array("\(getpid())\n".utf8); _ = write(fd, text, text.count)
        self.fd = fd
    }
    /// Idempotent and safe from any thread.
    public func release() {
        guardLock.lock(); defer { guardLock.unlock() }
        if fd >= 0 { flock(fd, LOCK_UN); close(fd); fd = -1 }
    }
    deinit { release() }
}
