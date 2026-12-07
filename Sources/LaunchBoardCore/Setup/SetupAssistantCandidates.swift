import Foundation

// The service setup assistant (D-0025): which services the sheet offers, in what order, and in what batches the model sees them.
// Pure and synchronous apart from `SetupLocalFacts.read`, so each rule has a test. Nothing here changes a list: choosing is the person's.

/// Names only: where a local service's program lives and which folder its definition sits in. A path never leaves this type whole.
public struct SetupLocalFacts: Sendable, Equatable {
    /// The program's file name (the script's, for an interpreter), e.g. `sync-worker`.
    public var program: String?
    /// The interpreter running the script, e.g. `python3`.
    public var interpreter: String?
    /// Where the program is, down to the home folder or the top-level folder only: `~`, `/opt/homebrew`, `/usr/local`, `/Applications`.
    public var programRoot: String?
    /// How many folders lie between that root and the program's own name; 0 when it sits directly under the root.
    public var programDepth: Int
    /// The folder holding the definition: one of the standard launchd folders, else `…/<folder name>`.
    public var definitionFolder: String?

    public init(program: String? = nil, interpreter: String? = nil, programRoot: String? = nil, programDepth: Int = 0, definitionFolder: String? = nil) {
        self.program = program; self.interpreter = interpreter; self.programRoot = programRoot; self.programDepth = programDepth; self.definitionFolder = definitionFolder
    }

    /// The folder as the model is told it: a name with no slash, because a text that looks like an absolute path is hidden by `ChatSanitizer`
    /// (and `/Library/LaunchDaemons` is one). The sheet shows `definitionFolder` itself.
    public var definitionFolderName: String? {
        guard let definitionFolder else { return nil }
        switch definitionFolder {
        case "~/Library/LaunchAgents": return "사용자 LaunchAgents"
        case "/Library/LaunchAgents": return "공용 LaunchAgents"
        case "/Library/LaunchDaemons": return "공용 LaunchDaemons"
        case "/System/Library/LaunchAgents": return "macOS LaunchAgents"
        case "/System/Library/LaunchDaemons": return "macOS LaunchDaemons"
        default: return definitionFolder.hasPrefix("…/") ? "다른 폴더(\(definitionFolder.dropFirst(2)))" : nil
        }
    }

    /// `~/…/sync-worker`: the root, an ellipsis for what lies between, and the program's name. Nil when the program is not known.
    public var programLocation: String? {
        guard let program else { return nil }
        guard let programRoot else { return program }
        return programRoot + (programDepth > 0 ? "/…/" : "/") + program
    }

    static let standardFolders = ["/Library/LaunchAgents", "/Library/LaunchDaemons", "/System/Library/LaunchAgents", "/System/Library/LaunchDaemons"]

    /// The top-level place a path is in. The home folder and the two package-manager prefixes are named whole; any other path by its first folder.
    static func root(of path: String, home: String) -> (name: String, depth: Int)? {
        guard path.hasPrefix("/") else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = components.first else { return nil }
        let homeComponents = home.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if !homeComponents.isEmpty, components.count > homeComponents.count, Array(components.prefix(homeComponents.count)) == homeComponents {
            return ("~", components.count - homeComponents.count - 1)
        }
        for prefix in [["opt", "homebrew"], ["usr", "local"]] where components.count > prefix.count && Array(components.prefix(prefix.count)) == prefix {
            return ("/" + prefix.joined(separator: "/"), max(0, components.count - prefix.count - 1))
        }
        return ("/" + first, max(0, components.count - 2))
    }

    static func folder(of definitionPath: String, home: String) -> String? {
        let parent = (definitionPath as NSString).deletingLastPathComponent
        guard parent.hasPrefix("/") else { return nil }
        if standardFolders.contains(parent) { return parent }
        if !home.isEmpty, parent == home + "/Library/LaunchAgents" { return "~/Library/LaunchAgents" }
        // Another folder (an app's bundle, a project): its own name and no more.
        let name = (parent as NSString).lastPathComponent
        return ServiceProvenance.displayName(name).map { "…/" + $0 }
    }

    /// Reads this Mac's definition of a service and keeps only names. `plist` is the parsed definition when the caller has it.
    public static func make(definitionPath: String?, plist: [String: Any]?, label: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                            inspector: ProvenanceInspecting = SystemProvenanceInspector()) -> SetupLocalFacts {
        guard let definitionPath else { return SetupLocalFacts() }
        var facts = SetupLocalFacts(definitionFolder: folder(of: definitionPath, home: home))
        guard let plist else { return facts }
        let target = ServiceProvenanceClassifier.launchTarget(DefinitionFacts(label: label, path: definitionPath, plist: plist), environment: inspector)
        // An interpreter's own name says little; the script it runs is the program, and the interpreter is kept beside it.
        let subject = target.interpreter != nil ? (target.script ?? target.relativeScript) : target.executable
        if let subject {
            facts.program = ServiceProvenance.displayName((subject as NSString).lastPathComponent)
            if let place = root(of: subject, home: home) { facts.programRoot = place.name; facts.programDepth = place.depth }
        }
        facts.interpreter = target.interpreter
        return facts
    }

