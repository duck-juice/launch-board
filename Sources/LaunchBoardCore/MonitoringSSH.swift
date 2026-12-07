import Foundation
import Darwin

/// How to reach a remote collector: system `ssh` with existing keys/agent, strict host keys and no prompts.
public struct SSHTransportConfig: Codable, Sendable, Hashable {
    public var host: String
    public var user: String?
    public var port: Int?
    public var identityFile: String?
    public var remoteCommand: [String]
    public var connectTimeoutSeconds: Int
    public init(host: String, user: String? = nil, port: Int? = nil, identityFile: String? = nil, remoteCommand: [String] = CollectorPaths.defaultRemoteCommand, connectTimeoutSeconds: Int = 10) {
        self.host = host; self.user = user; self.port = port; self.identityFile = identityFile; self.remoteCommand = remoteCommand; self.connectTimeoutSeconds = connectTimeoutSeconds
    }

    /// Arguments for /usr/bin/ssh. Command-line `-o` values take precedence over ~/.ssh/config, so host-key checking and
    /// batch mode cannot be relaxed by config. No forwarding, no TTY, no local command.
    public func sshArguments() throws -> [String] {
        guard Self.isSafeToken(host, extra: ".-_:%"), !host.hasPrefix("-"), host.utf8.count <= 255 else { throw MonitorClientError.configuration("호스트 이름에 허용되지 않는 문자가 있습니다.") }
        var arguments = ["-T", "-x", "-a",
                         "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
                         "-o", "ConnectTimeout=\(max(1, min(connectTimeoutSeconds, 120)))", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                         "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no",
                         "-o", "RequestTTY=no", "-o", "RemoteCommand=none",
                         "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
                         "-o", "LogLevel=ERROR"]
        if let user {
            guard Self.isSafeToken(user, extra: ".-_"), !user.hasPrefix("-"), user.utf8.count <= 64 else { throw MonitorClientError.configuration("사용자 이름에 허용되지 않는 문자가 있습니다.") }
            arguments += ["-l", user]
        }
        if let port {
            guard (1...65_535).contains(port) else { throw MonitorClientError.configuration("포트 범위가 올바르지 않습니다.") }
            arguments += ["-p", String(port)]
        }
        if let identityFile {
            guard identityFile.hasPrefix("/"), !identityFile.contains(where: { $0.isNewline || $0 == "\0" }) else { throw MonitorClientError.configuration("키 파일은 절대 경로여야 합니다.") }
            arguments += ["-i", identityFile, "-o", "IdentitiesOnly=yes"]
        }
        guard !remoteCommand.isEmpty, remoteCommand.allSatisfy({ !$0.isEmpty && !$0.contains(where: { $0.isNewline || $0 == "\0" }) }) else {
            throw MonitorClientError.configuration("원격 명령이 비었거나 줄바꿈을 포함합니다.")
        }
        let command = remoteCommand == CollectorPaths.defaultRemoteCommand ? Self.standardAppBridgeCommand : remoteCommand
        return arguments + ["--", host, command.map(Self.shellQuote).joined(separator: " ")]
    }
    /// Legacy default entries use the same automatic lookup as new entries. Only two app locations are considered.
    public static let standardAppBridgeCommand = ["/bin/sh", "-c", standardAppBridgeScript()]
    static func standardAppBridgeScript(systemApp: String = "/Applications/Launch Board.app", userAppExpression: String = "\"$HOME/Applications/Launch Board.app\"") -> String {
        """
        if [ -d \(shellQuote(systemApp)) ]; then app=\(shellQuote(systemApp));
        elif [ -d \(userAppExpression) ]; then app=\(userAppExpression);
        else echo LB_APP_UNLOCATED >&2; exit 127; fi
        helper="$app/Contents/Helpers/launchboard"
        if [ ! -e "$helper" ]; then echo LB_HELPER_UNLOCATED >&2; exit 127; fi
        if [ ! -f "$helper" ] || [ ! -x "$helper" ]; then echo LB_HELPER_UNEXECUTABLE >&2; exit 126; fi
        exec "$helper" bridge
        echo LB_HELPER_UNEXECUTABLE >&2; exit 126
        """
    }
    /// ssh joins the command into one string for the remote shell; single quotes keep every argument literal.
    public static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    static func isSafeToken(_ value: String, extra: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { ($0.isASCII && (CharacterSet.alphanumerics.contains($0))) || extra.unicodeScalars.contains($0) }
    }
}

