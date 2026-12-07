import Foundation

/// One service the chat's lookup tool can find: what the board shows for it, with the server it belongs to.
public struct ChatLookupEntry: Sendable, Equatable {
    public let id: String
    public let label: String
    public let name: String
    public let server: String
    public var facts: ExplainFacts
    /// This Mac's definition file, which the tool reads for the signature and start conditions of a match. Never shown or sent.
    public var definitionPath: String?
    public init(id: String, label: String, name: String, server: String, facts: ExplainFacts, definitionPath: String? = nil) {
        self.id = id; self.label = label; self.name = name; self.server = server; self.facts = facts; self.definitionPath = definitionPath
    }
}

/// A failed turn in one sentence a person can act on. Framework error text is never shown: it can quote the prompt.
public enum ChatFailureText {
    public static func message(for failure: ExplainFailure) -> String {
        switch failure {
        case let .unavailable(availability): availability.statusText ?? "Apple Intelligence를 지금은 사용할 수 없습니다"
        case .contextTooLong: "대화가 모델의 처리 한도를 넘어 답하지 못했습니다(오래된 대화를 줄였으니 다시 질문해 주세요)."
        case .refused: "모델이 이 질문에는 답하지 않았습니다(질문을 바꿔 다시 시도해 보세요)."
        case .unsupportedLanguage: "기기 내 모델이 한국어 답변을 지원하지 않아 답하지 못했습니다."
        case .notKorean: "모델이 한국어가 아닌 말로 답해 내용을 확인할 수 없어 표시하지 않았으니 다시 시도하세요."
        case .rateLimited: "요청이 잠시 제한되었으니 조금 뒤에 다시 시도하세요."
        case .decoding: "모델 응답을 해석하지 못했으니 다시 시도하세요."
        case .timedOut: "응답이 오래 걸려 중단했으니 다시 시도하세요."
        case .other: "답을 만들지 못했으니 다시 시도하세요."
        }
    }
}

/// A service's facts on one line, for the instructions and for the tool's answer. Every field goes through `ChatSanitizer`, and a
/// field that is not known is left out rather than guessed. The order puts what matters first, so a cut at the end loses the least.
enum ChatFactsText {
    /// `compact` leaves out the three longest fields (the evidence for the source, the signature and the start condition): what a lookup
    /// that finds several services uses, so that they all fit, each with the fields that tell them apart.
    static func line(label: String, name: String? = nil, server: String? = nil, facts: ExplainFacts, limit: Int, home: String, compact: Bool = false) -> String {
        func clean(_ text: String, _ cap: Int) -> String { ChatSanitizer.clean(text, limit: cap, home: home) }
        var parts: [String] = []
        let shownLabel = clean(label, 56)
        if let name, !name.isEmpty, name != label { parts.append("\(clean(name, 40)) (\(shownLabel))") } else { parts.append(shownLabel) }
        // Server and domain right after the name: with the label they identify the service, and the same label can exist on another server
        // or in another domain.
        if let server, !server.isEmpty { parts.append("서버 \(clean(server, 30))") }
        if !facts.domain.isEmpty { parts.append("도메인 \(clean(facts.domain, 20))") }
        var source = "출처 " + facts.sourceKind.title + (facts.manualSource ? "(직접 지정)" : "")
        if let app = facts.appName { source += " · 앱 \(clean(app, 30))" }
        parts.append(source)
        if !compact, !facts.evidence.isEmpty { parts.append("근거 \(clean(facts.evidence, 90))") }
        parts.append("상태 " + ExplainPromptBuilder.stateText(facts))
        if let termination = facts.termination { parts.append("최근 종료 " + clean(termination.summary, 60)) }
        if !compact, let signature = facts.signature { parts.append("서명 " + signature.phrase) }
        if !compact, let start = facts.definition?.line { parts.append("시작 조건 " + clean(start, 100)) }
        parts.append("TCP " + ExplainPromptBuilder.portText(facts.tcpPorts, hasPID: facts.hasPID))
        parts.append("사용량 " + ExplainPromptBuilder.usageText(facts))
        return ChatLines.cap(parts.joined(separator: " · "), limit).text
    }
}

/// The services behind the model's lookup tool, searched by part of the label, the name or the app's name. Read only: it returns
/// facts and nothing in it can start, stop or change a service.
public struct ChatServiceLookup: Sendable, Equatable {
    public static let limit = 5
    /// What the tool hands back to the model at most, so one lookup cannot fill the window.
    public static let maxOutputCharacters = 1_100
    static let lineLimit = 260

    public struct Result: Sendable, Equatable {
        public var matches: [ChatLookupEntry]
        /// All entries that matched, of which `matches` holds the first few.
        public var total: Int
    }

    public let entries: [ChatLookupEntry]
    public init(_ entries: [ChatLookupEntry]) { self.entries = entries }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
    private static let edge = CharacterSet(charactersIn: "\"'‘’“”「」()[]{}?!.,:;")
    private static func words(_ query: String) -> [String] {
        fold(query).split(whereSeparator: \.isWhitespace).map { String($0).trimmingCharacters(in: edge) }.filter { !$0.isEmpty }
    }

    /// A server's name as the model reads it, without the " (ID 1a2b3c4d)" that two servers of one name carry.
    private static func serverBaseName(_ label: String) -> String {
        let idPart = 14 // " (ID " + eight characters + ")"
        guard label.count > idPart, label.hasSuffix(")") else { return label }
        let start = label.index(label.endIndex, offsetBy: -idPart)
        return label[start...].hasPrefix(" (ID ") ? String(label[..<start]) : label
    }

