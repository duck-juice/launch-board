import Foundation

/// What the board knows about one row it shows, reduced to what folding rows under a parent needs. The app builds one per `BoardRow`;
/// the rules below see no UI type, so they run on synthetic rows.
public struct GroupingMember: Equatable, Sendable {
    public var id: String
    /// The server the row belongs to (its descriptor ID). A parent never spans servers.
    public var serverID: UUID
    /// The key `ServiceCollections` stores the row under (`local|…` or `<server ID>|…`): how a group knows its members.
    public var memberKey: String
    public var sourceKind: ServiceSourceKind
    public var appName: String?
    /// The launchd label, for rule 3b (an unnamed installed row joining the app whose labels share its vendor prefix). nil: never adopted.
    public var label: String?
    public var state: RunState
    /// False for a row of a feed that is stale or disconnected (a last observation).
    public var current: Bool
    public var needsAttention: Bool
    public var cpuInterval: Double?
    public var cpuMean: Double?
    public var rssBytes: Double?
    public init(id: String, serverID: UUID, memberKey: String, sourceKind: ServiceSourceKind, appName: String? = nil, label: String? = nil, state: RunState, current: Bool,
                needsAttention: Bool, cpuInterval: Double? = nil, cpuMean: Double? = nil, rssBytes: Double? = nil) {
        self.id = id; self.serverID = serverID; self.memberKey = memberKey; self.sourceKind = sourceKind; self.appName = appName; self.label = label; self.state = state
        self.current = current; self.needsAttention = needsAttention; self.cpuInterval = cpuInterval; self.cpuMean = cpuMean; self.rssBytes = rssBytes
    }
}

/// A row that holds others: one installed app's services on one server, or one of the person's groups on one server.
public struct GroupingParent: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case app(name: String)
        case userGroup(id: UUID, name: String)
    }
    /// `app:<server descriptor ID>|<app name>` or `ugroup:<server descriptor ID>|<group UUID>`.
    public var id: String
    public var kind: Kind
    public var serverID: UUID
    /// The rows under it, in the order they arrived.
    public var memberIDs: [String]
    public var title: String
    /// Rule 3b: the vendor prefixes (`com.docker`) that brought unnamed rows into this app parent — each once, in the order the adopted rows
    /// arrived — and which rows came that way, so the parent can show the reason. Empty for a parent of named rows only and for a group.
    public var adoptedPrefixes: [String] = []
    public var adoptedMemberIDs: [String] = []
}

/// Where each shown row goes: under a parent, or alone. A row in several groups is under each of them and once in `rowIDs`.
public struct GroupingPlan: Equatable, Sendable {
    public var parents: [GroupingParent]
    public var looseIDs: [String]
    /// Every row once, in the order it arrived, however many parents show it. The counts the board prints are counts of these.
    public var rowIDs: [String]
}

/// Folds the rows of a list under parents (D-0026). It is a display layer over what is already decided, not new data: the evidence for an app
/// is the name the origin decision (D-0015) settled for a row it classified ‘앱이 설치함’. The one exception, in this display layer only, is rule
/// 3b (D-0028): an unnamed ‘앱이 설치함’ row may be shown under the app whose named rows share its label's vendor prefix. The row's own origin,
/// evidence and app name are never changed by it; nothing is inferred from paths.
public enum ServiceGrouping {
    public static func appParentID(server: UUID, appName: String) -> String { "app:\(server.uuidString)|\(appName)" }
    public static func groupParentID(server: UUID, group: UUID) -> String { "ugroup:\(server.uuidString)|\(group.uuidString)" }

