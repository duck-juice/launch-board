import Foundation
import Darwin

/// NDJSON protocol: service observation is read-only; group edits require a separate advertised capability.
public enum MonitorProtocol {
    public static let version = 1
    public static let minimumVersion = 1
    public static let capabilities = ["snapshot", "history", "groups.read", "groups.edit"]
    public static let maxRequestBytes = 65_536
    public static let maxResponseBytes = 16_777_216
    /// Once the first byte of a frame arrives, the whole frame must arrive within this time.
    public static let requestDeadline: TimeInterval = 5
    /// A connection with no new request for this long is closed.
    public static let idleTimeout: TimeInterval = 120
    public static let maxFieldLength = 1_024
    /// Control or data-exposing names that a read-only server refuses explicitly instead of reporting them as unknown.
    public static let deniedMethods: Set<String> = [
        "start", "stop", "restart", "kickstart", "bootout", "bootstrap", "control", "exec", "run", "kill", "signal", "enable", "disable",
        "load", "unload", "remove", "submit", "write", "delete", "log", "logs", "logtail", "environment", "env", "path", "definition",
        "config", "setconfig", "shutdown", "register", "unregister",
    ]

    public enum Method: Sendable, Equatable { case hello, snapshot, history(HistoryQuery), groupsRead, groupsEdit(GroupMutation) }
    public struct Parsed: Sendable, Equatable { public let id: String; public let method: Method; public let client: String? }

    /// Validates one frame. Errors carry the request id when it could be read.
    public static func parse(_ frame: Data) -> Result<Parsed, MonitorResponse> {
        guard frame.count <= maxRequestBytes else { return .failure(.failure(id: nil, .tooLarge, "요청이 \(maxRequestBytes)바이트 상한을 넘었습니다.")) }
        let request: MonitorRequest
        do { request = try MonitorJSON.decoder().decode(MonitorRequest.self, from: frame) }
        catch { return .failure(.failure(id: nil, .invalidRequest, "요청 JSON을 해석하지 못했습니다.")) }
        let id = request.id
        guard !id.isEmpty, id.utf8.count <= 128 else { return .failure(.failure(id: nil, .invalidRequest, "요청 id가 비었거나 너무 깁니다.")) }
        guard request.v >= minimumVersion, request.v <= version else { return .failure(.failure(id: id, .versionMismatch, "프로토콜 버전 \(request.v)은 지원하지 않습니다(지원 \(minimumVersion)–\(version)).")) }
        let name = request.method
        guard name.utf8.count <= 64 else { return .failure(.failure(id: id, .invalidRequest, "메서드 이름이 너무 깁니다.")) }
        switch name {
        case "hello": return .success(Parsed(id: id, method: .hello, client: request.client.map { String($0.prefix(128)) }))
        case "snapshot": return .success(Parsed(id: id, method: .snapshot, client: request.client.map { String($0.prefix(128)) }))
        case "groups.read": return .success(Parsed(id: id, method: .groupsRead, client: request.client.map { String($0.prefix(128)) }))
        case "groups.edit":
            guard let mutation = request.groupMutation, mutation.expectedRevision.utf8.count == 64,
                  mutation.expectedRevision.allSatisfy({ $0.isHexDigit }) else {
                return .failure(.failure(id: id, .invalidRequest, "그룹 편집 요청이 올바르지 않습니다."))
            }
            return .success(Parsed(id: id, method: .groupsEdit(mutation), client: request.client.map { String($0.prefix(128)) }))
        case "history":
            guard var query = request.history else { return .failure(.failure(id: id, .invalidRequest, "history 요청에 조회 조건이 없습니다.")) }
            guard !query.domain.isEmpty, !query.label.isEmpty, query.domain.utf8.count <= maxFieldLength, query.label.utf8.count <= maxFieldLength else {
                return .failure(.failure(id: id, .invalidRequest, "domain/label 값이 비었거나 너무 깁니다."))
            }
            if let until = query.until, until < query.since { return .failure(.failure(id: id, .invalidRequest, "조회 종료 시각이 시작 시각보다 앞입니다.")) }
            if let max = query.maxPoints, max <= 0 { return .failure(.failure(id: id, .invalidRequest, "maxPoints는 1 이상이어야 합니다.")) }
            query.maxPoints = min(query.maxPoints ?? HistoryQuery.defaultMaxPoints, HistoryQuery.maxPointsLimit)
            return .success(Parsed(id: id, method: .history(query), client: request.client.map { String($0.prefix(128)) }))
        default:
            if deniedMethods.contains(name.lowercased()) { return .failure(.failure(id: id, .readOnly, "읽기 전용 프로토콜입니다. '\(name)' 요청은 허용하지 않습니다.")) }
            return .failure(.failure(id: id, .unknownMethod, "알 수 없는 메서드입니다."))
        }
    }
}

public struct MonitorRequest: Codable, Sendable, Equatable {
    public var v: Int
    public var id: String
    public var method: String
    public var history: HistoryQuery?
    public var groupMutation: GroupMutation?
    public var client: String?
    public init(v: Int = MonitorProtocol.version, id: String, method: String, history: HistoryQuery? = nil, groupMutation: GroupMutation? = nil, client: String? = nil) {
        self.v = v; self.id = id; self.method = method; self.history = history; self.groupMutation = groupMutation; self.client = client
    }
}

public enum MonitorErrorCode: String, Codable, Sendable {
    case invalidRequest, unknownMethod, readOnly, tooLarge, timeout, versionMismatch, collectorUnavailable, storeUnavailable, notFound, internalError, busy, conflict
}

