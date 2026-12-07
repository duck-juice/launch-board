import Foundation

/// Where a definition problem sits, in words the model may read: one of the five folders the board scans, by the name the sidebar and the
/// board use for it (not by its path: the chat hides every absolute path outside the home folder, its own answer included, so a path would
/// come back as "[경로 생략]"), then the file's name. The folder comes from a fixed list, never from the path itself, and the file name goes
/// through `ChatSanitizer`; a folder outside the list is only "그 밖의 폴더". No path leaves this function.
public enum ChatDefinitionPlace {
    static let otherFolder = "그 밖의 폴더"
    /// In the order of `ServiceLoader.standardRoots`: this user's, the shared two, the two macOS ships.
    static let folderNames = ["내 LaunchAgents", "공용 LaunchAgents", "공용 LaunchDaemons", "macOS 기본 LaunchAgents", "macOS 기본 LaunchDaemons"]

    private static func folders(home: String) -> [String: String] {
        let roots = ServiceLoader.standardRoots(domain: "gui/0", home: URL(fileURLWithPath: home, isDirectory: true))
        return Dictionary(uniqueKeysWithValues: zip(roots.map { $0.url.path }, folderNames))
    }

    public static func text(for issue: DefinitionIssue, home: String = FileManager.default.homeDirectoryForCurrentUser.path, nameLimit: Int = 40) -> String {
        let known = folders(home: home)
        let url = URL(fileURLWithPath: issue.path)
        if issue.kind == .unreadableFolder { return known[url.path] ?? otherFolder }
        let folder = known[url.deletingLastPathComponent().path] ?? otherFolder
        let name = ChatSanitizer.clean(url.lastPathComponent, limit: nameLimit, home: home)
        return name.isEmpty ? folder : folder + "/" + name
    }
}

/// The definition-file problems behind the banner "정의 확인 필요 N개 · 빈 정의 파일 M개", as the chat can state them. Their kinds, files
/// and service IDs exist only for this Mac (the board scans no other); a remote server's snapshot carries two counts and nothing else.
public struct ChatDefinitionIssues: Sendable, Equatable {
    public struct Remote: Sendable, Equatable {
        public var name: String
        public var warnings: Int
        public var empty: Int
        public init(name: String, warnings: Int, empty: Int) { self.name = name; self.warnings = warnings; self.empty = empty }
    }

    /// Items shown in the instructions at most; the tool gives more.
    public static let maxInstructionItems = 8

    /// This Mac's problems. nil when the scope is a single remote server, which has none of this Mac's files.
    public var local: [DefinitionIssue]?
    /// Servers in scope whose counts the board has now.
    public var remotes: [Remote]
    /// Servers in scope whose counts it does not have (not connected, stale, no snapshot yet).
    public var unknownRemotes: Int
    public init(local: [DefinitionIssue]? = [], remotes: [Remote] = [], unknownRemotes: Int = 0) {
        self.local = local; self.remotes = remotes; self.unknownRemotes = unknownRemotes
    }

    public var warningCount: Int { (local ?? []).filter(\.isWarning).count }
    public var emptyCount: Int { (local ?? []).count - warningCount }

