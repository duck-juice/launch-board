import Foundation
import Darwin

public struct RuntimeEntry: Equatable, Sendable {
    public let pid: Int?
    public let exit: Int
    public init(pid: Int?, exit: Int) { self.pid = pid; self.exit = exit }
    /// `launchctl list` Status: per launchctl(1), a negative number is the negated signal that stopped the job (-15 = SIGTERM).
    /// The signal alone does not say who sent it or why, so it is never treated as an intended stop.
    public var termination: Termination {
        if exit < 0 { return .signal(-exit) }
        return exit == 0 ? .success : .exitCode(exit)
    }
}
public enum Termination: Equatable, Sendable {
    case success, exitCode(Int), signal(Int)
    public var summary: String {
        switch self {
        case .success: return "종료 코드 0"
        case let .exitCode(code): return "종료 코드 \(code)"
        case let .signal(number): return "시그널 \(number)\(Self.name(number).map { "(\($0))" } ?? "")로 종료됨 · 보낸 주체와 의도는 확인되지 않음"
        }
    }
    public static func name(_ number: Int) -> String? {
        let names: [Int32: String] = [SIGHUP: "SIGHUP", SIGINT: "SIGINT", SIGQUIT: "SIGQUIT", SIGILL: "SIGILL", SIGTRAP: "SIGTRAP", SIGABRT: "SIGABRT", SIGFPE: "SIGFPE", SIGKILL: "SIGKILL", SIGBUS: "SIGBUS", SIGSEGV: "SIGSEGV", SIGSYS: "SIGSYS", SIGPIPE: "SIGPIPE", SIGALRM: "SIGALRM", SIGTERM: "SIGTERM", SIGXCPU: "SIGXCPU", SIGXFSZ: "SIGXFSZ", SIGUSR1: "SIGUSR1", SIGUSR2: "SIGUSR2"]
        return Int32(exactly: number).flatMap { names[$0] }
    }
}
public enum LaunchParser {
    public static func parse(_ text: String) -> [String: RuntimeEntry]? {
        let lines = text.split(whereSeparator: \.isNewline)
        guard let header = lines.first, header.split(whereSeparator: \.isWhitespace).map(String.init) == ["PID", "Status", "Label"] else { return nil }
        var result: [String: RuntimeEntry] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard parts.count == 3, let exit = Int(parts[1]), parts[0] == "-" || (Int(parts[0]) ?? 0) > 0 else { return nil }
            let label = String(parts[2]); guard result[label] == nil else { return nil }
            result[label] = RuntimeEntry(pid: Int(parts[0]), exit: exit)
        }
        return result
    }
}
public enum RunState: String, Sendable { case running = "실행 중", waiting = "대기", scheduled = "예약 대기", stopped = "미등록", failed = "실패", unknown = "미확인" }
public struct Service: Identifiable, Sendable, Equatable {
    public var id: String { domain + "/" + label }
    public let label: String
    public let domain: String
    public var path: String?
    /// Path-only source category kept for the wire so collectors and apps before 0.3.3 keep their meaning.
    public var origin: ServiceOrigin
    /// Four-way source classification with its evidence (automatic; a person's override is applied by the app).
    public var provenance: ServiceProvenance
    public var runtime: RuntimeEntry?
    public var observed: Bool
    public var scheduled: Bool
    public var logs: [String]
    public var cpu: Double?
    public var memoryMB: Double?
    public var demoName: String?
    public var tcpListeners: [TCPListener]?
    public var name: String { demoName ?? label }
    public var state: RunState {
        guard observed else { return .unknown }
        guard let runtime else { return .stopped }
        if runtime.pid != nil { return .running }
        if runtime.exit != 0 { return .failed }
        return scheduled ? .scheduled : .waiting
    }
    /// State text with the last termination for failures, e.g. "실패 · 시그널 9(SIGKILL)로 종료됨 · …".
    public var stateSummary: String {
        guard state == .failed, let runtime else { return state.rawValue }
        return state.rawValue + " · " + runtime.termination.summary
    }
    public init(label: String, domain: String, path: String? = nil, runtime: RuntimeEntry? = nil, observed: Bool = true, scheduled: Bool = false, logs: [String] = [], demoName: String? = nil) {
        self.label = label; self.domain = domain; self.path = path; self.origin = ServiceOrigin.classify(path: path); self.provenance = .definitionOnly(path: path); self.runtime = runtime; self.observed = observed; self.scheduled = scheduled; self.logs = logs; self.demoName = demoName
    }
}
public enum ServiceOrigin: String, Codable, Sendable, Equatable {
    case macOS, added, unknown