/// Bounded, sanitized tail of ssh stderr for error messages. Never mixed into protocol data.
final class StderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk); if data.count > 4_096 { data = data.suffix(4_096) }; lock.unlock() }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        let cleaned = String(decoding: data, as: UTF8.self).unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        return String(cleaned.trimmingCharacters(in: .whitespaces).suffix(300))
    }
}

public enum SSHFailureGuidance {
    public static func describe(_ stderr: String, status: Int32? = nil) -> String {
        let lower = stderr.lowercased()
        if stderr.contains("LB_HELPER_UNEXECUTABLE") { return "원격 앱의 연결 도구를 실행할 수 없습니다. 앱 파일과 실행 권한을 확인하세요." }
        if stderr.contains("LB_HELPER_UNLOCATED") { return "원격 앱 안의 연결 도구를 찾거나 접근할 수 없습니다. 앱 설치와 파일 권한을 확인하세요." }
        if stderr.contains("LB_APP_UNLOCATED") { return "원격 앱을 표준 위치에서 찾거나 접근할 수 없습니다. 응용 프로그램 또는 사용자 응용 프로그램 폴더의 Launch Board를 확인하세요." }
        if lower.contains("host key verification failed") || lower.contains("remote host identification has changed") { return "SSH 호스트 키 확인에 실패했습니다. 터미널에서 대상 호스트의 신원을 직접 확인하세요." }
        if lower.contains("permission denied (publickey") || lower.contains("permission denied (password") { return "SSH 인증에 실패했습니다. 계정과 키 또는 SSH 에이전트를 확인하세요." }
        if lower.contains("could not resolve hostname") { return "호스트 이름을 찾지 못했습니다. 호스트 또는 SSH 별칭을 확인하세요." }
        if lower.contains("connection refused") { return "SSH 연결이 거부됐습니다. 대상 Mac의 원격 로그인 상태를 확인하세요." }
        if lower.contains("operation timed out") || lower.contains("connection timed out") || lower.contains("no route to host") { return "대상 Mac에 연결할 수 없습니다. 네트워크와 호스트 주소를 확인하세요." }
        if lower.contains("permission denied") { return "원격 연결 권한이 거부됐습니다. SSH 계정과 앱 파일 권한을 확인하세요." }
        if status == 127 { return "원격 연결 도구를 찾지 못했거나 이전 버전이라 상태를 구분할 수 없습니다. 앱 설치 위치를 확인하세요." }
        if status == 126 { return "원격 연결 도구를 실행할 수 없습니다. 앱 파일과 권한을 확인하세요." }
        return "원격 응답을 받지 못했습니다. SSH 접속, 원격 앱과 수집기 상태를 확인하세요."
    }
}

/// Talks to `launchboard bridge` on the remote Mac through ssh stdio. If ssh fails it reports the failure; it never reads local data instead.
public final class SSHCollectorClient: MonitorClient, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let tail = StderrTail()
    private let rpc: FramedRPC
    private let closeLock = NSLock()
    private var closed = false

    public convenience init(config: SSHTransportConfig, timeout: TimeInterval = 10) throws {
        try self.init(executable: "/usr/bin/ssh", arguments: try config.sshArguments(), timeout: timeout)
    }
    /// Internal seam for tests: any executable speaking the bridge protocol on stdio.
    init(executable: String, arguments: [String], timeout: TimeInterval) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        let tail = self.tail
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { tail.append(chunk) }
        }
        let writeFD = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)   // a dead ssh must not kill the GUI with SIGPIPE
        let process = self.process
        rpc = FramedRPC(channel: FrameChannel(readFD: output.fileHandleForReading.fileDescriptor, writeFD: writeFD), timeout: timeout, closedReason: {
            SSHFailureGuidance.describe(tail.text, status: process.isRunning ? nil : process.terminationStatus)
        })
        do { try process.run() } catch { throw MonitorClientError.transport("ssh를 실행하지 못했습니다.") }
        try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
    }
    /// Pipe descriptors are released only here, after no call can still be using them.
    deinit {
        if process.isRunning { process.terminate() }
        errors.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close(); try? errors.fileHandleForReading.close()
    }

    public func hello() throws -> MonitorHello { try MonitorResult.unwrap(rpc.call("hello"), \.hello) }
    public func snapshot() throws -> MonitorSnapshot { try MonitorResult.unwrap(rpc.call("snapshot"), \.snapshot) }
    public func history(_ query: HistoryQuery) throws -> MetricHistory { try MonitorResult.unwrap(rpc.call("history", history: query), \.history) }
    public func groups() throws -> GroupSnapshot { try MonitorResult.unwrap(rpc.call("groups.read"), \.groups) }
    public func editGroups(_ mutation: GroupMutation) throws -> GroupSnapshot { try MonitorResult.unwrap(rpc.call("groups.edit", groupMutation: mutation), \.groups) }
    /// Safe from any thread and non-blocking: terminates ssh, whose exit closes the pipes' far ends, so a pending read sees EOF
    /// and a pending write sees EPIPE. Our descriptors are not closed here (no reuse race with a concurrent poll).
    public func close() {
        closeLock.lock(); defer { closeLock.unlock() }
        guard !closed else { return }
        closed = true
        if process.isRunning { process.terminate() }
    }
}