    /// Warnings before the notes about empty files, then by kind in the order the app lists them, then by place.
    public func ordered(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [DefinitionIssue] {
        let rank = Dictionary(uniqueKeysWithValues: DefinitionIssue.Kind.allCases.enumerated().map { ($1, $0) })
        return (local ?? []).map { ($0, ChatDefinitionPlace.text(for: $0, home: home)) }
            .sorted { left, right in
                if left.0.isWarning != right.0.isWarning { return left.0.isWarning }
                if left.0.kind != right.0.kind { return rank[left.0.kind, default: 0] < rank[right.0.kind, default: 0] }
                return left.1.localizedStandardCompare(right.1) == .orderedAscending
            }
            .map(\.0)
    }

    /// "파일 읽기 실패 3 · 같은 Label 중복 2": the warning kinds that occur, the most frequent first.
    func kindBreakdown(limit: Int = 4) -> String {
        let counts = Dictionary(grouping: (local ?? []).filter(\.isWarning), by: \.kind).mapValues(\.count)
        let order = DefinitionIssue.Kind.allCases.filter { counts[$0] != nil }
        let sorted = order.enumerated().sorted { counts[$0.element, default: 0] != counts[$1.element, default: 0] ? counts[$0.element, default: 0] > counts[$1.element, default: 0] : $0.offset < $1.offset }.map(\.element)
        var parts = sorted.prefix(limit).map { "\($0.rawValue) \(counts[$0, default: 0])" }
        if sorted.count > limit { parts.append("외 \(sorted.count - limit)종") }
        return parts.joined(separator: " · ")
    }

    /// Servers named one by one in the instructions and the tool at most; past that their counts are added up, so that a board with many
    /// servers cannot push the required lines out of the 1,800 characters.
    static let namedRemotes = 2

    /// "Studio 확인 필요 2개·빈 정의 파일 0개, Lab …", or for more servers than `namedRemotes` one total ("원격 5대 합계 …").
    func remoteCounts(home: String) -> String {
        if remotes.count <= Self.namedRemotes {
            return remotes.map { "\(ChatSanitizer.clean($0.name, limit: 20, home: home)) 확인 필요 \($0.warnings)개·빈 정의 파일 \($0.empty)개" }.joined(separator: ", ")
        }
        return "원격 \(remotes.count)대 합계 확인 필요 \(remotes.reduce(0) { $0 + $1.warnings })개·빈 정의 파일 \(remotes.reduce(0) { $0 + $1.empty })개"
    }

    /// The counts line of the instructions. It always carries the numbers the banner shows, the kinds, and where they were counted.
    func summaryLine(shown: Int, total: Int, home: String) -> String {
        var parts: [String] = []
        if local != nil {
            var text = warningCount == 0 ? "정의 확인 필요 없음" : "정의 확인 필요 \(warningCount)개(\(kindBreakdown()))"
            if emptyCount > 0 { text += " · 빈 정의 파일 \(emptyCount)개" }
            parts.append(text)
        }
        if !remotes.isEmpty { parts.append("원격은 개수만: " + remoteCounts(home: home)) }
        if unknownRemotes > 0 { parts.append("원격 \(unknownRemotes)대는 확인하지 못함") }
        var line = "- 정의 파일 문제(서비스 실행 실패와 별개): " + parts.joined(separator: " · ")
        if local != nil, remotes.isEmpty, unknownRemotes == 0 { line += " (이 Mac만)" }
        else if local != nil, !remotes.isEmpty || unknownRemotes > 0 { line += ". 파일·종류는 이 Mac만 압니다" }
        if shown < total { line += ". 항목은 \(shown)건만 아래에 적었습니다" }
        return line + (shown > 0 ? ":" : "")
    }

    /// One problem in a line: its kind, where it is and, when it has one, the service it concerns.
    func itemText(_ issue: DefinitionIssue, home: String) -> String {
        var line = "\(issue.kind.rawValue) · " + ChatDefinitionPlace.text(for: issue, home: home)
        if let id = issue.serviceID { line += " · " + ChatSanitizer.clean(id, limit: 56, home: home) }
        return line
    }

    /// The summary and the first `shown` of `all` (this value's problems in `ordered` order), for the instructions.
    func lines(shown: Int, of all: [DefinitionIssue], home: String) -> [String] {
        let count = min(shown, all.count)
        return [summaryLine(shown: count, total: all.count, home: home)] + all.prefix(count).map { "  " + itemText($0, home: home) }
    }
}

/// The problems behind the model's `lookupDefinitionIssues` tool, optionally narrowed by a kind (part of its name) and a text (part of
/// the file name or the service ID). Read only. A problem is told by kind, folder, file name, service ID and the app's own message about
/// it; a path never is.
public struct ChatDefinitionIssueLookup: Sendable, Equatable {
    public static let limit = 10
    /// What the tool hands back to the model at most, as for the service lookup.
    public static let maxOutputCharacters = 1_100

    public struct Result: Sendable, Equatable {
        public var matches: [DefinitionIssue]
        /// Every problem that matched; `matches` holds the first few.
        public var total: Int
        /// The kind text named a kind the board does not have.
        public var unknownKind: Bool
    }

    public let issues: ChatDefinitionIssues
    public init(_ issues: ChatDefinitionIssues = ChatDefinitionIssues()) { self.issues = issues }

