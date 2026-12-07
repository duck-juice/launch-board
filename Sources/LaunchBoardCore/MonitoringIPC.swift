import Foundation
import Darwin

/// Private Unix-domain socket server. Service observation is read-only; groups.edit is separately guarded.
/// The caller must hold the single-instance lock:
/// only then is an existing same-owner socket known to be stale and safe to replace.
public final class CollectorSocketServer: @unchecked Sendable {
    public static let maxConnections = 32
    public let paths: CollectorPaths
    public var idleTimeout = MonitorProtocol.idleTimeout
    public var requestDeadline = MonitorProtocol.requestDeadline
    public var writeDeadline: TimeInterval = 10
    private let handler: @Sendable (MonitorProtocol.Parsed) -> MonitorResponse
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var bound: (dev: dev_t, ino: ino_t)?
    private var connections = Set<Int32>()
    private var stopping = false
    private let acceptDone = DispatchSemaphore(value: 0)
    private var accepting = false

    public init(paths: CollectorPaths, handler: @escaping @Sendable (MonitorProtocol.Parsed) -> MonitorResponse) {
        self.paths = paths; self.handler = handler
    }
    public var activeConnections: Int { lock.lock(); defer { lock.unlock() }; return connections.count }

    public func start(holding _: SingleInstanceLock) throws {
        try SafePath.ensurePrivateDirectory(paths.runtimeDirectory)
        let path = paths.socket.path
        switch SafePath.inspectSocket(paths.socket) {
        case .missing: break
        case .ownedSocket:
            // We hold the lock, so no live collector owns it. Remove only this exact same-owner socket.
            guard unlink(path) == 0 || errno == ENOENT else { throw CollectorSetupError.socket("오래된 소켓을 정리하지 못했습니다.") }
        case let .other(reason): throw CollectorSetupError.unsafePath("소켓 경로에 예상하지 못한 항목이 있어 사용하지 않습니다(\(reason)). 직접 확인하세요.")
        }
        var address = try UnixSocket.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CollectorSetupError.socket("소켓을 만들지 못했습니다.") }
        UnixSocket.prepare(fd)
        let bindResult = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bindResult == 0 else { close(fd); throw CollectorSetupError.socket("소켓을 바인드하지 못했습니다(errno \(errno)).") }
        var info = stat()
        guard chmod(path, 0o600) == 0, lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { close(fd); unlink(path); throw CollectorSetupError.socket("소켓 권한을 설정하지 못했습니다.") }
        guard listen(fd, 16) == 0 else { close(fd); unlink(path); throw CollectorSetupError.socket("소켓 listen 실패.") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        lock.lock(); listenFD = fd; bound = (info.st_dev, info.st_ino); stopping = false; accepting = true; lock.unlock()
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "LaunchBoard collector socket"
        thread.start()
    }

    public func stop() {
        lock.lock()
        let wasAccepting = accepting
        stopping = true
        for fd in connections { shutdown(fd, SHUT_RDWR) }
        lock.unlock()
        if wasAccepting { acceptDone.wait() }
        lock.lock(); defer { lock.unlock() }
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        // Unlink only the socket this server bound; a replaced file is left alone.
        var info = stat()
        if let bound, lstat(paths.socket.path, &info) == 0, info.st_dev == bound.dev, info.st_ino == bound.ino { unlink(paths.socket.path) }
        bound = nil
    }

    private func acceptLoop() {
        defer { lock.lock(); accepting = false; lock.unlock(); acceptDone.signal() }
        while true {
            lock.lock(); let fd = listenFD; let done = stopping; lock.unlock()
            if done || fd < 0 { return }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let client = accept(fd, nil, nil)
            // Resource exhaustion can leave the listener readable; avoid a tight accept failure loop.
            guard client >= 0 else { usleep(100_000); continue }
            UnixSocket.prepare(client)
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
            // Same-UID peers only.
            guard UnixSocket.peerUID(client) == getuid() else { close(client); continue }
            lock.lock()
            if stopping || connections.count >= Self.maxConnections {
                lock.unlock()
                if let line = try? MonitorJSON.line(MonitorResponse.failure(id: nil, .busy, "동시 연결 상한에 도달했습니다.")) { try? FrameChannel(readFD: client, writeFD: client).writeFrame(line, deadline: 1) }
                close(client); continue
            }
            connections.insert(client)
            lock.unlock()
            let thread = Thread { [weak self] in
                self?.serve(client)
                self?.finish(client)
            }
            thread.name = "LaunchBoard collector connection"
            thread.start()
        }
    }
    private func finish(_ fd: Int32) { lock.lock(); connections.remove(fd); lock.unlock(); close(fd) }

