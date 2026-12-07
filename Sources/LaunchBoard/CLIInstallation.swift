import Foundation
import Darwin

/// User-scoped CLI link. No privileged writes and no execution of shell startup files.
/// Reads are side-effect free; only explicit settings buttons call the mutation methods.
struct CLIInstallation {
    let home: URL
    let helper: URL
    let supportedShell: Bool
    private let fm = FileManager.default
    var directory: URL { home.appendingPathComponent(".local/bin") }
    var command: URL { directory.appendingPathComponent("launchboard") }
    var profile: URL { home.appendingPathComponent(".zprofile") }
    var stateDirectory: URL { home.appendingPathComponent("Library/Application Support/LaunchBoard/CLIInstallation") }
    private var receipt: URL { stateDirectory.appendingPathComponent("link-target.txt") }
    static let pathEntry = "\n# Launch Board CLI: user command directory\nexport PATH=\"$HOME/.local/bin:$PATH\"\n"

    enum State: Equatable {
        case absent, connected, repair, conflict, unavailable
        var title: String {
            switch self {
            case .absent: "미설치"
            case .connected: "현재 앱에 연결됨"
            case .repair: "연결 복구 필요"
            case .conflict: "다른 명령과 충돌"
            case .unavailable: "앱 내부 CLI를 찾을 수 없음"
            }
        }
    }
    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, helper: URL,
         supportedShell: Bool = true) {
        self.home = home; self.helper = helper; self.supportedShell = supportedShell
    }

    private func kind(_ url: URL) throws -> mode_t? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info.st_mode & S_IFMT }
        if errno == ENOENT { return nil }
        throw Problem("파일 상태를 확인하지 못했습니다: \(url.path) (\(errno))")
    }
    private func target() throws -> String? {
        guard try kind(command) == S_IFLNK else { return nil }
        return try fm.destinationOfSymbolicLink(atPath: command.path)
    }
    private func recordedTarget() throws -> String? {
        guard let type = try kind(receipt) else { return nil }
        guard type == S_IFREG else { throw Problem("CLI 설치 기록이 일반 파일이 아닙니다.") }
        return try String(contentsOf: receipt, encoding: .utf8)
    }
    func state() throws -> State {
        guard fm.isExecutableFile(atPath: helper.path) else { return .unavailable }
        guard let type = try kind(command) else { return .absent }
        guard type == S_IFLNK, let destination = try target() else { return .conflict }
        if destination == helper.path { return .connected }
        return destination == (try recordedTarget()) ? .repair : .conflict
    }
    func canRemove() throws -> Bool {
        guard let destination = try target(), let recorded = try recordedTarget() else { return false }
        return destination == recorded
    }
    /// Status describes the managed entry, not the PATH of every already-running/custom shell.
    func terminalLinked() throws -> Bool {
        guard let type = try kind(profile) else { return false }
        guard type == S_IFREG else { throw Problem("~/.zprofile이 심볼릭 링크 또는 일반 파일이 아니어서 자동 변경할 수 없습니다.") }
        return try String(contentsOf: profile, encoding: .utf8).contains(Self.pathEntry)
    }
    private func ensureDirectory(_ url: URL) throws {
        // Refuse symlinked components below home rather than writing into another location.
        var cursor = home
        let prefix = home.path + "/"
        guard url.path.hasPrefix(prefix) else { throw Problem("사용자 폴더 밖에는 설치할 수 없습니다.") }
        for part in url.path.dropFirst(prefix.count).split(separator: "/") {
            cursor.appendPathComponent(String(part))
            if let type = try kind(cursor) {
                guard type == S_IFDIR else { throw Problem("설치 경로가 폴더가 아니거나 심볼릭 링크입니다: \(cursor.path)") }
            } else { try fm.createDirectory(at: cursor, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        }
    }
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try ensureDirectory(stateDirectory)
        let fd = Darwin.open(stateDirectory.appendingPathComponent("install.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem("CLI 설치 잠금 파일을 열 수 없습니다.") }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Problem("다른 창에서 설치 중입니다. 잠시 후 다시 시도하세요.") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
    func install() throws {
        try locked {
            try ensureDirectory(directory)
            let current = try state()
            guard current == .absent || current == .connected || current == .repair else {
                throw Problem(current == .conflict ? "기존 launchboard 명령은 덮어쓰지 않습니다. 설치 위치를 확인하세요." : "앱을 응용 프로그램 폴더에 설치한 뒤 다시 시도하세요.")
            }
            if current == .connected { return }
            if current == .repair {
                // Recheck under the shared installer lock; only this installer's recorded link is removable.
                guard try target() == recordedTarget() else { throw Problem("설치 상태가 변경됐습니다. 다시 확인하세요.") }
                try fm.removeItem(at: command)
            }
            // Save intent before creation, so an interrupted operation remains recoverable.
            try Data(helper.path.utf8).write(to: receipt, options: .atomic)
            try fm.createSymbolicLink(atPath: command.path, withDestinationPath: helper.path)
        }
    }
    /// Append only; preserve existing configuration, permissions and a private recovery copy.
    func connectTerminal() throws {
        guard supportedShell else { throw Problem("자동 연결은 기본 zsh 설정만 지원합니다. 사용자 지정 셸에서는 ~/.local/bin을 PATH에 추가하세요.") }
        try locked {
            guard try state() == .connected else { throw Problem("CLI를 먼저 설치하세요.") }
            if try terminalLinked() { return }
            let fd = Darwin.open(profile.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
            guard fd >= 0 else { throw Problem("~/.zprofile을 열 수 없습니다. 권한을 확인하세요.") }
            defer { Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size <= 1_048_576 else { throw Problem("일반 설정 파일만 변경할 수 있습니다(최대 1MB, 하드 링크 제외).") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let before = try handle.readToEnd() ?? Data()
            guard let content = String(data: before, encoding: .utf8) else { throw Problem("~/.zprofile이 UTF-8 형식이 아닙니다.") }
            if content.contains(Self.pathEntry) { return }
            let backup = stateDirectory.appendingPathComponent("zprofile-before-\(UUID().uuidString).txt")
            try before.write(to: backup, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            var current = stat()
            guard lstat(profile.path, &current) == 0, current.st_ino == info.st_ino,
                  current.st_size == info.st_size, current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
                throw Problem("터미널 설정이 다른 곳에서 변경됐습니다. 다시 시도하세요.")
            }
            try handle.write(contentsOf: Data(Self.pathEntry.utf8))
            try handle.synchronize()
        }
    }
    func uninstall() throws {
        try locked {
            guard try canRemove() else {
                throw Problem("이 앱이 설치한 링크만 제거할 수 있습니다.")
            }
            try fm.removeItem(at: command)
            // The harmless PATH entry stays: other programs can also use ~/.local/bin.
        }
    }
}