    /// Rules, in this order:
    /// 1. Rows of different servers never share a parent.
    /// 2. A row in a group of the person goes under that group (a parent for any number of rows ≥ 1), under every group it is in.
    ///    `userGroups: false` skips this step, for a list that already is one group.
    /// 3. A row no group took, classified ‘앱이 설치함’ with an app name, joins the parent for (server, app name) — only when two or more
    ///    such rows are left. One row stays alone.
    /// 3b. A row no group took, classified ‘앱이 설치함’ **without** an app name, joins the app parent of the same server whose named rows share
    ///    its label's vendor prefix (`vendorPrefix`: the first two reverse-DNS components, `com.docker`), when exactly one app name owns that
    ///    prefix on that server. Two apps under one prefix (`com.vendor`: a browser and an updater) adopt nothing; a shared namespace
    ///    (`com.apple`, `io.github`) is no prefix. **Who owns a prefix is decided on `ownership` — every observed row of the servers, not
    ///    the rows this list shows** — so an app hidden by a group, a search or a filter still counts as the prefix's second owner (Codex
    ///    round 1, Medium 1). The app parent then folds even when it has one named row. The adopted rows and their prefixes are listed in
    ///    `adoptedMemberIDs`/`adoptedPrefixes` so the board can say why they are there. (Persona round 1, item 4; D-0028.)
    /// 4. Every other row is alone: no app name, another category, or a lone app row.
    ///
    /// `ownership`: the rows the prefix owners are read from; nil means `members` (a list that is not filtered).
    public static func plan(_ members: [GroupingMember], groups: [ServiceGroup], userGroups: Bool = true, ownership: [GroupingMember]? = nil) -> GroupingPlan {
        var parents: [GroupingParent] = []
        var position: [String: Int] = [:]
        var inGroup: Set<String> = []
        func place(_ parentID: String, kind: GroupingParent.Kind, title: String, member: GroupingMember) {
            if let index = position[parentID] { parents[index].memberIDs.append(member.id); return }
            position[parentID] = parents.count
            parents.append(GroupingParent(id: parentID, kind: kind, serverID: member.serverID, memberIDs: [member.id], title: title))
        }

        if userGroups {
            for member in members {
                for group in groups where group.members.contains(member.memberKey) {
                    place(groupParentID(server: member.serverID, group: group.id), kind: .userGroup(id: group.id, name: group.name), title: group.name, member: member)
                    inGroup.insert(member.id)
                }
            }
        }

        var apps: [String: [GroupingMember]] = [:]
        var appOrder: [String] = []
        for member in members where !inGroup.contains(member.id) {
            guard member.sourceKind == .appInstalled, let name = member.appName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let id = appParentID(server: member.serverID, appName: name)
            if apps[id] == nil { appOrder.append(id) }
            apps[id, default: []].append(member)
        }
        // Rule 3b: which app parent each (server, vendor prefix) belongs to — only when one app name owns the prefix on that server, counted on
        // every observed row (`ownership`), including rows a group took or a filter hid.
        var prefixOwner: [String: String?] = [:]   // "<server>|<prefix>" → parent ID, or nil once a second app claims it
        for row in ownership ?? members {
            guard row.sourceKind == .appInstalled, let name = row.appName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let prefix = row.label.flatMap(vendorPrefix) else { continue }
            let id = appParentID(server: row.serverID, appName: name)
            let key = "\(row.serverID.uuidString)|\(prefix)"
            if let owner = prefixOwner[key] { if owner != id { prefixOwner[key] = .some(nil) } } else { prefixOwner[key] = id }
        }
        var adopted: [String: [GroupingMember]] = [:]
        for member in members where !inGroup.contains(member.id) {
            guard member.sourceKind == .appInstalled, member.appName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                  let prefix = member.label.flatMap(vendorPrefix), let owner = prefixOwner["\(member.serverID.uuidString)|\(prefix)"], let parentID = owner else { continue }
            adopted[parentID, default: []].append(member)
        }
        var inApp: Set<String> = []
        for id in appOrder {
            guard let rows = apps[id], let name = rows[0].appName else { continue }
            let joined = adopted[id] ?? []
            guard rows.count + joined.count >= 2 else { continue }
            for row in rows { place(id, kind: .app(name: name), title: name, member: row); inApp.insert(row.id) }
            for row in joined { place(id, kind: .app(name: name), title: name, member: row); inApp.insert(row.id) }
            if !joined.isEmpty, let index = position[id] {
                var prefixes: [String] = []
                for prefix in joined.compactMap({ $0.label.flatMap(vendorPrefix) }) where !prefixes.contains(prefix) { prefixes.append(prefix) }
                parents[index].adoptedPrefixes = prefixes
                parents[index].adoptedMemberIDs = joined.map(\.id)
            }
        }

        return GroupingPlan(parents: parents, looseIDs: members.map(\.id).filter { !inGroup.contains($0) && !inApp.contains($0) }, rowIDs: members.map(\.id))
    }