    /// Reads the definition file at `definitionPath` (bounded, no symlinks) and returns the names in it.
    public static func read(definitionPath: String?, home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                            inspector: ProvenanceInspecting = SystemProvenanceInspector()) -> SetupLocalFacts {
        guard let definitionPath else { return SetupLocalFacts() }
        guard case let .definition(plist, label) = DefinitionReader.read(URL(fileURLWithPath: definitionPath)) else {
            return make(definitionPath: definitionPath, plist: nil, label: "", home: home, inspector: inspector)
        }
        return make(definitionPath: definitionPath, plist: plist, label: label, home: home, inspector: inspector)
    }
}

/// One service as the setup sheet knows it: what the board already holds about the row, no more. The definition's path stays in the app;
/// the model and the detail pane get the names in `local`.
public struct SetupCandidate: Sendable, Equatable, Identifiable {
    public var id: String { key }
    /// Where `ServiceCollections.mine` and `.dismissed` remember it: `local|gui/501/label`, or `<server ID>|gui/501/label`.
    public var key: String
    public var label: String
    /// What the table shows (the label, but for demo rows).
    public var name: String
    public var domain: String
    public var serverName: String
    public var isLocalServer: Bool
    public var kind: ServiceSourceKind
    public var homebrew: Bool
    public var appName: String?
    public var evidence: String
    public var state: RunState
    public var termination: Termination?
    public var hasPID: Bool
    /// nil: not observable. Empty: observed, none listening.
    public var ports: [Int]?
    /// False for the last observation of a server that is not answering now.
    public var current: Bool
    /// This Mac's definition file. Not sent anywhere; `local` holds what may be.
    public var definitionPath: String?
    public var local: SetupLocalFacts?

    public init(key: String, label: String, name: String? = nil, domain: String = "gui/501", serverName: String = "이 Mac", isLocalServer: Bool = true,
                kind: ServiceSourceKind, homebrew: Bool = false, appName: String? = nil, evidence: String = "", state: RunState = .unknown,
                termination: Termination? = nil, hasPID: Bool = false, ports: [Int]? = nil, current: Bool = true, definitionPath: String? = nil, local: SetupLocalFacts? = nil) {
        self.key = key; self.label = label; self.name = name ?? label; self.domain = domain; self.serverName = serverName; self.isLocalServer = isLocalServer
        self.kind = kind; self.homebrew = homebrew; self.appName = appName; self.evidence = evidence; self.state = state; self.termination = termination
        self.hasPID = hasPID; self.ports = ports; self.current = current; self.definitionPath = definitionPath; self.local = local
    }
}

extension SetupCandidate {
    /// The part of `key` before the first `|`: `local`, or the server's ID. Tells servers apart whatever they are called.
    public var serverToken: String {
        guard let bar = key.firstIndex(of: "|") else { return key }
        return String(key[..<bar])
    }

    /// What the detail pane says about listening ports. A service that was not observed (a system-domain definition) has no PID because
    /// nothing was looked at, which is not "not running": that is checked first.
    public var portDetail: String {
        if state == .unknown { return "확인할 수 없음" }
        guard hasPID else { return "실행 중이 아님" }
        guard let ports else { return "확인할 수 없음" }
        return ports.isEmpty ? "관측된 포트 없음" : ports.map(String.init).joined(separator: ", ")
    }

    /// What an explanation was made from: the source, the state (with how it ended), whether it runs and what it listens on. A note whose
    /// service now has another fingerprint describes a service that is not this one any more, so it is dropped, not shown.
    public var fingerprint: String {
        [kind.rawValue, homebrew ? "brew" : "", appName ?? "", state.rawValue, termination.map(\.summary) ?? "", hasPID ? "pid" : "",
         ports.map { $0.map(String.init).joined(separator: ",") } ?? "?"].joined(separator: "|")
    }
}

/// What the sheet lists, in the order it lists it.
public struct SetupSelection: Sendable, Equatable {
    /// Offered now: a current observation, not mine, not dismissed. Source sections in order, then by name.
    public var candidates: [SetupCandidate]
    /// Dismissed earlier ("다음에 묻지 않기"); listed only when the person asks to see them again.
    public var skipped: [SetupCandidate]
    /// The last observation of a server that is not answering. Shown with that note and never offered, checked or sent to the model.
    public var disconnected: [SetupCandidate]

    public init(candidates: [SetupCandidate] = [], skipped: [SetupCandidate] = [], disconnected: [SetupCandidate] = []) {
        self.candidates = candidates; self.skipped = skipped; self.disconnected = disconnected
    }
    public var isEmpty: Bool { candidates.isEmpty && skipped.isEmpty && disconnected.isEmpty }
}

public enum SetupCandidates {
    /// The source sections of the sheet, in order. macOS's own services are not among them.
    public static let sections: [ServiceSourceKind] = [.launched, .appInstalled, .unclassified]

