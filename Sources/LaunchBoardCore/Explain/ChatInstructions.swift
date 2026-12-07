import Foundation

/// What the person has selected on the board, which "이것" and "이 서비스" in a question mean: up to five services (label, name, source,
/// state) or one server. `total` keeps the real number, which the chip above the conversation shows.
public struct ChatSelection: Sendable, Equatable {
    public static let maxItems = 5

    public struct Item: Sendable, Equatable {
        public var label: String
        public var name: String
        public var sourceKind: ServiceSourceKind
        public var state: RunState
        /// False when the feed behind the row is not current; the state is then the last observation.
        public var current: Bool
        /// Which service this is when the same label exists more than once: the launchd domain ("gui/501", "system") and the server it
        /// is on ("이 Mac" for this Mac, a remote server's name otherwise). Empty only for an item built without them (older callers).
        public var domain: String
        public var server: String
        public init(label: String, name: String, sourceKind: ServiceSourceKind, state: RunState, current: Bool = true, domain: String = "", server: String = "") {
            self.label = label; self.name = name; self.sourceKind = sourceKind; self.state = state; self.current = current
            self.domain = domain; self.server = server
        }
    }

    public private(set) var items: [Item]
    public private(set) var total: Int
    /// A server (not a service) is selected in the sidebar. The chip over the conversation shows this name.
    public var serverName: String?
    /// The server's name as the model reads it: the same label the services of that server carry in the selection and in the lookup, which
    /// has the first eight characters of the server's ID when another server has the same name. The chip does not need it. Without one the
    /// model is given `serverName`.
    public var serverLabel: String?

    public init(items: [Item] = [], total: Int? = nil, serverName: String? = nil, serverLabel: String? = nil) {
        self.items = Array(items.prefix(Self.maxItems))
        self.total = max(total ?? items.count, self.items.count)
        self.serverName = serverName
        self.serverLabel = serverLabel
    }

    public var isEmpty: Bool { items.isEmpty && serverName == nil }

    /// The chip over the conversation: the service, how many, or the server.
    public var chipText: String {
        if let serverName { return "선택: \(serverName) (서버)" }
        if total == 1, let only = items.first { return "선택: \(only.name)" }
        if total > 1 { return "선택: \(total)개" }
        return "선택한 항목 없음"
    }

    /// The selection clause of the instructions, fullest first. Each next entry is shorter, and the last is the least that still tells the
    /// model what "이것" is: one compact item (a list of several keeps its first item and the count of the rest), so the clause can give way
    /// to the other facts without ever leaving the model blind to the selection. Nothing selected is a line of its own.
    func instructionVariants(selected: ExplainFacts?, home: String) -> [String] {
        func clean(_ text: String, _ cap: Int) -> String { ChatSanitizer.clean(text, limit: cap, home: home) }
        // The server and the domain come first inside the parentheses: they are what tells two services of the same label apart.
        func compact(_ label: String, _ name: String, _ kind: ServiceSourceKind, _ state: RunState, _ current: Bool, server: String = "", domain: String = "") -> String {
            let shownLabel = clean(label, 44)
            let named = !name.isEmpty && name != label ? "\(clean(name, 24)) " : ""
            let place = [server.isEmpty ? nil : "서버 " + clean(server, 30), domain.isEmpty ? nil : clean(domain, 20)].compactMap { $0 }
            return "\(named)\(shownLabel) (\((place + ["\(kind.title), \(state.rawValue)\(current ? "" : ", 지난 관측")"]).joined(separator: " · ")))"
        }
        func compactItem(_ item: Item) -> String { compact(item.label, item.name, item.sourceKind, item.state, item.current, server: item.server, domain: item.domain) }
        if let serverName {
            return ["- 현재 선택: 서비스가 아니라 서버 ‘\(clean(serverLabel ?? serverName, 30))’입니다(‘이것’은 이 서버를 가리킬 수 있습니다)"]
        }
        // An older caller passes only the facts of one service; they stand for a selection of one.
        let single = items.count == 1 && total == 1 ? items.first : nil
        if items.isEmpty, let selected {
            return ["- 현재 선택한 서비스: " + ChatFactsText.line(label: selected.label, facts: selected, limit: 380, home: home),
                    "- 현재 선택한 서비스: " + compact(selected.label, "", selected.sourceKind, selected.state, selected.current)]
        }
        if let single {
            var variants: [String] = []
            if let selected {
                variants.append("- 현재 선택한 서비스: " + ChatFactsText.line(label: selected.label, name: single.name, server: single.server, facts: selected, limit: 380, home: home))
            }
            variants.append("- 현재 선택한 서비스: " + compactItem(single))
            return variants
        }
        // Nothing selected: no clause at all. A line saying so, and a rule telling the model what to answer then, were both echoed as an
        // opening ("현재 선택한 서비스가 없습니다") or as a refusal to questions that had nothing to do with the selection (real-model runs).
        guard !items.isEmpty else { return [""] }
        return stride(from: items.count, through: 1, by: -1).map { shown in
            let list = items.prefix(shown).map { compactItem($0) }.joined(separator: "; ")
            return "- 현재 선택한 서비스 \(total)개(‘이것’은 이 항목들): " + list + (total > shown ? " 외 \(total - shown)개" : "")
        }
    }
}

