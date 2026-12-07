import Foundation
import AppKit
import LaunchBoardCore

/// What the chat needs from the board when a question is sent: the board's counts, the selected service and the services the lookup can find.
struct ChatContext {
    var board: ChatBoardSnapshot
    var selected: ExplainFacts?
    var entries: [ChatLookupEntry]

    /// From the rows the board shows in its current server scope. Only a local row carries its definition file, which the lookup tool
    /// reads for the signature and start conditions; a remote row has only its snapshot. `definitionIssues` are the banner's problems for
    /// the same scope.
    static func make(rows: [BoardRow], scopeName: String, selected: BoardRow?, definitionIssues: ChatDefinitionIssues = ChatDefinitionIssues(),
                     selection: ChatSelection? = nil, servers: [ServerRef]? = nil) -> ChatContext {
        let counts = Dictionary(grouping: rows, by: { $0.provenance.kind }).mapValues(\.count)
        let labels = serverLabels(servers ?? rows.map(\.server))
        return ChatContext(board: ChatBoardSnapshot(scopeName: scopeName, serviceCount: rows.count, sourceCounts: counts,
                                                    attention: AttentionSelector.select(rows.map(\.attentionCandidate)), definitionIssues: definitionIssues,
                                                    selection: selection ?? selected.map { ChatSelection(items: [item($0, labels: labels)]) } ?? ChatSelection()),
                           selected: selected?.explainFacts,
                           entries: rows.map { ChatLookupEntry(id: $0.id, label: $0.service.label, name: $0.name, server: serverLabel($0.server, labels), facts: $0.explainFacts,
                                                               definitionPath: $0.explainDefinitionPath) })
    }

    /// The name of a server as the model reads it: "이 Mac" for this Mac and the server's own name for a remote one. Server names are not
    /// unique (the settings do not refuse two servers of one name), so a name that more than one server has gets the first eight characters
    /// of that server's ID, in "Studio (ID 1a2b3c4d)", and the selection and the lookup use the same labels, so the model can match them.
    /// A name that only one server has stays as it is, which saves tokens.
    static func serverLabels(_ servers: [ServerRef]) -> [UUID: String] {
        var unique: [UUID: ServerRef] = [:]
        for server in servers { unique[server.descriptorID] = server }
        let counts = Dictionary(grouping: unique.values, by: baseName).mapValues(\.count)
        return unique.mapValues { server in
            let base = baseName(server)
            guard counts[base, default: 0] > 1 else { return base }
            // The name is cut short so that the ID, which is what tells the servers apart, is never the part that is cut.
            return "\(base.prefix(12)) (ID \((server.serverID?.description ?? server.descriptorID.uuidString).prefix(8).lowercased()))"
        }
    }
    private static func baseName(_ server: ServerRef) -> String { server.isLocal ? "이 Mac" : server.name }
    private static func serverLabel(_ server: ServerRef, _ labels: [UUID: String]) -> String { labels[server.descriptorID] ?? baseName(server) }

    /// What "이것" means on the board now: the server shown in the inspector, else the selected services (five at most, with the real count).
    static func item(_ row: BoardRow, labels: [UUID: String]) -> ChatSelection.Item {
        // With the server's label (see `serverLabels`) and the domain, two services that share a label are told apart.
        ChatSelection.Item(label: row.service.label, name: row.name, sourceKind: row.provenance.kind, state: row.service.state, current: row.current,
                           domain: row.service.domain, server: serverLabel(row.server, labels))
    }

    /// A selected server, with the label the model reads (see `serverLabels`): two servers of one name are told apart here as they are in the
    /// selection of services and in the lookup. The chip keeps the plain name.
    static func serverSelection(_ server: ServerRef, among servers: [ServerRef]) -> ChatSelection {
        ChatSelection(serverName: server.name, serverLabel: serverLabel(server, serverLabels(servers + [server])))
    }

    @MainActor static func selection(model: BoardModel) -> (selection: ChatSelection, single: BoardRow?) {
        if let server = model.inspectedServerRef { return (serverSelection(server, among: model.serverRefs), nil) }
        let chosen = model.selectedRows
        let labels = serverLabels(model.serverRefs)
        return (ChatSelection(items: chosen.prefix(ChatSelection.maxItems).map { item($0, labels: labels) }, total: chosen.count), chosen.count == 1 ? chosen.first : nil)
    }

    @MainActor static func make(model: BoardModel) -> ChatContext {
        let name: String
        switch model.scope {
        case .all: name = "전체 서버"
        case let .server(id): name = id == BoardModel.localDescriptorID ? model.localRef.name : model.remote(id)?.descriptor.name ?? "서버"
        }
        let rows = model.scopedRows
        let chosen = selection(model: model)
        return make(rows: rows, scopeName: name, selected: chosen.single, definitionIssues: definitionIssues(model: model), selection: chosen.selection, servers: model.serverRefs)
    }