public struct MonitorErrorBody: Codable, Sendable, Equatable {
    public let code: MonitorErrorCode
    public let message: String
    public init(code: MonitorErrorCode, message: String) { self.code = code; self.message = message }
}

public struct MonitorResponse: Codable, Sendable, Equatable, Error {
    public var v: Int
    public var id: String?
    public var ok: Bool
    public var hello: MonitorHello?
    public var snapshot: MonitorSnapshot?
    public var history: MetricHistory?
    public var groups: GroupSnapshot?
    public var error: MonitorErrorBody?
    public init(v: Int = MonitorProtocol.version, id: String?, ok: Bool, hello: MonitorHello? = nil, snapshot: MonitorSnapshot? = nil, history: MetricHistory? = nil, groups: GroupSnapshot? = nil, error: MonitorErrorBody? = nil) {
        self.v = v; self.id = id; self.ok = ok; self.hello = hello; self.snapshot = snapshot; self.history = history; self.groups = groups; self.error = error
    }
    public static func failure(id: String?, _ code: MonitorErrorCode, _ message: String) -> MonitorResponse {
        MonitorResponse(id: id, ok: false, error: MonitorErrorBody(code: code, message: message))
    }
}

public enum MonitorJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
            if let date = try? Date.ISO8601FormatStyle().parse(text) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid date")
        }
        return decoder
    }
    /// One NDJSON line. The default encoder escapes control characters, so the body never contains a raw newline.
    public static func line<T: Encodable>(_ value: T) throws -> Data {
        var data = try encoder().encode(value)
        data.append(0x0A)
        return data
    }
}

public enum FrameError: Error, Equatable {
    case tooLarge, timeout, incomplete, closed, io(Int32)
}

/// Newline-framed reader/writer over file descriptors (socket or pipe). Bounded size, deadline per frame, tolerant of partial reads.
public final class FrameChannel: @unchecked Sendable {
    public let readFD: Int32
    public let writeFD: Int32
    private var buffer = Data()
    private var eof = false
    public init(readFD: Int32, writeFD: Int32) { self.readFD = readFD; self.writeFD = writeFD }

    /// Next frame without the newline, or nil on a clean EOF between frames.
    /// `idle` bounds the wait for the first byte (nil = no bound); `deadline` bounds the rest of the frame.
    public func readFrame(maxBytes: Int, idle: TimeInterval?, deadline: TimeInterval) throws -> Data? {
        var frameDeadline: UInt64? = buffer.isEmpty ? nil : MonotonicClock.now() &+ UInt64(deadline * 1e9)
        let idleDeadline: UInt64? = idle.map { MonotonicClock.now() &+ UInt64($0 * 1e9) }
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let frame = buffer[buffer.startIndex..<newline]
                guard frame.count <= maxBytes else { throw FrameError.tooLarge }
                buffer.removeSubrange(buffer.startIndex...newline)
                return Data(frame)
            }
            guard buffer.count <= maxBytes else { throw FrameError.tooLarge }
            if eof { if buffer.isEmpty { return nil }; throw FrameError.incomplete }
            let limit = frameDeadline ?? idleDeadline
            try waitReadable(until: limit)
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let count = read(readFD, &chunk, chunk.count)
            if count > 0 {
                if buffer.isEmpty, frameDeadline == nil { frameDeadline = MonotonicClock.now() &+ UInt64(deadline * 1e9) }
                buffer.append(contentsOf: chunk[0..<count])
            } else if count == 0 {
                eof = true
            } else if errno != EINTR && errno != EAGAIN {
                if errno == ECONNRESET { eof = true; continue }
                throw FrameError.io(errno)
            }
        }
    }

    public func writeFrame(_ line: Data, deadline: TimeInterval) throws {
        let limit = MonotonicClock.now() &+ UInt64(deadline * 1e9)
        try line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(writeFD, base + offset, raw.count - offset)
                if written > 0 { offset += written; continue }
                if written < 0, errno == EINTR { continue }
                if written < 0, errno == EAGAIN {
                    try waitWritable(until: limit); continue
                }
                if written < 0, errno == EPIPE || errno == ECONNRESET { throw FrameError.closed }
                throw FrameError.io(errno)
            }
        }
    }

    private func waitReadable(until limit: UInt64?) throws {
        while true {
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let timeout: Int32
            if let limit {
                let now = MonotonicClock.now()
                guard now < limit else { throw FrameError.timeout }
                timeout = Int32(min((limit - now) / 1_000_000 + 1, UInt64(Int32.max)))
            } else { timeout = -1 }
            let result = poll(&pfd, 1, timeout)
            if result > 0 { return }
            if result == 0 { throw FrameError.timeout }
            if errno != EINTR { throw FrameError.io(errno) }
        }
    }
    private func waitWritable(until limit: UInt64) throws {
        while true {
            let now = MonotonicClock.now()
            guard now < limit else { throw FrameError.timeout }
            var pfd = pollfd(fd: writeFD, events: Int16(POLLOUT), revents: 0)
            let result = poll(&pfd, 1, Int32(min((limit - now) / 1_000_000 + 1, UInt64(Int32.max))))
            if result > 0 { if pfd.revents & Int16(POLLHUP | POLLERR) != 0 { throw FrameError.closed }; return }
            if result == 0 { throw FrameError.timeout }
            if errno != EINTR { throw FrameError.io(errno) }
        }
    }
}