/// The board as the chat sees it when a request is made: how many services, how they split by source, which ones need a look.
public struct ChatBoardSnapshot: Sendable, Equatable {
    public var scopeName: String
    public var serviceCount: Int
    public var sourceCounts: [ServiceSourceKind: Int]
    public var attention: AttentionSelection
    /// The definition-file problems the banner counts, apart from the services that need attention.
    public var definitionIssues: ChatDefinitionIssues
    /// What "이것" means: the services or the server selected on the board.
    public var selection: ChatSelection
    public init(scopeName: String, serviceCount: Int, sourceCounts: [ServiceSourceKind: Int], attention: AttentionSelection,
                definitionIssues: ChatDefinitionIssues = ChatDefinitionIssues(), selection: ChatSelection = ChatSelection()) {
        self.scopeName = scopeName; self.serviceCount = serviceCount; self.sourceCounts = sourceCounts; self.attention = attention
        self.definitionIssues = definitionIssues; self.selection = selection
    }
}

/// The session's instructions: fixed rules, then the board's facts. They stay within `maxCharacters` because the on-device window is
/// about 4k tokens and the history, the tool and the answer must fit in what they leave. When the facts do not fit, the definition
/// selection clause gives way first (down to one compact item, never to nothing), then the definition problems listed one by one (from
/// the end; their counts line stays whatever happens), then the list of services needing attention (from the end).
public enum ChatInstructionsBuilder {
    public static let maxCharacters = 1_800
    static let attentionLabelLimit = 56

    public static let rules = """
    당신은 Launch Board 앱 안의 도우미입니다. 이 Mac의 launchd 서비스 보드를 보는 사람의 질문에 한국어 존댓말로 5문장 이내로 답합니다.
    규칙:
    - 아래 '보드 사실'과 서비스 조회 도구가 돌려준 사실만 근거로 씁니다. 사실에 없으면 추측하지 말고 모른다고 답합니다.
    - 특정 서비스를 물으면 서비스 조회 도구로 먼저 확인합니다. 도구는 조회만 하며 서비스를 시작·중지할 수 없습니다.
    - 서비스 개수·출처별 개수·주의가 필요한 서비스·정의 파일 문제의 개수와 종류는 '보드 사실'에 있으니 도구 없이 바로 답합니다. 번호 표시(S1 등)는 말하지 않고 이름(label)만 씁니다.
    - 정의 파일 문제는 주의가 필요한 서비스와 따로 셉니다. 어떤 파일인지는 목록에 없으면 정의 문제 조회 도구로 확인합니다. 이 도구도 조회만 합니다.
    - 사용자가 ‘이것’·‘이 서비스’라고 하면 '현재 선택한 서비스' 항목을 뜻합니다.
    - 건강 상태는 확인되지 않았습니다. '정상', '안전', '문제 없음', '지워도·꺼도 됨'처럼 단정하지 않습니다.
    - 파일 경로, 환경변수, 비밀값은 쓰지 않습니다. 모든 데이터는 이 Mac 밖으로 나가지 않습니다.
    """