    private static func fold(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    /// Kinds a text names: part of a kind's name, or the two groups the banner uses.
    private static func kinds(named text: String) -> Set<DefinitionIssue.Kind>? {
        let wanted = fold(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        var found = Set(DefinitionIssue.Kind.allCases.filter { fold($0.rawValue).contains(wanted) || wanted.contains(fold($0.rawValue)) })
        if ["확인 필요", "확인필요", "경고", "warning"].contains(where: wanted.contains) { found.formUnion(DefinitionIssue.Kind.allCases.filter { $0 != .emptyDefinition }) }
        if ["빈 정의", "빈 파일", "안내", "empty"].contains(where: wanted.contains) { found.insert(.emptyDefinition) }
        return found
    }

    public func search(kind: String?, query: String?, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Result {
        let ordered = issues.ordered(home: home)
        let kindText = kind.map { ChatSanitizer.clean($0, limit: 40, home: home) } ?? ""
        let queryText = query.map { ChatSanitizer.clean($0, limit: 80, home: home) } ?? ""
        var pool = ordered
        var unknown = false
        if let named = Self.kinds(named: kindText) {
            if named.isEmpty { unknown = true; pool = [] } else { pool = pool.filter { named.contains($0.kind) } }
        }
        let words = Self.fold(queryText).split(whereSeparator: \.isWhitespace).map(String.init)
        if !words.isEmpty {
            pool = pool.filter { issue in
                let haystack = Self.fold(ChatDefinitionPlace.text(for: issue, home: home) + " " + (issue.serviceID ?? ""))
                return words.allSatisfy(haystack.contains)
            }
        }
        return Result(matches: Array(pool.prefix(Self.limit)), total: pool.count, unknownKind: unknown)
    }

    /// The text the model reads: the counts, one line per problem, what each kind means in the app's words, and what none of this says.
    public func render(_ result: Result, kind: String?, query: String?, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        var head = "정의 파일 문제 조회"
        let kindText = kind.map { ChatSanitizer.clean($0, limit: 40, home: home) } ?? "", queryText = query.map { ChatSanitizer.clean($0, limit: 80, home: home) } ?? ""
        if !kindText.isEmpty || !queryText.isEmpty { head += "(" + [kindText, queryText].filter { !$0.isEmpty }.map { "‘\($0)’" }.joined(separator: ", ") + ")" }
        guard issues.local != nil else {
            return head + ": 이 범위는 원격 서버라 이 Mac의 정의 파일 정보가 없습니다. " + remoteLine(home: home) + " 파일·종류는 알 수 없다고 답하세요."
        }
        var tail: [String] = []
        if !issues.remotes.isEmpty || issues.unknownRemotes > 0 { tail.append(remoteLine(home: home)) }
        tail.append("파일을 고치거나 지우는 기능은 없습니다. 정의 파일 문제는 서비스 실행 실패와 별개입니다.")
        let counts = "정의 확인 필요 \(issues.warningCount)개 · 빈 정의 파일 \(issues.emptyCount)개(이 Mac)"
        if result.unknownKind {
            let present = DefinitionIssue.Kind.allCases.filter { kind in issues.local?.contains { $0.kind == kind } ?? false }.map(\.rawValue)
            return Self.fit(([head + ": ‘\(kindText)’라는 종류는 없습니다. " + counts + ". 있는 종류: " + (present.isEmpty ? "없음" : present.joined(separator: ", "))] + tail).joined(separator: "\n"))
        }
        if result.matches.isEmpty {
            let none = issues.local?.isEmpty == true ? "이 Mac에는 정의 파일 문제가 없습니다." : "조건에 맞는 문제가 없습니다."
            return Self.fit(([head + ": " + none + " " + counts + "."] + tail).joined(separator: "\n"))
        }

        func assemble(_ shown: Int) -> String {
            let items = result.matches.prefix(shown)
            var lines = [head + ": " + counts + (result.total > shown ? ". 조건에 맞는 \(result.total)개 중 \(shown)개만 표시합니다." : ". 조건에 맞는 \(result.total)개를 모두 표시합니다.")]
            lines += items.map { "- " + issues.itemText($0, home: home) }
            let shownKinds = DefinitionIssue.Kind.allCases.filter { kind in items.contains { $0.kind == kind } }
            for kind in shownKinds { lines.append("· \(kind.rawValue): " + DefinitionIssue(kind: kind, path: "").message) }
            return (lines + tail).joined(separator: "\n")
        }
        var shown = result.matches.count
        var text = assemble(shown)
        while text.count > Self.maxOutputCharacters || ChatTokenEstimate.tokens(text) > ChatBudget.issueToolOutputTokens, shown > 1 {
            shown -= 1
            text = assemble(shown)
        }
        return Self.fit(text)
    }

    /// The character limit, then the estimated-token limit (Korean and Chinese file names take more of the window per character).
    private static func fit(_ text: String) -> String {
        ChatTokenEstimate.cap(ChatLines.cap(text, maxOutputCharacters).text, tokens: ChatBudget.issueToolOutputTokens).text
    }

    private func remoteLine(home: String) -> String {
        var parts = issues.remotes.isEmpty ? [] : [issues.remoteCounts(home: home)]
        if issues.unknownRemotes > 0 { parts.append("원격 \(issues.unknownRemotes)대는 확인하지 못함") }
        return parts.isEmpty ? "" : "원격 서버는 개수만 있습니다: " + parts.joined(separator: ", ") + "."
    }
}
