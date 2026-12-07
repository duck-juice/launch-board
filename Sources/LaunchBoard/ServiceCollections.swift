import Foundation
import LaunchBoardCore

extension ServiceCollections {
    static func key(_ row: BoardRow) -> String { key(server: row.server, serviceID: row.service.id) }
    /// `local|domain/label` for this Mac, `<server ID>|domain/label` for a remote Mac. Also keys source overrides.
    static func key(server: ServerRef, serviceID: String) -> String {
        (server.isLocal ? "local" : server.serverID?.description ?? server.descriptorID.uuidString) + "|" + serviceID
    }
}

extension BoardModel {
    var collections: ServiceCollections { demo ? demoCollections : storedCollections }
    var filterTitle: String {
        if let remote = remoteGroup(filter) { return remote.group.name + " · 서버 그룹" }
        if filter.hasPrefix("server-group:") { return "서버 그룹 미확인" }
        return collections.groups.first { $0.filter == filter }?.name ?? (filter.hasPrefix("group:") ? "삭제된 그룹" : filter)
    }
    func isMine(_ row: BoardRow) -> Bool { collections.mine.contains(ServiceCollections.key(row)) }
    func inGroup(_ row: BoardRow, _ group: ServiceGroup) -> Bool { group.members.contains(ServiceCollections.key(row)) }
    func reloadCollections() {
        guard !demo, let collectionStore else { return }
        do { let snapshot = try collectionStore.loadSnapshot(); storedCollections = snapshot.value; storedCollectionsRevision = snapshot.revision; collectionError = nil }
        catch { collectionError = "그룹을 읽지 못했습니다: " + error.localizedDescription }
    }
    @discardableResult
    func editCollections(expectedRevision: String? = nil, _ edit: (inout ServiceCollections) throws -> Void) -> Bool {
        do {
            if let expectedRevision, !demo, expectedRevision != storedCollectionsRevision {
                throw BoardError.message("그룹이 편집 창을 연 뒤 변경됐습니다. 창을 닫고 다시 열어 확인하세요.")
            }
            if demo { try edit(&demoCollections) }
            else if let collectionStore {
                let saved = try collectionStore.change(expectedRevision: expectedRevision ?? storedCollectionsRevision, edit)
                storedCollections = saved.value; storedCollectionsRevision = saved.revision
            }
            else { try edit(&storedCollections) }
            collectionError = nil; return true
        } catch { collectionError = error.localizedDescription; return false }
    }
    func toggleMine(_ row: BoardRow) { setMine([row], !isMine(row)) }
    /// Marks or unmarks every given row in one saved change, so several rows never end up half marked by a failed second save.
    func setMine(_ rows: [BoardRow], _ mine: Bool) {
        let keys = Set(rows.map(ServiceCollections.key))
        guard !keys.isEmpty else { return }
        editCollections { if mine { $0.mine.formUnion(keys) } else { $0.mine.subtract(keys) } }
    }
    func allMine(_ rows: [BoardRow]) -> Bool { !rows.isEmpty && rows.allSatisfy(isMine) }
    /// "내 서비스에 추가" or "내 서비스에서 제거": removing only when every row is already marked, so a mixed selection adds. More than one row
    /// says how many.
    func mineMenuTitle(for rows: [BoardRow]) -> String {
        let title = allMine(rows) ? "내 서비스에서 제거" : "내 서비스에 추가"
        return rows.count > 1 ? "\(title) (\(rows.count)개)" : title
    }
    func toggleGroup(_ row: BoardRow, group: ServiceGroup) { setGroup([row], group, !inGroup(row, group)) }
    func allInGroup(_ rows: [BoardRow], _ group: ServiceGroup) -> Bool { !rows.isEmpty && rows.allSatisfy { inGroup($0, group) } }
    /// Puts every given row into the group (and into ‘내 서비스’) or takes them all out, in one saved change — a parent row's command acts on
    /// all of its children (persona round 1, item 4). The file keeps individual service keys as before.
    func setGroup(_ rows: [BoardRow], _ group: ServiceGroup, _ included: Bool) {
        let keys = Set(rows.map(ServiceCollections.key))
        guard !keys.isEmpty else { return }
        editCollections {
            guard let i = $0.groups.firstIndex(where: { $0.id == group.id }) else { throw BoardError.message("그룹이 다른 창에서 삭제됐습니다.") }
            if included { $0.groups[i].members.formUnion(keys); $0.mine.formUnion(keys) } else { $0.groups[i].members.subtract(keys) }
        }
    }
    func deleteGroup(_ group: ServiceGroup, expectedRevision: String? = nil) {
        if editCollections(expectedRevision: expectedRevision, { $0.groups.removeAll { $0.id == group.id } }), filter == group.filter { filter = "전체 서비스" }
    }
    func remoteGroup(_ filter: String) -> (descriptorID: UUID, group: GroupRecord)? {
        let parts = filter.split(separator: ":")
        guard parts.count == 4, parts[0] == "server-group", let descriptorID = UUID(uuidString: String(parts[1])),
              let owner = ServerID(String(parts[2])), let groupID = UUID(uuidString: String(parts[3])),
              remote(descriptorID)?.descriptor.pinnedServerID == owner,
              case let .loaded(snapshot)? = remoteGroupFeeds[descriptorID],
              snapshot.serverID == owner,
              let group = snapshot.groups.first(where: { $0.id == groupID }) else { return nil }
        return (descriptorID, group)
    }
    func remoteGroupFilter(_ descriptorID: UUID, _ groupID: UUID) -> String {
        guard case let .loaded(snapshot)? = remoteGroupFeeds[descriptorID] else { return "server-group:unavailable" }
        return "server-group:\(descriptorID.uuidString):\(snapshot.serverID.description):\(groupID.uuidString)"
    }
    func editRemoteGroup(_ descriptorID: UUID, _ edit: GroupEdit, expectedRevision: String? = nil) {
        if let expectedRevision, case let .loaded(current)? = remoteGroupFeeds[descriptorID], current.revision != expectedRevision {
            collectionError = "서버 그룹이 편집 창을 연 뒤 변경됐습니다. 다시 열어 확인하세요."
            return
        }
        if expectedRevision != nil, case .loaded? = remoteGroupFeeds[descriptorID] {} else if expectedRevision != nil {
            collectionError = "서버 그룹을 확인할 수 없습니다. 다시 연결해 확인하세요."
            return
        }
        if demo, case let .loaded(snapshot)? = remoteGroupFeeds[descriptorID],
           let uid = remote(descriptorID)?.hello?.server.uid {
            do {
                var value = ServiceCollections(groups: snapshot.groups.map { group in
                    ServiceGroup(id: group.id, name: group.name, members: Set(group.serviceIDs.map { "local|" + $0 }))
                })
                try ServerGroups.apply(edit, to: &value, serverID: snapshot.serverID, uid: uid)
                remoteGroupFeeds[descriptorID] = .loaded(ServerGroups.export(value, revision: ServiceCollectionStore.revision(Data(UUID().uuidString.utf8)),
                                                                          serverID: snapshot.serverID, uid: uid, sessionID: snapshot.collectorSessionID))
                collectionError = nil
            } catch { collectionError = error.localizedDescription }
            return
        }
        guard !editingRemoteGroups.contains(descriptorID),
              let remote = remote(descriptorID), remote.health == .ok,
              let hello = remote.hello, let pinned = remote.descriptor.pinnedServerID,
              pinned == hello.server.serverID,
              remote.descriptor.pinnedUserName == hello.server.userName,
              remote.descriptor.pinnedUID == hello.server.uid,
              remote.descriptor.pinnedDomain == hello.server.domain,
              let localID = currentLocalServerID, pinned != localID,
              remotes.filter({ $0.descriptor.pinnedServerID == pinned }).count == 1,
              hello.capabilities.contains("groups.edit"),
              case let .loaded(snapshot)? = remoteGroupFeeds[descriptorID],
              let channel = channel(for: descriptorID) else {
            collectionError = "서버 그룹 편집에는 연결된 서버와 확인된 신원이 필요합니다. 다시 연결한 뒤 시도하세요."
            return
        }
        editingRemoteGroups.insert(descriptorID)
        collectionError = nil
        let mutation = GroupMutation(targetServerID: pinned, targetUserName: hello.server.userName, targetUID: hello.server.uid,
                                     targetDomain: hello.server.domain, collectorSessionID: hello.collector.sessionID,
                                     expectedRevision: expectedRevision ?? snapshot.revision, edit: edit)
        Task {
            defer { editingRemoteGroups.remove(descriptorID) }
            do {
                let updated = try await channel.editGroups(mutation)
                guard isCurrentChannel(channel, for: descriptorID), self.remote(descriptorID)?.descriptor == remote.descriptor else { return }
                remoteGroupFeeds[descriptorID] = .loaded(updated)
            } catch {
                // A lost response may mean the edit reached the server. Never replay it automatically.
                guard isCurrentChannel(channel, for: descriptorID), self.remote(descriptorID)?.descriptor == remote.descriptor else { return }
                remoteGroupFeeds[descriptorID] = .failed("그룹 편집 결과를 확인하지 못했습니다. 새로고침하여 서버 상태를 확인하세요: \(error.localizedDescription)")
            }
        }
    }
    func canEditRemoteGroups(_ descriptorID: UUID) -> Bool {
        if demo, case .loaded? = remoteGroupFeeds[descriptorID] { return true }
        guard let remote = remote(descriptorID), remote.health == .ok, let hello = remote.hello,
              let pinned = remote.descriptor.pinnedServerID, pinned == hello.server.serverID,
              remote.descriptor.pinnedUserName == hello.server.userName, remote.descriptor.pinnedUID == hello.server.uid,
              remote.descriptor.pinnedDomain == hello.server.domain, let localID = currentLocalServerID, pinned != localID,
              remotes.filter({ $0.descriptor.pinnedServerID == pinned }).count == 1,
              hello.capabilities.contains("groups.edit"), case .loaded? = remoteGroupFeeds[descriptorID] else { return false }
        return !editingRemoteGroups.contains(descriptorID)
    }
}