    /// An unexpected value reads as unknown instead of failing the whole snapshot.
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }

    public static func classify(path: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Self {
        guard let path, (path as NSString).pathExtension == "plist" else { return .unknown }
        let parent = (path as NSString).deletingLastPathComponent
        if ["/System/Library/LaunchAgents", "/System/Library/LaunchDaemons"].contains(parent) { return .macOS }
        if ["/Library/LaunchAgents", "/Library/LaunchDaemons"].contains(parent) { return .added }
        if parent == home.appendingPathComponent("Library/LaunchAgents").standardizedFileURL.path { return .added }
        return .unknown
    }
}
public enum ServiceScope {
    /// "내 LaunchAgents": live data needs a definition under ~/Library/LaunchAgents. Demo data has no files,
    /// so the user GUI domain stands in, and system-domain demo items stay out.
    public static func isUserAgent(_ service: Service, home: URL, demo: Bool) -> Bool {
        if demo { return service.domain.hasPrefix("gui/") }
        return service.path?.hasPrefix(home.appendingPathComponent("Library/LaunchAgents").path + "/") == true
    }
}
public enum ServiceAction: String, CaseIterable, Sendable { case start = "시작", restart = "재시작", stop = "중지" }
public enum BoardError: LocalizedError { case message(String)
    public var errorDescription: String? { if case let .message(s) = self { return s }; return nil }
}
public struct CommandResult: Sendable { public let code: Int32; public let output: String }
public enum Shell {
    // No shell evaluation. Drain output concurrently so a full pipe cannot deadlock waitUntilExit.
    // The collector calls this from one long-lived Thread whose autorelease pool never drains, so a Pipe/FileHandle that only its
    // deinit would close kept one read-end fd per call (2,560 fds ≈ 3.5 h at two calls per 10 s tick). Each call therefore drains its
    // own pool and closes the pipe's fds itself on every path. The read end belongs to its PipeReader alone: the caller only cancels
    // it, so an fd is never closed under a reader that may still read it and its number cannot be reused by the next call's Pipe in
    // between. Foundation already closed the write end after launch; closing it again is a no-op.
    public static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 5) throws -> CommandResult {
        try autoreleasepool {
            let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
            defer { try? pipe.fileHandleForWriting.close() }
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            let reader = try launch(process, reading: pipe)
            defer { reader.cancel() }
            let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
            if timedOut { process.terminate(); if finished.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL); _ = finished.wait(timeout: .now() + 1) } }
            guard reader.done.wait(timeout: .now() + 2) == .success else { throw BoardError.message("명령 출력 읽기 시간 초과") }
            if timedOut { throw BoardError.message("명령 실행 시간 초과") }
            return CommandResult(code: process.terminationStatus, output: String(decoding: reader.data, as: UTF8.self))
        }
    }
    /// Like `run`, but every wait (exit and output) shares one deadline `limit` seconds from launch, so the call returns within
    /// `limit` plus process spawn. On timeout the process is killed at once (no grace period) and the call throws without waiting further.
    public static func run(_ executable: String, _ arguments: [String], within limit: TimeInterval) throws -> CommandResult {
        try autoreleasepool {
            let deadline = DispatchTime.now() + max(0, limit)
            let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
            defer { try? pipe.fileHandleForWriting.close() }
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            let reader = try launch(process, reading: pipe)
            defer { reader.cancel() }
            guard finished.wait(timeout: deadline) == .success else { kill(process.processIdentifier, SIGKILL); throw BoardError.message("명령 실행 시간 초과") }
            guard reader.done.wait(timeout: deadline) == .success else { throw BoardError.message("명령 출력 읽기 시간 초과") }
            return CommandResult(code: process.terminationStatus, output: String(decoding: reader.data, as: UTF8.self))
        }
    }
    /// Starts `process`. Once it runs, the returned reader owns the pipe's read end; if it cannot start, no reader exists yet, so it is closed here.
    private static func launch(_ process: Process, reading pipe: Pipe) throws -> PipeReader {
        do { try process.run() } catch { try? pipe.fileHandleForReading.close(); throw error }
        return PipeReader(owning: pipe.fileHandleForReading)
    }
    /// Drains a pipe's read end on a global queue and is the only code that reads it or closes it, right after its last `read` (EOF, error or
    /// cancel, whichever comes first). `poll` with a short timeout lets a reader parked on a write end that a grandchild still holds notice
    /// `cancel()` at its next `poll` wake-up (the `pollInterval` wait plus scheduling), so a timed-out call gives the fd back without anyone closing it from another thread.
    private final class PipeReader: @unchecked Sendable {
        private static let pollInterval: Int32 = 50
        private let lock = NSLock()
        private var cancelled = false
        private(set) var data = Data()                // written before `done` is signalled; read only after `done` succeeded
        let done = DispatchSemaphore(value: 0)
        init(owning handle: FileHandle) { DispatchQueue.global().async { self.drain(handle); self.done.signal() } }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        private func drain(_ handle: FileHandle) {
            let fd = handle.fileDescriptor
            var chunk = [UInt8](repeating: 0, count: 65_536), collected = Data()
            while !isCancelled {
                var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&entry, 1, Self.pollInterval)
                if ready < 0 { if errno == EINTR { continue }; break }
                if ready == 0 { continue }
                if entry.revents & Int16(POLLNVAL) != 0 { break }
                let count = read(fd, &chunk, chunk.count)
                if count > 0 { collected.append(contentsOf: chunk[0..<count]) } else if count == 0 || (errno != EINTR && errno != EAGAIN) { break }
            }
            try? handle.close()
            data = collected
        }
    }
}
/// Why the policy refuses a service. Only these definition-level reasons come from Core; transient app state (busy, refreshing) is the caller's.
public enum ControlDenial: Equatable, Sendable {
    case systemDomain, otherDomain, notObserved, noDefinition, duplicateDefinition, outsideUserAgents, notPlist, notRegularFile, notOwned, unreadable, labelMismatch
    public var message: String {
        switch self {
        case .systemDomain: return "시스템 도메인 서비스는 관리자 권한이 필요해 제어하지 않습니다."
        case .otherDomain: return "현재 사용자 세션(gui) 밖의 서비스는 제어하지 않습니다."
        case .notObserved: return "실행 상태를 확인하지 못한 서비스는 제어하지 않습니다."
        case .noDefinition: return "정의 파일이 없는 서비스입니다. 정의 파일로 확인된 LaunchAgent만 제어합니다."
        case .duplicateDefinition: return "같은 Label의 정의 파일이 여러 개라 제어 대상을 확정할 수 없습니다."
        case .outsideUserAgents: return "~/Library/LaunchAgents 밖의 정의는 제어하지 않습니다."
        case .notPlist: return "plist 정의 파일만 제어합니다."
        case .notRegularFile: return "심볼릭 링크이거나 일반 파일이 아닌 정의는 제어하지 않습니다."
        case .notOwned: return "현재 사용자 소유가 아닌 정의 파일은 제어하지 않습니다."
        case .unreadable: return "정의 파일을 읽지 못했습니다. 새로고침 후 다시 확인하세요."
        case .labelMismatch: return "정의 파일의 Label이 이 서비스와 달라 제어하지 않습니다."
        }
    }
}
public enum ControlPolicy {
    public static func allows(_ service: Service, home: URL, uid: UInt32) -> Bool { denial(service, home: home, uid: uid) == nil }
    /// First failing check, in the order the policy applies them; nil when control is allowed.
    /// `issues` lets a missing path be explained as a duplicate definition instead of a generic absence.
    public static func denial(_ service: Service, home: URL, uid: UInt32, issues: [DefinitionIssue] = []) -> ControlDenial? {
        guard service.domain == "gui/\(uid)" else { return service.domain == "system" ? .systemDomain : .otherDomain }
        guard service.observed else { return .notObserved }
        guard let path = service.path else { return issues.contains { $0.kind == .duplicateLabel && $0.serviceID == service.id } ? .duplicateDefinition : .noDefinition }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let root = home.appendingPathComponent("Library/LaunchAgents").standardizedFileURL
        guard url.deletingLastPathComponent() == root else { return .outsideUserAgents }
        guard url.pathExtension == "plist" else { return .notPlist }
        // Refuse symlinks and definitions not owned by this user. Rechecked immediately before control.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return .unreadable }
        guard attrs[.type] as? FileAttributeType == .typeRegular else { return .notRegularFile }
        guard (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == uid else { return .notOwned }
        guard let bytes = try? Data(contentsOf: url), let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else { return .unreadable }
        guard plist["Label"] as? String == service.label else { return .labelMismatch }
        return nil
    }
    public static func commands(_ action: ServiceAction, service: Service) -> [[String]] {
        switch action {
        case .stop: return [["bootout", service.id]]
        case .restart: return [["kickstart", "-k", service.id]]
        case .start:
            if service.runtime == nil, let path = service.path { return [["bootstrap", service.domain, path], ["kickstart", service.id]] }
            return [["kickstart", service.id]]
        }
    }
}
/// One definition problem found while scanning. Holds only the kind, the file or folder path and the parsed service ID;
/// never plist contents, environment values or log text, so the UI can list it safely.
public struct DefinitionIssue: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case unreadableFolder = "폴더를 읽지 못함", unreadableDefinition = "파일 읽기 실패", duplicateLabel = "같은 Label 중복"
        case emptyDefinition = "빈 정의 파일", permissionDenied = "읽기 권한 부족", disappeared = "파일이 사라짐"
        case tooLarge = "크기 제한 초과", invalidPlist = "plist 형식 오류", notDictionary = "최상위 구조 오류"
        case missingLabel = "Label 누락", invalidLabel = "Label 값 오류"
    }
    public var isWarning: Bool { kind != .emptyDefinition }
    public let kind: Kind
    public let path: String
    public let serviceID: String?
    public var id: String { kind.rawValue + "|" + path }
    public init(kind: Kind, path: String, serviceID: String? = nil) { self.kind = kind; self.path = path; self.serviceID = serviceID }
    public var message: String {
        switch kind {
        case .unreadableFolder: return "정의 폴더를 읽지 못했습니다. 이 폴더의 서비스가 목록에서 빠졌을 수 있습니다."
        case .unreadableDefinition: return "파일을 읽는 중 오류가 발생했습니다. 새로고침 후에도 반복되면 파일 상태를 확인하세요."
        case .emptyDefinition: return "읽을 수 있는 빈 plist입니다. 서비스 정의가 없어 목록에 추가하지 않았습니다. 비워진 이유나 비활성화 여부는 확인할 수 없습니다. 서비스가 필요하면 해당 앱의 설치·업데이트 상태를 확인하세요."
        case .permissionDenied: return "파일 읽기가 거부되었습니다. 파일 소유자·권한과 macOS 접근 제한을 확인하세요. 앱이 권한을 자동 변경하지 않습니다."
        case .disappeared: return "목록을 확인한 뒤 파일이 사라졌습니다. 설치·업데이트 중일 수 있으므로 새로고침하세요."
        case .tooLarge: return "안전한 읽기 한도인 1 MiB 이상입니다. 생성한 앱에서 정의 파일을 확인하세요."
        case .invalidPlist: return "파일을 읽었지만 plist로 해석하지 못했습니다. 생성한 앱의 설정이나 재설치로 복구하세요."
        case .notDictionary: return "plist의 최상위 값이 딕셔너리가 아니어서 서비스 정의로 사용할 수 없습니다. 생성한 앱에서 확인하세요."
        case .missingLabel: return "비어 있지 않은 정의에 Label이 없습니다. 파일명으로 추정하지 않습니다. 생성한 앱에서 정의를 복구하세요."
        case .invalidLabel: return "Label은 비어 있지 않은 문자열이어야 합니다. 생성한 앱에서 정의를 확인하세요."
        case .duplicateLabel: return "같은 도메인에 같은 Label의 정의가 여러 개 있습니다. 해당 서비스의 제어와 로그 경로 표시를 막았습니다."
        }
    }
    /// Banner text for a set of issues, or nil when there are none.
    public static func summary(_ issues: [DefinitionIssue]) -> String? {
        guard !issues.isEmpty else { return nil }
        let warnings = issues.filter(\.isWarning).count
        let empty = issues.count - warnings
        var parts: [String] = []
        if warnings > 0 { parts.append("정의 확인 필요 \(warnings)개") }
        if empty > 0 { parts.append("빈 정의 파일 \(empty)개 · 서비스 정의 없음") }
        return parts.joined(separator: " · ")
    }
}
public struct DefinitionRoot: Sendable {
    public let url: URL
    public let domain: String
    /// Whether `launchctl list` for the current user describes jobs from this root.
    public let observed: Bool
    public init(url: URL, domain: String, observed: Bool) { self.url = url; self.domain = domain; self.observed = observed }
}
public struct Snapshot: Sendable {
    public let services: [Service]; public let date: Date; public let warning: String?
    public let issues: [DefinitionIssue]
    public init(services: [Service], date: Date, warning: String?, issues: [DefinitionIssue] = []) { self.services = services; self.date = date; self.warning = warning; self.issues = issues }
}
public enum ServiceLoader {
    public static func uniqueServices(_ services: [Service]) -> [Service] {
        var result: [String: Service] = [:]
        for service in services {
            if var existing = result[service.id] {
                existing.path = nil; existing.origin = .unknown; existing.provenance = .duplicateDefinition; existing.observed = false; existing.runtime = nil; existing.logs = []
                result[service.id] = existing
            } else { result[service.id] = service }
        }
        return Array(result.values).sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }
    /// Combines runtime entries with definition files. Same-ID definitions fail closed: no path or logs, and a duplicate issue per file.
    /// `provenance` classifies each parsed definition; its cache makes an unchanged definition cheap on the next scan.
    public static func scan(runtime: [String: RuntimeEntry], domain: String, roots: [DefinitionRoot], provenance: ProvenanceProvider = .shared) -> (services: [Service], issues: [DefinitionIssue]) {
        var entries: [String: Service] = [:]
        for (label, value) in runtime { entries[label] = Service(label: label, domain: domain, runtime: value) }
        var definitions: [String: [Service]] = [:]; var order: [String] = []
        var issues: [DefinitionIssue] = []
        for root in roots {
            guard FileManager.default.fileExists(atPath: root.url.path) else { continue }
            guard let urls = try? FileManager.default.contentsOfDirectory(at: root.url, includingPropertiesForKeys: nil) else { issues.append(DefinitionIssue(kind: .unreadableFolder, path: root.url.path)); continue }
            for url in urls.sorted(by: { $0.path < $1.path }) where url.pathExtension == "plist" {
                // Avoid traversing links into unrelated/private locations.
                let attrs: [FileAttributeKey: Any]
                do { attrs = try FileManager.default.attributesOfItem(atPath: url.path) }
                catch {
                    let error = error as NSError
                    let kind: DefinitionIssue.Kind = error.code == NSFileReadNoSuchFileError ? .disappeared
                        : error.code == NSFileReadNoPermissionError ? .permissionDenied : .unreadableDefinition
                    issues.append(DefinitionIssue(kind: kind, path: url.path)); continue
                }
                guard attrs[.type] as? FileAttributeType == .typeRegular else { continue }
                let dict: [String: Any]
                let label: String
                switch DefinitionReader.read(url) {
                case let .definition(parsed, parsedLabel): dict = parsed; label = parsedLabel
                case let .issue(kind): issues.append(DefinitionIssue(kind: kind, path: url.path)); continue
                }
                var item = Service(label: label, domain: root.domain, path: url.path, runtime: root.observed ? runtime[label] : nil, observed: root.observed,
                                   scheduled: dict["StartInterval"] != nil || dict["StartCalendarInterval"] != nil,
                                   logs: [dict["StandardOutPath"], dict["StandardErrorPath"]].compactMap { $0 as? String }.filter { $0.hasPrefix("/") })
                item.provenance = provenance.provenance(for: DefinitionFacts(label: label, path: url.path, plist: dict), definitionModified: attrs[.modificationDate] as? Date)
                if definitions[item.id] == nil { order.append(item.id) }
                definitions[item.id, default: []].append(item)
            }
        }
        var others: [Service] = []
        for id in order {
            guard let items = definitions[id], var merged = items.first else { continue }
            if items.count > 1 {
                issues += items.compactMap { $0.path.map { DefinitionIssue(kind: .duplicateLabel, path: $0, serviceID: id) } }
                merged.path = nil; merged.origin = .unknown; merged.provenance = .duplicateDefinition; merged.logs = []
            }
            if merged.domain == domain && merged.observed { entries[merged.label] = merged } else { others.append(merged) }
        }
        // Jobs launchd runs with no definition in any standard folder (SMAppService and similar): ask launchd what registered them.
        // Labels with a definition, even a duplicate one, are never looked up.
        // Bounded per scan (count and time); jobs past the budget stay unclassified until a later scan reaches them.
        let unregistered = entries.filter { definitions[$0.value.id] == nil && $0.value.path == nil }.map { (label: $0.key, pid: $0.value.runtime?.pid) }
        for (label, registered) in provenance.registeredProvenances(domain: domain, jobs: unregistered) {
            if let registered { entries[label]?.provenance = registered }
        }
        return (uniqueServices(Array(entries.values) + others), issues)
    }
    /// Definition folders read for the current user's GUI domain; shared with the collector so both scan the same places.
    public static func standardRoots(domain: String, home: URL) -> [DefinitionRoot] {
        [DefinitionRoot(url: home.appendingPathComponent("Library/LaunchAgents"), domain: domain, observed: true),
         DefinitionRoot(url: URL(fileURLWithPath: "/Library/LaunchAgents"), domain: domain, observed: true),
         DefinitionRoot(url: URL(fileURLWithPath: "/Library/LaunchDaemons"), domain: "system", observed: false),
         DefinitionRoot(url: URL(fileURLWithPath: "/System/Library/LaunchAgents"), domain: domain, observed: true),
         DefinitionRoot(url: URL(fileURLWithPath: "/System/Library/LaunchDaemons"), domain: "system", observed: false)]
    }
    public static func load() throws -> Snapshot {
        let output = try Shell.run("/bin/launchctl", ["list"])
        guard output.code == 0, let runtime = LaunchParser.parse(output.output) else { throw BoardError.message("launchd 상태를 읽지 못했습니다. 이전 결과는 최신 상태가 아닙니다.") }
        let domain = "gui/\(getuid())"
        let scanned = scan(runtime: runtime, domain: domain, roots: standardRoots(domain: domain, home: FileManager.default.homeDirectoryForCurrentUser), provenance: .live)
        var entries = Dictionary(scanned.services.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pids = entries.values.compactMap { $0.runtime?.pid }
        if !pids.isEmpty, let result = try? Shell.run("/bin/ps", ["-p", pids.map(String.init).joined(separator: ","), "-o", "pid=,%cpu=,rss="]), result.code == 0 {
            var usage: [Int: (Double, Double)] = [:]
            for line in result.output.split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace)
                if fields.count == 3, let pid = Int(fields[0]), let cpu = Double(fields[1]), let rss = Double(fields[2]) { usage[pid] = (cpu, rss / 1024) }
            }
            for (id, entry) in entries {
                if let pid = entry.runtime?.pid, let value = usage[pid] { entries[id]?.cpu = value.0; entries[id]?.memoryMB = value.1 }
            }
        }
        return Snapshot(services: ListeningPorts.attaching(ListeningPorts.observe(), to: uniqueServices(Array(entries.values))), date: Date(), warning: DefinitionIssue.summary(scanned.issues), issues: scanned.issues)
    }
    public static func control(_ action: ServiceAction, service: Service) throws {
        if let denial = ControlPolicy.denial(service, home: FileManager.default.homeDirectoryForCurrentUser, uid: getuid()) { throw BoardError.message(denial.message) }
        for args in ControlPolicy.commands(action, service: service) {
            let result = try Shell.run("/bin/launchctl", args, timeout: 30)
            guard result.code == 0 else { throw BoardError.message("\(action.rawValue) 실패 (launchctl \(result.code)). 실행 상태를 다시 확인하세요.") }
        }
    }
    public static let logTailLimit = 65_536
    /// Last `maxBytes` (at most `logTailLimit`) of a regular log file. A symlink is refused as the file and as any parent folder:
    /// every folder is opened one by one from `/` with O_NOFOLLOW and the file relative to the last one, so no component can be
    /// a symlink or be swapped for one meanwhile. Only macOS's own top-level aliases /tmp, /var and /etc (of /private/...) are followed,
    /// and `..` is refused.
    public static func logTail(_ path: String, maxBytes: Int = logTailLimit) throws -> String {
        let limit = UInt64(min(max(maxBytes, 1), logTailLimit))
        var components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        guard path.hasPrefix("/"), !path.hasSuffix("/"), let name = components.popLast(), name != "..", !components.contains("..") else {
            throw BoardError.message("로그 경로가 올바르지 않습니다(절대 경로, .. 없음).")
        }
        if let first = components.first, ["tmp", "var", "etc"].contains(first) { components.insert("private", at: 0) }
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw BoardError.message("로그 폴더를 열 수 없습니다.") }
        defer { close(directory) }
        for component in components {
            let next = openat(directory, component, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                let code = errno
                throw BoardError.message(code == ELOOP || code == ENOTDIR ? "상위 폴더에 심볼릭 링크가 있는 로그 경로는 읽지 않습니다." : "로그 폴더를 열 수 없습니다. 경로와 권한을 확인하세요.")
            }
            close(directory); directory = next
        }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw BoardError.message("로그를 열 수 없습니다. 파일 권한 또는 심볼릭 링크를 확인하세요.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat(); guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw BoardError.message("일반 로그 파일만 열 수 있습니다.") }
        let size = try file.seekToEnd(); try file.seek(toOffset: size > limit ? size - limit : 0)
        return String(decoding: try file.read(upToCount: Int(limit)) ?? Data(), as: UTF8.self)
    }
}