    /// Whether a service of this source can be offered. Homebrew services and definitions of unsigned executables in the LaunchAgents
    /// folders are not extra cases: the source rules (D-0015) already class them as launched by the person, so they arrive by their kind.
    /// What stays out is what macOS itself ships, and that includes a service the person marked as macOS's by hand.
    public static func isOffered(kind: ServiceSourceKind) -> Bool { sections.contains(kind) }

    /// Splits `rows` (every service of the server scope) into what is offered, what was dismissed and what is shown only as not connected.
    /// Order is stable: source section, then name (numbers by value), then server, then key.
    public static func select(_ rows: [SetupCandidate], mine: Set<String>, dismissed: Set<String>) -> SetupSelection {
        func ordered(_ items: [SetupCandidate]) -> [SetupCandidate] {
            items.sorted { a, b in
                if a.kind.rank != b.kind.rank { return a.kind.rank < b.kind.rank }
                let byName = a.name.localizedStandardCompare(b.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                if a.serverName != b.serverName { return a.serverName.localizedStandardCompare(b.serverName) == .orderedAscending }
                return a.key < b.key
            }
        }
        var offered: [SetupCandidate] = [], skipped: [SetupCandidate] = [], disconnected: [SetupCandidate] = []
        var seen = Set<String>()
        for row in rows where isOffered(kind: row.kind) && !mine.contains(row.key) && seen.insert(row.key).inserted {
            if !row.current { disconnected.append(row) }
            else if dismissed.contains(row.key) { skipped.append(row) }
            else { offered.append(row) }
        }
        return SetupSelection(candidates: ordered(offered), skipped: ordered(skipped), disconnected: ordered(disconnected))
    }
}

extension SetupCandidates {
    /// The name to show for each server (by `serverToken`). Two servers may share a name (the settings do not forbid it); then each gets
    /// "서버 1", "서버 2" after it, in a fixed order (this Mac first, then by token). That is a number of the list, not the server's ID.
    public static func serverTitles(_ rows: [SetupCandidate]) -> [String: String] {
        var namesByToken: [String: String] = [:]
        for row in rows where namesByToken[row.serverToken] == nil { namesByToken[row.serverToken] = row.serverName }
        var titles: [String: String] = [:]
        for (name, group) in Dictionary(grouping: namesByToken.keys, by: { namesByToken[$0] ?? "" }) {
            guard group.count > 1 else { titles[group[0]] = name; continue }
            let ordered = group.sorted { a, b in a == "local" ? b != "local" : (b == "local" ? false : a < b) }
            for (index, token) in ordered.enumerated() { titles[token] = "\(name) (서버 \(index + 1))" }
        }
        return titles
    }
}

/// What the board knows about whether the lists of this scope are observed, so an empty sheet can say "nothing more to find" only when that
/// is what was seen, and "cannot tell" when a server did not answer.
public struct SetupObservation: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        /// A current observation.
        case fresh
        /// The first observation of this Mac is not in yet.
        case loading
        /// Rows exist but are an old observation (the server stopped answering, or its collector reports a failed collection).
        case lastObservation(String)
        /// No observation at all (never connected, not trusted yet, an error).
        case unavailable(String)
    }
    public struct Source: Sendable, Equatable {
        public var name: String
        public var status: Status
        public init(name: String, status: Status) { self.name = name; self.status = status }
    }

    public var loading: Bool
    /// One sentence for each server of the scope whose list is not a current, complete observation.
    public var problems: [String]
    public init(loading: Bool = false, problems: [String] = []) { self.loading = loading; self.problems = problems }

    public static func summarize(_ sources: [Source]) -> SetupObservation {
        var observation = SetupObservation()
        for source in sources {
            switch source.status {
            case .fresh: break
            case .loading: observation.loading = true
            case let .lastObservation(detail): observation.problems.append("\(source.name): \(detail) — 지난 관측만 있어 현재 목록이 아닐 수 있습니다")
            case let .unavailable(detail): observation.problems.append("\(source.name): \(detail) — 서비스 목록을 확인하지 못했습니다")
            }
        }
        return observation
    }
}

public enum SetupBatching {
    /// Ten services to a request. It is fixed: when ten no longer fit the model's window this number goes down, not the batch by guesswork.
    public static let size = 10

    /// The fixed rule for a batch the model's window cannot take: two halves, the first one the larger (10 → 5 + 5, 5 → 3 + 2). Nil for a
    /// batch of one, which has nothing left to halve.
    public static func halves(_ batch: [SetupCandidate]) -> ([SetupCandidate], [SetupCandidate])? {
        guard batch.count > 1 else { return nil }
        let middle = (batch.count + 1) / 2
        return (Array(batch[..<middle]), Array(batch[middle...]))
    }

    public static func batches(_ items: [SetupCandidate], size: Int = SetupBatching.size) -> [[SetupCandidate]] {
        guard size > 0 else { return [] }
        return stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
    }
}
