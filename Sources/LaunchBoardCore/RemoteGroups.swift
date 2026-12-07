import Foundation

/// Server-owned collection data. Only the owner's service IDs cross the connection.
public struct GroupSnapshot: Codable, Sendable, Equatable {
    public let serverID: ServerID
    public let collectorSessionID: CollectorSessionID
    public let revision: String
    public let groups: [GroupRecord]
    public init(serverID: ServerID, collectorSessionID: CollectorSessionID, revision: String, groups: [GroupRecord]) {
        self.serverID = serverID; self.collectorSessionID = collectorSessionID; self.revision = revision; self.groups = groups
    }
}

public struct GroupRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let serviceIDs: [String]
    public init(id: UUID, name: String, serviceIDs: [String]) {
        self.id = id; self.name = name; self.serviceIDs = serviceIDs
    }
}

public enum GroupEdit: Codable, Sendable, Equatable {
    case create(id: UUID, name: String)
    case rename(id: UUID, name: String)
    case membership(id: UUID, serviceID: String, included: Bool)
    case delete(id: UUID)
}

public struct GroupMutation: Codable, Sendable, Equatable {
    public let targetServerID: ServerID
    public let targetUserName: String
    public let targetUID: UInt32
    public let targetDomain: String
    public let collectorSessionID: CollectorSessionID
    public let expectedRevision: String
    public let edit: GroupEdit
    public init(targetServerID: ServerID, targetUserName: String, targetUID: UInt32, targetDomain: String,
                collectorSessionID: CollectorSessionID, expectedRevision: String, edit: GroupEdit) {
        self.targetServerID = targetServerID; self.targetUserName = targetUserName; self.targetUID = targetUID
        self.targetDomain = targetDomain; self.collectorSessionID = collectorSessionID
        self.expectedRevision = expectedRevision; self.edit = edit
    }
}

public enum ServerGroups {
    /// The collector observes the current account's GUI jobs and system definitions only.
    public static func containsObservedDomain(_ serviceID: String, serverID: ServerID, uid: UInt32) -> Bool {
        guard serviceID.utf8.count <= 2_048,
              !serviceID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        guard let key = ServiceKey(serverID: serverID, serviceID: serviceID) else { return false }
        return key.domain == "gui/\(uid)" || key.domain == "system"
    }

    public static func export(_ value: ServiceCollections, revision: String, serverID: ServerID, uid: UInt32, sessionID: CollectorSessionID) -> GroupSnapshot {
        let owner = serverID.description + "|"
        let groups = value.groups.map { group in
            GroupRecord(id: group.id, name: group.name, serviceIDs: Set(group.members.compactMap { key in
                if key.hasPrefix("local|") {
                    let id = String(key.dropFirst(6))
                    return containsObservedDomain(id, serverID: serverID, uid: uid) ? id : nil
                }
                if key.hasPrefix(owner) {
                    let id = String(key.dropFirst(owner.count))
                    return containsObservedDomain(id, serverID: serverID, uid: uid) ? id : nil
                }
                return nil
            }).sorted())
        }
        return GroupSnapshot(serverID: serverID, collectorSessionID: sessionID, revision: revision, groups: groups)
    }

    public static func apply(_ edit: GroupEdit, to value: inout ServiceCollections, serverID: ServerID, uid: UInt32) throws {
        switch edit {
        case let .create(id, name):
            guard !value.groups.contains(where: { $0.id == id }) else { throw BoardError.message("이미 존재하는 그룹 ID입니다. 새로고침하세요.") }
            try value.saveGroup(id: nil, name: name)
            value.groups[value.groups.count - 1].id = id
        case let .rename(id, name): try value.saveGroup(id: id, name: name)
        case let .membership(id, serviceID, included):
            guard containsObservedDomain(serviceID, serverID: serverID, uid: uid) else {
                throw BoardError.message("서비스 ID가 올바르지 않습니다.")
            }
            guard let index = value.groups.firstIndex(where: { $0.id == id }) else { throw BoardError.message("그룹이 없습니다. 새로고침하세요.") }
            let local = "local|" + serviceID, owner = serverID.description + "|" + serviceID
            if included { value.groups[index].members.insert(local) }
            else { value.groups[index].members.remove(local); value.groups[index].members.remove(owner) }
        case let .delete(id):
            guard let index = value.groups.firstIndex(where: { $0.id == id }) else { throw BoardError.message("그룹이 없습니다. 새로고침하세요.") }
            let owner = serverID.description + "|"
            guard value.groups[index].members.allSatisfy({ member in
                let id: String
                if member.hasPrefix("local|") { id = String(member.dropFirst(6)) }
                else if member.hasPrefix(owner) { id = String(member.dropFirst(owner.count)) }
                else { return false }
                return containsObservedDomain(id, serverID: serverID, uid: uid)
            }) else {
                throw BoardError.message("이 그룹에는 숨겨진 범위 밖 항목이 있습니다. 원본 파일을 보존하기 위해 삭제할 수 없습니다.")
            }
            value.groups.remove(at: index)
        }
    }
}

public enum GroupValidation {
    public static func check(_ snapshot: GroupSnapshot, serverID: ServerID, uid: UInt32, sessionID: CollectorSessionID) throws {
        guard snapshot.serverID == serverID, snapshot.collectorSessionID == sessionID else {
            throw MonitorClientError.protocolViolation("서버 그룹의 신원 또는 세션이 다릅니다.")
        }
        guard snapshot.revision.utf8.count == 64, snapshot.revision.allSatisfy({ $0.isHexDigit }),
              snapshot.groups.count <= 10_000, Set(snapshot.groups.map(\.id)).count == snapshot.groups.count else {
            throw MonitorClientError.protocolViolation("서버 그룹 리비전 또는 개수가 올바르지 않습니다.")
        }
        var total = 0
        for group in snapshot.groups {
            let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name == group.name, !name.isEmpty, name.count <= 60,
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  group.serviceIDs.count <= 10_000, Set(group.serviceIDs).count == group.serviceIDs.count else {
                throw MonitorClientError.protocolViolation("서버 그룹 이름 또는 멤버가 올바르지 않습니다.")
            }
            total += group.serviceIDs.count
            guard total <= 100_000 else { throw MonitorClientError.protocolViolation("서버 그룹 멤버가 너무 많습니다.") }
            for id in group.serviceIDs {
                guard ServerGroups.containsObservedDomain(id, serverID: serverID, uid: uid) else {
                    throw MonitorClientError.protocolViolation("서버 그룹 서비스 ID가 올바르지 않습니다.")
                }
            }
        }
    }
}