    /// What the banner counts for the scope: this Mac's problems with their files when this Mac is in scope, and for each remote server in
    /// scope the two counts its snapshot carries (a server that is not connected now, or has no snapshot, is only counted as unknown).
    @MainActor static func definitionIssues(model: BoardModel) -> ChatDefinitionIssues {
        let inScope: [RemoteServer]
        switch model.scope {
        case .all: inScope = model.remotes.filter { $0.conflict == nil }
        case let .server(id): inScope = model.remote(id).map { [$0] } ?? []
        }
        var known: [ChatDefinitionIssues.Remote] = []
        var unknown = 0
        for remote in inScope {
            if remote.health == .ok, let snapshot = remote.snapshot {
                known.append(ChatDefinitionIssues.Remote(name: remote.descriptor.name, warnings: snapshot.definitionWarnings, empty: snapshot.emptyDefinitions))
            } else {
                unknown += 1
            }
        }
        return ChatDefinitionIssues(local: model.scopedDefinitionIssues, remotes: known, unknownRemotes: unknown)
    }
}

enum ChatRole: Equatable { case user, assistant }

/// State and requests for the Apple Intelligence conversation. Like `ExplainController` it lives outside `BoardModel` and only takes
/// the board's facts when a question is sent.
///
/// The conversation exists in memory for this run only and is never written to disk; the window tab or panel showing it can be closed
/// and opened again without losing it, and "새 대화" forgets it. One answer is generated at a time. Each request builds its own session
/// from the history this controller keeps (see `SystemChatModel`), so cutting old turns, cancelling and recovering from an error are
/// decisions made here, in plain code, and not state hidden in a framework session.
@MainActor
final class ChatController: ObservableObject {
    static let shared = ChatController(model: ChatController.defaultModel(), observesSystem: true)

    struct Message: Identifiable, Equatable {
        let id = UUID()
        let role: ChatRole
        var text: String
        /// A sentence of the answer was replaced by the output check.
        var rewritten = false
        var streaming = false
        /// The answer stopped before its end (cancelled, or an error after some text).
        var interrupted = false
    }

    struct Notice: Equatable {
        var text: String
        var isError: Bool
    }

    private struct Active {
        let token = UUID()
        let userID: UUID
        let replyID: UUID
        /// What was typed, put back in the box when the question is taken back.
        let draft: String
        var task: Task<Void, Never>?
        var timeout: Task<Void, Never>?
    }

    let model: any ChatModel
    let timeout: Duration
    @Published private(set) var availability: ExplainAvailability
    @Published private(set) var messages: [Message] = []
    @Published private(set) var isResponding = false
    /// A failure sentence or a note about the question; shown under the list until dismissed or replaced.
    @Published private(set) var notice: Notice?
    /// Older turns were left out of what the model sees, so the list says so.
    @Published private(set) var truncatedHistory = false
    /// Finished answers so far, which the view turns into a VoiceOver announcement.
    @Published private(set) var answers = 0
    @Published var draft = ""
    private var active: Active?
    /// Halved each time the model reports that the window was exceeded, so the conversation can go on with less history.
    private var historyFactor = 1.0

