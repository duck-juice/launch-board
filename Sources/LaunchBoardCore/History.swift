import Foundation

/// What an event records. Commands and observations are kept apart so a sent command is never shown as a confirmed result.
public enum EventOutcome: String, CaseIterable, Sendable {
    case observed = "상태 관측"
    case commandSent = "명령 전달"
    case commandFailed = "명령 실패"
    case confirmed = "목표 상태 확인"
    case unconfirmed = "목표 상태 미확인"
    case observationFailed = "조회 실패"
    public var isProblem: Bool { self == .commandFailed || self == .unconfirmed || self == .observationFailed }
}
public enum DataSource: String, Sendable { case demo, live }
public struct BoardEvent: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let date: Date
    public let text: String
    /// `Service.id` (domain/label) of the subject, or nil for board-wide events such as a failed refresh.
    public let serviceID: String?
    public let outcome: EventOutcome
    /// The board's server the event is about (its descriptor ID), or nil for a board-wide event. Session memory only; never saved.
    public let serverID: UUID?
    public init(text: String, serviceID: String? = nil, outcome: EventOutcome = .observed, date: Date = Date(), serverID: UUID? = nil) {
        id = UUID(); self.date = date; self.text = text; self.serviceID = serviceID; self.outcome = outcome; self.serverID = serverID
    }
    private init(id: UUID, date: Date, text: String, serviceID: String?, outcome: EventOutcome, serverID: UUID?) {
        self.id = id; self.date = date; self.text = text; self.serviceID = serviceID; self.outcome = outcome; self.serverID = serverID
    }
    /// The same event attributed to a server.
    public func tagged(server: UUID?) -> BoardEvent { BoardEvent(id: id, date: date, text: text, serviceID: serviceID, outcome: outcome, serverID: server) }
}
/// Session-only event history, kept separately per data source so switching demo/live does not erase either.
public struct SessionHistory: Sendable {
    public static let limit = 100
    private var storage: [DataSource: [BoardEvent]] = [:]
    public init() {}
    public func events(for source: DataSource) -> [BoardEvent] { storage[source] ?? [] }
    public func events(for source: DataSource, serviceID: String) -> [BoardEvent] { events(for: source).filter { $0.serviceID == serviceID } }
    public mutating func record(_ event: BoardEvent, in source: DataSource) {
        var list = storage[source] ?? []
        list.insert(event, at: 0)
        if list.count > Self.limit { list.removeLast(list.count - Self.limit) }
        storage[source] = list
    }
    public mutating func replace(_ events: [BoardEvent], in source: DataSource) { storage[source] = Array(events.prefix(Self.limit)) }
}
public enum ObservationDiff {
    /// Events for services whose state changed between two successful observations.
    /// Pass the last successful snapshot, not a list degraded by a failed refresh, or every service reappears as a change.
    public static func events(previous: [Service], current: [Service], date: Date = Date()) -> [BoardEvent] {
        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [BoardEvent] = []
        for service in current.sorted(by: { $0.id < $1.id }) {
            guard let before = old[service.id], before.state != service.state || (service.state == .failed && before.runtime?.termination != service.runtime?.termination) else { continue }
            result.append(BoardEvent(text: "\(service.name): \(service.stateSummary)", serviceID: service.id, outcome: .observed, date: date))
        }
        for service in previous.sorted(by: { $0.id < $1.id }) where new[service.id] == nil {
            result.append(BoardEvent(text: "\(service.name): 관측 목록에서 사라짐", serviceID: service.id, outcome: .observed, date: date))
        }
        return result
    }
}