    /// The entries on the server a text names. A server is named by its name (as the model reads it; the name alone also names every server
    /// of that name, whose labels carry an ID) or by the start of its ID. If some server is called exactly that, case aside, it is that
    /// server and no other: "Studio" is not also "Studio Backup". Only when no server is called that does a part of a name name every
    /// server that has it, and so does the part of the label that reads "ID 1a2b3c4d". Empty text names no server and leaves every entry.
    private func entries(onServer server: String?, home: String) -> [ChatLookupEntry] {
        guard let server else { return entries }
        let wanted = Self.fold(ChatSanitizer.clean(server, limit: 40, home: home)).trimmingCharacters(in: Self.edge)
        guard !wanted.isEmpty else { return entries }
        func isCalled(_ entry: ChatLookupEntry) -> Bool {
            let label = Self.fold(entry.server)
            return label == wanted || Self.fold(Self.serverBaseName(entry.server)) == wanted
        }
        let someServerIsCalledThat = entries.contains(where: isCalled)
        return entries.filter { entry in
            (someServerIsCalledThat ? isCalled(entry) : Self.fold(entry.server).contains(wanted)) || Self.fold(entry.id).hasPrefix(wanted)
        }
    }

    /// `server` narrows the search to one server, so that the several services of one label on several servers can be asked for one by one
    /// (the answer to a search that finds several is shortened; one match gets all its facts).
    public func search(_ query: String, server: String? = nil, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Result {
        let cleaned = ChatSanitizer.clean(query, limit: 80, home: home)
        let tokens = Self.words(cleaned)
        guard !tokens.isEmpty else { return Result(matches: [], total: 0) }
        let whole = Self.fold(cleaned).trimmingCharacters(in: Self.edge)
        let pool = entries(onServer: server, home: home)
        let haystacks = pool.map { entry in Self.fold([entry.label, entry.name, entry.facts.appName ?? ""].joined(separator: " ")) }
        var scored: [(entry: ChatLookupEntry, score: Int)] = []
        for (entry, haystack) in zip(pool, haystacks) where tokens.allSatisfy(haystack.contains) {
            let label = Self.fold(entry.label), name = Self.fold(entry.name)
            let score = label == whole || name == whole ? 0 : label.hasPrefix(whole) ? 1 : label.contains(whole) ? 2 : name.contains(whole) ? 3 : 4
            scored.append((entry, score))
        }
        if scored.isEmpty {
            // A whole sentence rarely sits inside one label. Fall back to its longer words, the best-covered entries first.
            let longWords = tokens.filter { $0.count >= 3 }
            for (entry, haystack) in zip(pool, haystacks) {
                let hits = longWords.filter(haystack.contains).count
                if hits > 0 { scored.append((entry, 10 - hits)) }
            }
        }
        let ordered = scored.sorted { left, right in
            if left.score != right.score { return left.score < right.score }
            if left.entry.facts.current != right.entry.facts.current { return left.entry.facts.current }
            return left.entry.label.localizedStandardCompare(right.entry.label) == .orderedAscending
        }
        return Result(matches: ordered.prefix(Self.limit).map(\.entry), total: ordered.count)
    }

    /// The text the model reads: a header with the count, one line of facts per service, and the one thing none of them can say.
    public func render(_ result: Result, query: String, server: String? = nil, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let name = ChatSanitizer.clean(query, limit: 80, home: home)
        let serverText = server.map { ChatSanitizer.clean($0, limit: 40, home: home) } ?? ""
        let title = serverText.isEmpty ? "‘\(name)’ 조회" : "‘\(name)’ 조회(서버 ‘\(serverText)’)"
        guard !name.isEmpty else { return "검색어가 비어 있습니다. 서비스 이름이나 label의 일부로 다시 조회하세요." }
        guard !result.matches.isEmpty else {
            return "‘\(name)’와 일치하는 서비스가 없습니다." + (serverText.isEmpty ? "" : " 서버 ‘\(serverText)’에 없거나 서버 이름·ID가 다를 수 있습니다.") + " 이 보드에 없는 서비스일 수 있으니 아는 척하지 말고 모른다고 답하세요."
        }
        // The matches with all their facts if they fit the character limit and the token limit (Korean and Chinese text takes more of the
        // window per character); if not, every match in its compact line, so that services of one label on several servers all stay in the
        // answer; only then fewer matches.
        func assemble(_ visible: Int, compact: Bool) -> String {
            var lines = [result.total > visible ? "\(title): 일치 \(result.total)개 중 \(visible)개만 표시합니다." : "\(title): 일치 \(result.total)개."]
            for entry in result.matches.prefix(visible) {
                lines.append("- " + ChatFactsText.line(label: entry.label, name: entry.name, server: entry.server, facts: entry.facts, limit: Self.lineLimit, home: home, compact: compact))
            }
            // Lines that are short of facts say how to get them: the same lookup with the server given.
            if compact, visible > 1, serverText.isEmpty { lines.append("서명·시작 조건은 server 인자로 서버를 정해 다시 조회하면 알려 줍니다.") }
            lines.append("건강 상태는 확인되지 않았습니다(모든 서비스 공통).")
            return lines.joined(separator: "\n")
        }
        func tooBig(_ candidate: String) -> Bool { candidate.count > Self.maxOutputCharacters || ChatTokenEstimate.tokens(candidate) > ChatBudget.serviceToolOutputTokens }
        var count = result.matches.count
        var text = assemble(count, compact: false)
        if tooBig(text), count > 1 { text = assemble(count, compact: true) }
        while tooBig(text), count > 1 {
            count -= 1
            text = assemble(count, compact: true)
        }
        return ChatTokenEstimate.cap(ChatLines.cap(text, Self.maxOutputCharacters).text, tokens: ChatBudget.serviceToolOutputTokens).text
    }
}