    private func serve(_ fd: Int32) {
        let channel = FrameChannel(readFD: fd, writeFD: fd)
        while true {
            let frame: Data?
            do { frame = try channel.readFrame(maxBytes: MonitorProtocol.maxRequestBytes, idle: idleTimeout, deadline: requestDeadline) }
            catch FrameError.tooLarge { reply(.failure(id: nil, .tooLarge, "요청이 \(MonitorProtocol.maxRequestBytes)바이트 상한을 넘었습니다."), channel); return }
            catch FrameError.timeout { reply(.failure(id: nil, .timeout, "요청 수신 시간이 초과되었습니다."), channel); return }
            catch { return }
            guard let frame else { return }
            let response: MonitorResponse
            switch MonitorProtocol.parse(frame) {
            case let .success(request): response = handler(request)
            case let .failure(error): response = error
            }
            guard reply(response, channel) else { return }
        }
    }
    @discardableResult
    private func reply(_ response: MonitorResponse, _ channel: FrameChannel) -> Bool {
        guard var line = try? MonitorJSON.line(response) else { return false }
        if line.count > MonitorProtocol.maxResponseBytes {
            guard let fallback = try? MonitorJSON.line(MonitorResponse.failure(id: response.id, .tooLarge, "응답이 크기 상한을 넘었습니다. 조회 범위를 줄이세요.")) else { return false }
            line = fallback
        }
        do { try channel.writeFrame(line, deadline: writeDeadline); return true } catch { return false }
    }
}

enum UnixSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count <= CollectorPaths.socketPathLimit else { throw CollectorSetupError.socket("소켓 경로가 너무 깁니다(\(bytes.count)바이트).") }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }
    /// No SIGPIPE from writes to a closed peer, and no descriptor leak into child processes.
    static func prepare(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }
    static func peerUID(_ fd: Int32) -> uid_t? {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }
}

/// Request/response over one framed channel. Serialized; after a transport failure the channel is unusable.
final class FramedRPC: @unchecked Sendable {
    let channel: FrameChannel
    let timeout: TimeInterval
    private let lock = NSLock()
    private var counter = 0
    private var broken: MonitorClientError?
    private let closedReason: @Sendable () -> String
    init(channel: FrameChannel, timeout: TimeInterval, closedReason: @escaping @Sendable () -> String) {
        self.channel = channel; self.timeout = timeout; self.closedReason = closedReason
    }
    func call(_ method: String, history: HistoryQuery? = nil, groupMutation: GroupMutation? = nil) throws -> MonitorResponse {
        lock.lock(); counter += 1; let id = "r\(counter)"; lock.unlock()
        return try send(MonitorRequest(id: id, method: method, history: history, groupMutation: groupMutation, client: "launchboard/\(CollectorAgent.version)"))
    }
    func send(_ request: MonitorRequest) throws -> MonitorResponse {
        lock.lock(); defer { lock.unlock() }
        if let broken { throw broken }
        do {
            try channel.writeFrame(try MonitorJSON.line(request), deadline: timeout)
            guard let frame = try channel.readFrame(maxBytes: MonitorProtocol.maxResponseBytes, idle: timeout, deadline: timeout) else { throw FrameError.closed }
            let response: MonitorResponse
            do { response = try MonitorJSON.decoder().decode(MonitorResponse.self, from: frame) }
            catch { throw MonitorClientError.protocolViolation("응답 JSON을 해석하지 못했습니다.") }
            // A server error without id (e.g. busy/tooLarge) still belongs to this request on a serialized channel.
            guard response.id == request.id || (response.id == nil && !response.ok) else { throw MonitorClientError.protocolViolation("응답 id가 요청과 다릅니다.") }
            return response
        } catch let error as MonitorClientError {
            broken = error; throw error
        } catch let error as FrameError {
            let mapped: MonitorClientError
            switch error {
            case .timeout: mapped = .timeout
            case .tooLarge: mapped = .protocolViolation("응답이 크기 상한을 넘었습니다.")
            case .closed, .incomplete: mapped = .transport(closedReason())
            case let .io(code): mapped = .transport("입출력 오류(errno \(code)) · \(closedReason())")
            }
            broken = mapped; throw mapped
        } catch {
            let mapped = MonitorClientError.transport(closedReason()); broken = mapped; throw mapped
        }
    }
}