    init(model: any ChatModel, observesSystem: Bool = false, timeout: Duration = .seconds(90)) {
        self.model = model
        self.timeout = timeout
        self.availability = model.availability()
        if observesSystem {
            // The setting can change while the app runs, so it is read again whenever the app or one of its windows comes forward.
            for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshAvailability() }
                }
            }
        }
    }

    static func defaultModel() -> any ChatModel {
        #if DEBUG
        if let model = ChatDebug.model() { return model }
        #endif
        return SystemChatModel()
    }

    func refreshAvailability() {
        let current = model.availability()
        if current != availability { availability = current }
    }

    func dismissNotice() { notice = nil }

    /// Whether the send button and ⏎ do anything now.
    var canSend: Bool { availability.isAvailable && !isResponding && draft.contains { !$0.isWhitespace } }

    // MARK: Sending

    /// Sends what is in the box. Nothing happens (and false comes back) while an answer is being made, while the model is unavailable
    /// or when the box is empty; the text stays where it is in each case. `context` is read only when a question is accepted.
    @discardableResult
    func send(context: () -> ChatContext) -> Bool {
        refreshAvailability()
        guard !isResponding else { return false }
        guard availability.isAvailable else {
            notice = Notice(text: ChatFailureText.message(for: .unavailable(availability)), isError: true)
            return false
        }
        let input = ChatInputSanitizer.clean(draft)
        guard !input.isEmpty else { return false }

        let board = context()
        let instructions = ChatInstructionsBuilder.instructions(board: board.board, selected: board.selected)
        let budget = Int(Double(ChatBudget.historyCharacters(instructionsLength: instructions.count)) * historyFactor)
        let history = ChatHistory.trim(completedTurns(), budget: budget, tokenBudget: Int(Double(ChatBudget.maxHistoryTokens) * historyFactor))
        if history.dropped > 0 { truncatedHistory = true }
        let request = ChatRequest(instructions: instructions, history: history.kept, prompt: input.text, lookup: ChatServiceLookup(board.entries),
                                  issueLookup: ChatDefinitionIssueLookup(board.board.definitionIssues))

        let typed = draft
        draft = ""
        notice = input.changed ? Notice(text: "비밀값이나 경로로 보이는 부분은 가려서 보냈습니다.", isError: false)
            : input.truncated ? Notice(text: "질문이 길어 앞부분만 보냈습니다.", isError: false) : nil
        let user = Message(role: .user, text: input.text)
        let reply = Message(role: .assistant, text: "", streaming: true)
        messages += [user, reply]
        isResponding = true

        var entry = Active(userID: user.id, replyID: reply.id, draft: typed)
        let token = entry.token
        let codes = Dictionary(board.board.attention.items.map { ($0.code, $0.label) }, uniquingKeysWith: { first, _ in first })
        entry.task = Task { [weak self] in await self?.run(token: token, request: request, replyID: reply.id, codes: codes) }
        entry.timeout = Task { @MainActor [weak self, limit = timeout] in
            do { try await Task.sleep(for: limit) } catch { return }
            // The controller is given back here, now: a model or a lookup that does not react to cancellation would otherwise keep it
            // "responding" for good. The request is cancelled as well, and whatever it returns later no longer matches the active
            // token, so it is dropped.
            guard let self, let current = self.active, current.token == token else { return }
            self.settle(current)
            self.notice = Notice(text: ChatFailureText.message(for: .timedOut), isError: true)
            self.finishActive(cancelling: true)
        }
        active = entry
        return true
    }

    /// The finished turns the model is shown again: a question with the answer that followed it. A question that got no answer is not.
    private func completedTurns() -> [ChatTurn] {
        var turns: [ChatTurn] = []
        var index = 0
        while index + 1 < messages.count {
            let question = messages[index], answer = messages[index + 1]
            // An answer that stopped early (cancelled, or an error after some text) is kept on screen but is not a turn the model gave.
            if question.role == .user, answer.role == .assistant, !answer.streaming, !answer.interrupted, !answer.text.isEmpty {
                turns.append(ChatTurn(user: question.text, assistant: answer.text))
                index += 2
            } else {
                index += 1
            }
        }
        return turns
    }

    private func run(token: UUID, request: ChatRequest, replyID: UUID, codes: [String: String]) async {
        var last: ChatReply?
        do {
            for try await text in model.reply(to: request) {
                try Task.checkCancellation()
                guard active?.token == token else { return }
                let composed = ChatReply.compose(text, codes: codes)
                last = composed
                // A fragment that is not Korean cannot be checked, so it is not shown while it streams; the end of the stream decides.
                edit(replyID) { $0.text = composed.language == .notKorean ? "" : composed.text; $0.rewritten = composed.rewritten }
            }
            try Task.checkCancellation()
            guard active?.token == token else { return }
            guard let final = last, !final.isEmpty else { throw ExplainFailure.other }
            // An answer too short to judge is refused like one that is not Korean: a word such as "OK" cannot be checked for a claim.
            guard final.language == .korean else { throw ExplainFailure.notKorean }
            edit(replyID) { $0.text = final.text; $0.rewritten = final.rewritten; $0.streaming = false }
            answers += 1
            finishActive()
        } catch {
            guard let current = active, current.token == token else { return }
            let sentence = Self.message(for: error)
            if case ExplainFailure.contextTooLong? = error as? ExplainFailure {
                historyFactor /= 2
                truncatedHistory = true
            }
            settle(current)
            if !sentence.isEmpty { notice = Notice(text: sentence, isError: true) }
            finishActive()
        }
    }

    // MARK: Stopping

    /// Stops the answer. What has streamed stays, marked as interrupted; with nothing yet, the question is taken back into the box.
    func cancel() {
        guard let current = active else { return }
        settle(current)
        finishActive(cancelling: true)
    }

    /// Forgets the conversation and stops an answer in progress. What is being typed stays.
    func newConversation() {
        if active != nil { finishActive(cancelling: true) }
        messages = []
        notice = nil
        truncatedHistory = false
        historyFactor = 1
    }

    /// Resolves the reply of a request that ended early: kept and marked when it has text, otherwise question and reply are removed.
    private func settle(_ current: Active) {
        guard let index = messages.firstIndex(where: { $0.id == current.replyID }) else { return }
        if messages[index].text.isEmpty {
            messages.removeAll { $0.id == current.userID || $0.id == current.replyID }
            if draft.isEmpty { draft = current.draft }
        } else {
            messages[index].streaming = false
            messages[index].interrupted = true
        }
    }

    private func finishActive(cancelling: Bool = false) {
        guard let current = active else { return }
        if cancelling { current.task?.cancel() }
        current.timeout?.cancel()
        active = nil
        isResponding = false
    }

    private func edit(_ id: UUID, _ change: (inout Message) -> Void) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[index])
    }

    /// Empty for a cancellation, which is silent. Framework errors never reach the screen as text.
    static func message(for error: Error) -> String {
        if error is CancellationError { return "" }
        return ChatFailureText.message(for: (error as? ExplainFailure) ?? .other)
    }
}