    public static func instructions(board: ChatBoardSnapshot, selected: ExplainFacts?, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        func clean(_ text: String, _ cap: Int) -> String { ChatSanitizer.clean(text, limit: cap, home: home) }
        var lines = [rules, "보드 사실:"]
        lines.append("- 범위: \(clean(board.scopeName, 24)) · 서비스 총 \(board.serviceCount)개")
        lines.append("- 출처 분류: " + ServiceSourceKind.allCases.map { "\($0.title) \(board.sourceCounts[$0, default: 0])" }.joined(separator: " · "))
        let selection = board.attention
        let tail: String
        if selection.candidateCount == 0 {
            tail = "- 주의가 필요한 서비스 없음" + (selection.staleExcluded > 0 ? " (지난 관측 \(selection.staleExcluded)개는 제외)" : "")
        } else {
            tail = ""
        }
        let selectionVariants = board.selection.instructionVariants(selected: selected, home: home)
        let items = selection.items.prefix(AttentionSelector.limit).map { item -> String in
            let group = item.group == .failed ? item.group.title : "\(item.group.title), \(item.state.rawValue)"
            let end = item.termination.map { ", " + clean($0.summary, 40) } ?? ""
            return "  \(item.code) \(clean(item.label, attentionLabelLimit)) (\(group)\(end))"
        }

        let issues = board.definitionIssues
        let orderedIssues = issues.ordered(home: home)
        let issueTotal = orderedIssues.count
        let issueCap = ChatDefinitionIssues.maxInstructionItems

        func assemble(_ shown: Int, issues shownIssues: Int, selection variant: Int) -> String {
            var result = lines
            result.append(contentsOf: issues.lines(shown: shownIssues, of: orderedIssues, home: home))
            if selection.candidateCount == 0 {
                result.append(tail)
            } else {
                let groups = AttentionGroup.allCases.filter { selection.totals[$0, default: 0] > 0 }.map { "\($0.title) \(selection.totals[$0, default: 0])" }.joined(separator: " · ")
                var header = "- 주의 필요 \(selection.candidateCount)개(\(groups))"
                if selection.staleExcluded > 0 { header += ", 지난 관측 \(selection.staleExcluded)개 제외" }
                header += shown < selection.candidateCount ? ". 상위 \(shown)개만 아래에 적었습니다:" : ":"
                result.append(header)
                result.append(contentsOf: items.prefix(shown))
            }
            if !selectionVariants[variant].isEmpty { result.append(selectionVariants[variant]) }
            return result.joined(separator: "\n")
        }

        var shown = selection.candidateCount == 0 ? 0 : items.count
        var shownIssues = min(issueTotal, issueCap)
        var variant = 0
        var text = assemble(shown, issues: shownIssues, selection: variant)
        // The facts are cut to the character limit and to the token limit of the part after the fixed rules: names in Korean or Chinese take
        // far more of the window per character than Latin ones, so 1,800 characters of them can be most of it.
        func tooBig(_ candidate: String) -> Bool { candidate.count > maxCharacters || variableTokens(candidate) > ChatBudget.instructionVariableTokens }
        while tooBig(text), variant < selectionVariants.count - 1 || shownIssues > 0 || shown > 0 {
            if variant < selectionVariants.count - 1 { variant += 1 } else if shownIssues > 0 { shownIssues -= 1 } else { shown -= 1 }
            text = assemble(shown, issues: shownIssues, selection: variant)
        }
        let capped = ChatLines.cap(text, maxCharacters).text
        guard variableTokens(capped) > ChatBudget.instructionVariableTokens else { return capped }
        // Last resort, when even the counts and the least selection are over the token limit: the fixed rules stay whole.
        return rules + ChatTokenEstimate.cap(String(capped.dropFirst(rules.count)), tokens: ChatBudget.instructionVariableTokens).text
    }

    /// The estimated tokens of everything after the fixed rules.
    static func variableTokens(_ instructions: String) -> Int { ChatTokenEstimate.tokens(String(instructions.dropFirst(rules.count))) }
}

/// Everything one request to the model carries. The history is already trimmed; the lookups are the board as it was when the question was asked.
public struct ChatRequest: Sendable, Equatable {
    public let instructions: String
    public let history: [ChatTurn]
    public let prompt: String
    public let lookup: ChatServiceLookup
    public let issueLookup: ChatDefinitionIssueLookup
    public init(instructions: String, history: [ChatTurn], prompt: String, lookup: ChatServiceLookup, issueLookup: ChatDefinitionIssueLookup = ChatDefinitionIssueLookup()) {
        self.instructions = instructions; self.history = history; self.prompt = prompt; self.lookup = lookup; self.issueLookup = issueLookup
    }
}

/// The only thing the board knows about the model during a conversation, so sending, cancelling, errors and a new conversation can be
/// tested with a fake. An implementation streams the whole answer so far each time it grows, then finishes or throws `ExplainFailure`;
/// cancelling the consuming task stops generation.
public protocol ChatModel: Sendable {
    func availability() -> ExplainAvailability
    func reply(to request: ChatRequest) -> AsyncThrowingStream<String, Error>
}
