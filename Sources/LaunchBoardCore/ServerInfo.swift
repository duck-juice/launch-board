import Foundation
import Darwin

/// Whether this Mac logs a user in by itself after a restart, as `/Library/Preferences/com.apple.loginwindow.plist` says. Unreadable is its
/// own answer: it is never shown as "off".
public enum AutoLoginStatus: Sendable, Equatable {
    case enabled(user: String), disabled, unavailable
}

/// What is known about one server when its inspector is shown. A `nil` is not known; it is shown as "—" and never as 0 or "off".
/// `registration`, `autoLogin` and `bootTime` only exist for this Mac: a remote collector's hello and snapshot carry none of them.
public struct ServerInfoFacts: Sendable, Equatable {
    public var isLocal: Bool
    public var collectorVersion: String?
    public var collectorStartedAt: Date?
    public var registration: String?
    public var lastObservedAt: Date?
    /// False when the observation shown is the last one of a feed that is not current.
    public var observationCurrent = true
    /// The instant the uptime is measured at when the feed is not current: the time of the last observation, on the clock the collector's
    /// start time is on. nil when it is not known, which makes the uptime "—". A current feed is measured at "now".
    public var uptimeAsOf: Date?
    public var autoLogin: AutoLoginStatus?
    public var bootTime: Date?
    public var serviceCount: Int?
    public var originCounts: [ServiceSourceKind: Int]?
    public init(isLocal: Bool) { self.isLocal = isLocal }
}

public struct ServerInfoLine: Sendable, Equatable, Identifiable {
    public let label: String
    public let value: String
    public var id: String { label }
}

public enum ServerInfo {
    public static let missing = "—"

    /// "5시간 12분", "2일 3시간", "1분 미만"; nil for a span that is negative or not a number (a start time ahead of the clock is no uptime).
    public static func duration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "1분 미만" }
        let (days, hours, rest) = (minutes / 1_440, (minutes % 1_440) / 60, minutes % 60)
        if days > 0 { return hours > 0 ? "\(days)일 \(hours)시간" : "\(days)일" }
        if hours > 0 { return rest > 0 ? "\(hours)시간 \(rest)분" : "\(hours)시간" }
        return "\(rest)분"
    }

    /// "직접 띄움 13 · 앱이 설치함 12 · macOS 기본 898 · 미분류 90" in sidebar order; a category with no service is left out.
    public static func originSummary(_ counts: [ServiceSourceKind: Int]) -> String {
        ServiceSourceKind.allCases.compactMap { kind in counts[kind].flatMap { $0 > 0 ? "\(kind.title) \($0)" : nil } }.joined(separator: " · ")
    }

    /// The lines of the inspector, in a fixed order. Every line is always there, so what is not known reads as a dash next to its name.
    public static func lines(_ facts: ServerInfoFacts, now: Date = Date(), format: (Date) -> String = { $0.formatted(date: .abbreviated, time: .shortened) }) -> [ServerInfoLine] {
        func date(_ value: Date?) -> String { value.map(format) ?? missing }
        let old = facts.observationCurrent ? "" : " · 지난 관측"
        let observed = facts.lastObservedAt.map { format($0) + old } ?? missing
        let login: String
        switch facts.autoLogin {
        case let .enabled(user)?: login = "켜짐 (계정 \(user))"
        case .disabled?: login = "꺼짐"
        case .unavailable?: login = "확인 불가"
        case nil: login = missing
        }
        let summary = facts.originCounts.map(originSummary).flatMap { $0.isEmpty ? nil : $0 + old }
        // A feed that is not current does not keep counting: the uptime stays what it was at the last observation, and says so.
        let measuredAt = facts.observationCurrent ? now : facts.uptimeAsOf
        let uptime = facts.collectorStartedAt.flatMap { start in measuredAt.flatMap { duration($0.timeIntervalSince(start)) } }
        return [
            ServerInfoLine(label: "수집기 버전", value: facts.collectorVersion ?? missing),
            ServerInfoLine(label: "가동 시작", value: date(facts.collectorStartedAt)),
            ServerInfoLine(label: "연속 가동", value: uptime.map { $0 + old } ?? missing),
            ServerInfoLine(label: "수집기 등록", value: facts.registration ?? missing),
            ServerInfoLine(label: "마지막 관측", value: observed),
            ServerInfoLine(label: "자동 로그인", value: login),
            ServerInfoLine(label: "마지막 재부팅", value: date(facts.bootTime)),
            ServerInfoLine(label: "서비스", value: facts.serviceCount.map { "\($0)개" + old } ?? missing),
            ServerInfoLine(label: "출처", value: summary ?? missing),
        ]
    }
}

/// The empty "내 서비스" list offers the other categories as buttons with their counts, in the order a person is likelier to find their own
/// services in: what they started, what apps installed, what is not classified, and last what macOS ships.
public enum MyServicesEmptyState {
    public struct Choice: Sendable, Equatable { public let kind: ServiceSourceKind; public let count: Int }
    static let order: [ServiceSourceKind] = [.launched, .appInstalled, .unclassified, .macOS]

    /// Categories with at least one service in scope.
    public static func choices(_ counts: [ServiceSourceKind: Int]) -> [Choice] {
        order.compactMap { kind in counts[kind].flatMap { $0 > 0 ? Choice(kind: kind, count: $0) : nil } }
    }
}

/// Facts about this Mac that the system gives to any process that may read them. Read only; nothing here changes a setting.
public enum SystemFacts {
    public static let loginWindowPreferences = "/Library/Preferences/com.apple.loginwindow.plist"

    /// `autoLoginUser` from the login window preferences (what `defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser` shows).
    /// A missing key is "disabled"; a file that is missing or not a property list is "unavailable", because that is not the same as off.
    public static func autoLogin(preferencesPath: String = loginWindowPreferences) -> AutoLoginStatus {
        guard let data = FileManager.default.contents(atPath: preferencesPath),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = object as? [String: Any] else { return .unavailable }
        guard let user = dictionary["autoLoginUser"] as? String, !user.isEmpty else { return .disabled }
        return .enabled(user: user)
    }

    /// When this Mac last started (`kern.boottime`), or nil when the system does not answer.
    public static func bootTime() -> Date? {
        var value = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, value.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(value.tv_sec) + TimeInterval(value.tv_usec) / 1_000_000)
    }
}
