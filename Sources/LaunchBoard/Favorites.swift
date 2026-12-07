import Foundation
import LaunchBoardCore

/// Favorites keyed by server-scoped `ServiceKey.id`.
///
/// The MVP stored local favorites as bare `Service.id` strings ("gui/501/x") under `favorites`. That key is never rewritten
/// or deleted after migration, so it stays as a backup. Until the local server ID is known (no collector yet), local rows
/// keep reading and writing the legacy set; once a collector reports the local `ServerID`, the legacy set is copied once into
/// server-scoped keys and the legacy key is frozen.
struct FavoriteStore: Equatable {
    static let legacyKey = "favorites"
    static let key = "serviceKeyFavorites"
    static let migratedKey = "favoritesMigratedToServerID"

    private(set) var keys: Set<String>
    private(set) var legacy: Set<String>
    /// Local server the legacy set was migrated to, or nil while it has not been migrated.
    private(set) var migratedTo: ServerID?

    init(keys: Set<String> = [], legacy: Set<String> = [], migratedTo: ServerID? = nil) {
        self.keys = keys; self.legacy = legacy; self.migratedTo = migratedTo
    }
    init(defaults: UserDefaults) {
        self.init(keys: Set(defaults.stringArray(forKey: Self.key) ?? []),
                  legacy: Set(defaults.stringArray(forKey: Self.legacyKey) ?? []),
                  migratedTo: defaults.string(forKey: Self.migratedKey).flatMap(ServerID.init))
    }
    /// Writes only the server-scoped set and the migration marker; the legacy key is written only before migration.
    func save(to defaults: UserDefaults) {
        defaults.set(keys.sorted(), forKey: Self.key)
        if let migratedTo { defaults.set(migratedTo.description, forKey: Self.migratedKey) }
        else { defaults.set(legacy.sorted(), forKey: Self.legacyKey) }
    }

    /// Copies legacy entries to `local` exactly once. Entries that are not valid service IDs are skipped, not guessed.
    /// Returns the number of favorites added.
    @discardableResult
    mutating func migrate(localServerID local: ServerID) -> Int {
        guard migratedTo == nil else { return 0 }
        let added = legacy.compactMap { ServiceKey(serverID: local, serviceID: $0)?.id }.filter { !keys.contains($0) }
        keys.formUnion(added)
        migratedTo = local
        return added.count
    }

    /// Moves server-scoped favorites from one server ID to another. Used only for this Mac when its collector identity
    /// changes (reinstalled collector, same account), so favorites are not orphaned. Returns the number moved.
    @discardableResult
    mutating func remap(from old: ServerID, to new: ServerID) -> Int {
        guard old != new else { return 0 }
        let prefix = old.description + "|"
        let moved = keys.filter { $0.hasPrefix(prefix) }
        keys.subtract(moved)
        keys.formUnion(moved.map { new.description + "|" + $0.dropFirst(prefix.count) })
        if migratedTo == old { migratedTo = new }
        return moved.count
    }

    /// `serverID` nil means a local row whose server ID is still unknown.
    func contains(serviceID: String, serverID: ServerID?) -> Bool {
        guard let serverID else { return migratedTo == nil && legacy.contains(serviceID) }
        return keys.contains(ServiceKey(serverID: serverID, serviceID: serviceID)?.id ?? serverID.description + "|" + serviceID)
    }
    mutating func toggle(serviceID: String, serverID: ServerID?) {
        guard let serverID else {
            // Only reachable before migration; afterwards every local row has the migrated server ID.
            if legacy.contains(serviceID) { legacy.remove(serviceID) } else { legacy.insert(serviceID) }
            return
        }
        let key = ServiceKey(serverID: serverID, serviceID: serviceID)?.id ?? serverID.description + "|" + serviceID
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
    }
}