    /// Namespaces many unrelated vendors publish under (a shared first two components say nothing about one app), plus vendors known to ship
    /// several products under one prefix: with only one of them installed and named, another product's unnamed helper would be folded under
    /// it (`com.microsoft.OneDriveUpdaterDaemon` under ‘Microsoft AutoUpdate’). The list is empirical; D-0028 notes the residual risk.
    public static let sharedNamespaces: Set<String> = ["com.apple", "io.github", "com.github", "org.github", "io.gitlab", "com.gitlab", "com.googlecode", "net.sourceforge", "org.gnu",
                                                       "com.microsoft", "com.adobe", "com.google"]

    /// The vendor part of a reverse-DNS label: its first two components (`com.docker` for `com.docker.vmnetd`). nil for a label with fewer than
    /// three components (`com.docker`, `docker` — nothing to separate the vendor from the service), an empty component, or a shared namespace.
    public static func vendorPrefix(_ label: String) -> String? {
        let parts = label.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        let prefix = String(parts[0]) + "." + String(parts[1])
        return sharedNamespaces.contains(prefix) ? nil : prefix
    }
}

/// What a parent row says about its children. It never adds children up into a state they do not all have: one child that is unknown or from
/// an old observation makes the parent unknown or old, and a total that lacks even one child's value has no total.
public struct GroupSummary: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        /// k rows with an unknown state (not observed).
        case unknown(Int)
        /// k rows from a stale or disconnected feed — a collection that failed shows up here.
        case stale(Int)
        /// Every row is unloaded.
        case stopped(Int)
        /// k rows are running.
        case running(Int)
    }
    public let status: Status
    public let total: Int
    public let running: Int
    /// Rows counted under ‘주의 필요’.
    public let attention: Int
    /// Sums, present only when every child has a finite value.
    public let cpuInterval: Double?
    public let cpuMean: Double?
    public let rssBytes: Double?
    /// How many children have no usable value for each total, so the tooltip of a missing total says what is missing for that column and a
    /// column that does have a total is never explained as missing (the first sample of a process has memory but no CPU yet).
    public let missingCPUInterval: Int
    public let missingCPUMean: Int
    public let missingMemory: Int

    public init(_ members: [GroupingMember]) {
        total = members.count
        running = members.filter { $0.state == .running }.count
        attention = members.filter(\.needsAttention).count
        let unknown = members.filter { $0.state == .unknown }.count
        let stale = members.filter { !$0.current }.count
        if unknown > 0 { status = .unknown(unknown) }
        else if stale > 0 { status = .stale(stale) }
        else if !members.isEmpty, members.allSatisfy({ $0.state == .stopped }) { status = .stopped(members.count) }
        else { status = .running(running) }
        func sum(_ value: KeyPath<GroupingMember, Double?>) -> (total: Double?, missing: Int) {
            let values = members.map { $0[keyPath: value] }
            let missing = values.filter { $0 == nil || !$0!.isFinite }.count
            return (missing == 0 && !values.isEmpty ? values.reduce(0) { $0 + ($1 ?? 0) } : nil, missing)
        }
        let interval = sum(\.cpuInterval), mean = sum(\.cpuMean), memory = sum(\.rssBytes)
        cpuInterval = interval.total; cpuMean = mean.total; rssBytes = memory.total
        missingCPUInterval = interval.missing; missingCPUMean = mean.missing; missingMemory = memory.missing
    }

    /// ‘실행 2/3 · 주의 1’, ‘미확인 1/3’, ‘지난 관측 3/3’, ‘정지 3/3’.
    public var badge: String { stateText + (attention > 0 ? " · 주의 \(attention)" : "") }

    /// One sentence for assistive technology: ‘Sync Studio, 서비스 3개, 실행 2/3, 주의 1’.
    public func accessibilityText(title: String) -> String {
        ([title, "서비스 \(total)개", stateText] + (attention > 0 ? ["주의 \(attention)"] : [])).joined(separator: ", ")
    }

    private var stateText: String {
        switch status {
        case let .unknown(count): "미확인 \(count)/\(total)"
        case let .stale(count): "지난 관측 \(count)/\(total)"
        case let .stopped(count): "정지 \(count)/\(total)"
        case let .running(count): "실행 \(count)/\(total)"
        }
    }
}