/// `launchboard bridge`: stdio ↔ local collector socket. Validates frames; service control remains denied,
/// writes only protocol JSON lines to stdout, and never runs launchctl or any discovery itself.
public enum MonitorBridge {
    public static func run(input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO, paths: CollectorPaths, timeout: TimeInterval = 10,
                           requestDeadline: TimeInterval = MonitorProtocol.requestDeadline) -> Int32 {
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        let reader = FrameChannel(readFD: input, writeFD: -1)
        let writer = FrameChannel(readFD: -1, writeFD: output)
        var client: LocalCollectorClient?
        defer { client?.close() }
        func emit(_ response: MonitorResponse) -> Bool {
            guard let line = try? MonitorJSON.line(response), line.count <= MonitorProtocol.maxResponseBytes else {
                return (try? writer.writeFrame(MonitorJSON.line(MonitorResponse.failure(id: response.id, .tooLarge, "응답이 크기 상한을 넘었습니다.")), deadline: timeout)) != nil
            }
            return (try? writer.writeFrame(line, deadline: timeout)) != nil
        }
        while true {
            let frame: Data?
            do { frame = try reader.readFrame(maxBytes: MonitorProtocol.maxRequestBytes, idle: nil, deadline: requestDeadline) }
            catch FrameError.tooLarge { _ = emit(.failure(id: nil, .tooLarge, "요청이 \(MonitorProtocol.maxRequestBytes)바이트 상한을 넘었습니다.")); return 2 }
            catch FrameError.timeout { _ = emit(.failure(id: nil, .timeout, "요청 수신 시간이 초과되었습니다.")); return 2 }
            catch FrameError.incomplete { _ = emit(.failure(id: nil, .invalidRequest, "줄바꿈 없이 입력이 끝났습니다.")); return 2 }
            catch { return 1 }
            guard let frame else { return 0 }
            let request: MonitorProtocol.Parsed
            switch MonitorProtocol.parse(frame) {
            case let .failure(response): guard emit(response) else { return 1 }; continue
            case let .success(parsed): request = parsed
            }
            let forward: MonitorRequest
            switch request.method {
            case .hello: forward = MonitorRequest(id: request.id, method: "hello", client: request.client)
            case .snapshot: forward = MonitorRequest(id: request.id, method: "snapshot", client: request.client)
            case let .history(query): forward = MonitorRequest(id: request.id, method: "history", history: query, client: request.client)
            case .groupsRead: forward = MonitorRequest(id: request.id, method: "groups.read", client: request.client)
            case let .groupsEdit(mutation): forward = MonitorRequest(id: request.id, method: "groups.edit", groupMutation: mutation, client: request.client)
            }
            var response: MonitorResponse
            do {
                if client == nil { client = try LocalCollectorClient(paths: paths, timeout: timeout) }
                response = try client!.send(forward)
            } catch {
                client?.close(); client = nil
                response = .failure(id: request.id, .collectorUnavailable, (error as? LocalizedError)?.errorDescription ?? "수집기에 연결할 수 없습니다.")
            }
            response.id = request.id
            guard emit(response) else { return 1 }
        }
    }
}