/// Client for the collector on this Mac. Never starts, registers or replaces the collector.
public final class LocalCollectorClient: MonitorClient, @unchecked Sendable {
    private let fd: Int32
    private let rpc: FramedRPC
    private let closeLock = NSLock()
    private var closed = false

    public init(paths: CollectorPaths, timeout: TimeInterval = 5) throws {
        switch SafePath.inspectSocket(paths.socket) {
        case .missing: throw MonitorClientError.collectorUnavailable("수집기 소켓이 없습니다. 수집기가 설치·실행 중인지 확인하세요.")
        case let .other(reason): throw MonitorClientError.collectorUnavailable("수집기 소켓을 신뢰할 수 없습니다(\(reason)).")
        case .ownedSocket: break
        }
        var address = try UnixSocket.address(paths.socket.path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MonitorClientError.transport("소켓을 만들지 못했습니다.") }
        UnixSocket.prepare(fd)
        // Non-blocking from the start: connect never waits longer than `timeout`, even if the kernel defers it.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        var code = result == 0 ? 0 : errno
        if result != 0, code == EINPROGRESS || code == EINTR {
            var pending = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pending, 1, Int32(max(0, min(timeout, 3_600)) * 1_000))
            var failure: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            if ready > 0, getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0, failure == 0 { result = 0 } else { code = ready == 0 ? ETIMEDOUT : (failure != 0 ? failure : errno) }
        }
        guard result == 0 else {
            Darwin.close(fd)
            if code == ETIMEDOUT { throw MonitorClientError.collectorUnavailable("수집기 연결 시간이 초과되었습니다.") }
            throw MonitorClientError.collectorUnavailable(code == ECONNREFUSED || code == ENOENT ? "수집기에 연결할 수 없습니다(실행 중이 아님)." : "수집기 연결 실패(errno \(code)).")
        }
        guard UnixSocket.peerUID(fd) == getuid() else { Darwin.close(fd); throw MonitorClientError.collectorUnavailable("수집기 소켓의 상대 프로세스가 현재 사용자가 아닙니다.") }
        self.fd = fd
        rpc = FramedRPC(channel: FrameChannel(readFD: fd, writeFD: fd), timeout: timeout, closedReason: { "수집기 연결이 끊어졌습니다." })
    }
    deinit { Darwin.close(fd) }

    /// Raw forwarding used by the SSH bridge; protocol errors come back as responses, transport errors throw.
    public func send(_ request: MonitorRequest) throws -> MonitorResponse { try rpc.send(request) }
    public func hello() throws -> MonitorHello { try MonitorResult.unwrap(rpc.call("hello"), \.hello) }
    public func snapshot() throws -> MonitorSnapshot { try MonitorResult.unwrap(rpc.call("snapshot"), \.snapshot) }
    public func history(_ query: HistoryQuery) throws -> MetricHistory { try MonitorResult.unwrap(rpc.call("history", history: query), \.history) }
    public func groups() throws -> GroupSnapshot { try MonitorResult.unwrap(rpc.call("groups.read"), \.groups) }
    public func editGroups(_ mutation: GroupMutation) throws -> GroupSnapshot { try MonitorResult.unwrap(rpc.call("groups.edit", groupMutation: mutation), \.groups) }
    /// Safe from any thread: shutdown wakes a blocked call (it fails with a transport error); the descriptor is freed in deinit
    /// so a concurrent poll never sees a reused number.
    public func close() {
        closeLock.lock(); defer { closeLock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
    }
}

enum MonitorResult {
    static func unwrap<T>(_ response: MonitorResponse, _ path: KeyPath<MonitorResponse, T?>) throws -> T {
        guard response.ok else { throw MonitorClientError.remote(response.error?.code ?? .internalError, response.error?.message ?? "오류 응답") }
        guard let value = response[keyPath: path] else { throw MonitorClientError.protocolViolation("응답에 결과가 없습니다.") }
        return value
    }
}
