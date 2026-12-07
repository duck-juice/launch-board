import Foundation
import LaunchBoardCore

/// Gives a batch to the model and comes back at its answer, at the timeout, or when the caller is cancelled, whichever is first. The model's
/// own work is cancelled in the last two cases, but this does not wait for it: a model that does not react to cancellation delays nothing.
final class SetupBatchRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[SetupSuggestionDraft], Error>?
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var cancelled = false

    func run(timeout: Duration, work: @escaping @Sendable () async throws -> [SetupSuggestionDraft]) async throws -> [SetupSuggestionDraft] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[SetupSuggestionDraft], Error>) in
                lock.lock()
                if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                worker = Task { [self] in
                    do { finish(.success(try await work())) } catch { finish(.failure(error)) }
                }
                timer = Task { [self] in
                    do { try await Task.sleep(for: timeout); finish(.failure(ExplainFailure.timedOut)) } catch {}
                }
                lock.unlock()
            }
        } onCancel: {
            lock.lock(); cancelled = true; lock.unlock()
            finish(.failure(CancellationError()))
        }
    }

    private func finish(_ result: Result<[SetupSuggestionDraft], Error>) {
        lock.lock()
        let pending = continuation, running = worker, ticking = timer
        continuation = nil; worker = nil; timer = nil
        lock.unlock()
        running?.cancel(); ticking?.cancel()
        pending?.resume(with: result)
    }
}

/// The state of the setup sheet and the one run behind it (D-0025).
///
/// The controller offers; the person decides. Its run asks the model about the offered services, ten at a time and in the order they are
/// listed, and keeps what comes back as notes beside the rows. A batch that fails or takes longer than `batchTimeout` leaves its rows
/// without a note ("설명 없음") and the run goes on. Nothing in the run touches a list: a service is marked or skipped only by
/// `addChecked`, `dismissUnchecked` and `reviveChecked`, which are the sheet's buttons. Closing the sheet calls `cancel`, which stops the
/// request in flight.
@MainActor
final class SetupAssistantController: ObservableObject {
    enum Phase: Equatable {
        /// Not started, or stopped by `cancel`.
        case idle
        case running
        case finished
        /// The model cannot be used: the sheet is the list alone.
        case unavailable
    }

    struct Progress: Equatable {
        var done = 0
        var total = 0
    }

    let model: any SetupAssistantModel
    let batchTimeout: Duration

    private let rowsSource: () -> [SetupCandidate]
    private let collectionsSource: () -> (mine: Set<String>, dismissed: Set<String>)
    private let loadingSource: () -> Bool
    private let observationSource: () -> SetupObservation
    private let commit: (SetupChange) -> String?
    private let enrich: @Sendable (SetupCandidate) -> SetupLocalFacts?

    @Published private(set) var availability: ExplainAvailability
    @Published private(set) var phase = Phase.idle
    @Published private(set) var selection = SetupSelection()
    /// The first observation of this Mac is not in yet: an empty list then means nothing.
    @Published private(set) var loading = false
    /// Which of the servers in the scope were observed: an empty list is "nothing more to find" only when they all were.
    @Published private(set) var observation = SetupObservation()
    /// What each server is called here (`SetupCandidates.serverTitles`): two servers of one name are told apart by a number.
    @Published private(set) var serverTitles: [String: String] = [:]
    @Published private(set) var notes: [String: SetupNote] = [:]
    /// Keys whose batch failed or timed out: shown as "설명 없음", not asked again unless the person asks.
    @Published private(set) var unexplained: Set<String> = []
    /// Keys whose service changed (source, state, ports) after it was explained or while it was being asked about: the old sentence and
    /// suggestion were dropped, nothing is asked again by itself, and the row says "설명 없음(변경됨)" until the person asks again.
    @Published private(set) var changed: Set<String> = []
    @Published private(set) var localFacts: [String: SetupLocalFacts] = [:]
    @Published private(set) var progress = Progress()
    @Published var checked: Set<String> = []
    @Published var focused: String? {
        didSet { if let focused, let row = row(focused), localFacts[focused] == nil { Task { await ensureFacts(for: [row]) } } }
    }
    @Published var showsSkipped = false {
        didSet { if showsSkipped != oldValue { pruneChecked(); runIfNeeded() } }
    }
    /// The last thing the buttons did, in a sentence; cleared by the next one.
    @Published private(set) var notice: String?
    @Published private(set) var failure: String?

    /// What a service was when its batch was asked about, registered when the request **starts**: what an answer, a note or a failure is
    /// judged against. `generation` is the service's generation at that moment (see `generations`), `fingerprint` the facts that were sent.
    private struct Request: Equatable {
        let generation: Int
        let fingerprint: String
    }
    private var requested: [String: Request] = [:]
    /// The services of the batch the model is working on. Their record is not dropped by a refresh: the answer is judged against it
    /// (and against the generation) when it comes, which is how a service that went and came back is told from one that never moved.
    private var inFlight: Set<String> = []
    /// Counts the times the sheet has seen a service change or go: its fingerprint became another, it stopped being a candidate (it did not
    /// answer, was marked, left) or came back. A request whose service has had another generation since it began is about something that was
    /// interrupted, even if the service looks the same again when the answer comes.
    private var generations: [String: Int] = [:]
    private var lastSeen: [String: String] = [:]
    private var focusedOnce = false
    private var runTask: Task<Void, Never>?
    /// Tells a run from the one that replaced it, so a run that ends late does not clear its successor.
    private var runToken = UUID()
    private var started = false

    init(model: any SetupAssistantModel, rows: @escaping () -> [SetupCandidate], collections: @escaping () -> (mine: Set<String>, dismissed: Set<String>),
         loading: @escaping () -> Bool = { false }, observation: @escaping () -> SetupObservation = { SetupObservation() },
         commit: @escaping (SetupChange) -> String?,
         enrich: @escaping @Sendable (SetupCandidate) -> SetupLocalFacts? = { SetupLocalFacts.read(definitionPath: $0.definitionPath) },
         batchTimeout: Duration = SetupBudget.batchTimeout) {
        self.model = model
        self.rowsSource = rows
        self.collectionsSource = collections
        self.loadingSource = loading
        self.observationSource = observation
        self.commit = commit
        self.enrich = enrich
        self.batchTimeout = batchTimeout
        self.availability = model.availability()
        refreshSelection()
    }

    // MARK: What is listed

    /// The sections of the sheet, in order: the three sources, then what was skipped (when asked), then what is not connected.
    var offered: [SetupCandidate] { selection.candidates }
    var skippedShown: [SetupCandidate] { showsSkipped ? selection.skipped : [] }
    var disconnected: [SetupCandidate] { selection.disconnected }
    /// What can be checked and sent to the model, in the order of the sheet.
    var checkable: [SetupCandidate] { offered + skippedShown }
    func rows(of kind: ServiceSourceKind) -> [SetupCandidate] { offered.filter { $0.kind == kind } }
    func row(_ key: String) -> SetupCandidate? {
        (selection.candidates + selection.skipped + selection.disconnected).first { $0.key == key }
    }
    func isSkipped(_ key: String) -> Bool { selection.skipped.contains { $0.key == key } }
    func facts(for row: SetupCandidate) -> SetupLocalFacts? { localFacts[row.key] ?? row.local }

    /// The server as the sheet names it (with its number when another server has the same name).
    func serverTitle(of row: SetupCandidate) -> String { serverTitles[row.serverToken] ?? row.serverName }
    /// What VoiceOver reads for a row, and what tells two services of one name apart: the name, the domain and, for a service of another
    /// Mac or of a server whose name is shared, the server.
    func spokenName(for row: SetupCandidate) -> String {
        var parts = [row.name, row.domain]
        let title = serverTitle(of: row)
        if !row.isLocalServer || title != row.serverName { parts.append(title) }
        return parts.joined(separator: ", ")
    }

    /// "나머지 N개는 다음에 묻지 않기": N is every offered service that is not checked, in view or not (not the ten of a model batch).
    var dismissTitle: String {
        let count = uncheckedOffered.count
        return count > 0 ? "나머지 \(count)개는 다음에 묻지 않기" : "나머지는 다음에 묻지 않기"
    }

    enum EmptyKind: Equatable {
        /// Observed, and there is nothing to offer (`skipped`: how many the person told it not to ask about).
        case nothingLeft(skipped: Int)
        /// A server of the scope was not observed: the empty list says nothing about it.
        case cannotObserve([String])
    }
    var visibleRowCount: Int { offered.count + skippedShown.count + disconnected.count }
    /// Why there is nothing on the sheet, when there is not (not while the first observation is still coming).
    var emptyKind: EmptyKind? {
        guard !loading, visibleRowCount == 0 else { return nil }
        return observation.problems.isEmpty ? .nothingLeft(skipped: selection.skipped.count) : .cannotObserve(observation.problems)
    }

    /// The model is in use: the sheet has places for its sentences.
    var explains: Bool { availability.isAvailable }
    /// The one line above the list when the model cannot be used.
    var fallbackLine: String? { SetupAssistantPrompt.fallbackLine(for: availability) }

    var progressText: String { "\(progress.done)/\(progress.total) 확인 중" }
    /// Services whose explanation is being waited for (not yet answered, not given up on).
    var pending: [SetupCandidate] { checkable.filter { notes[$0.key] == nil && !unexplained.contains($0.key) && !changed.contains($0.key) } }
    /// Rows without an explanation that were asked about and will not be asked again by themselves: a failed batch, or a changed service.
    var unexplainedCount: Int { checkable.filter { unexplained.contains($0.key) || changed.contains($0.key) }.count }
    /// Rows the model suggested as mine that are not checked yet: the "제안 모두 선택" button's count.
    var suggestedMine: [SetupCandidate] { checkable.filter { notes[$0.key]?.suggestion == .mine && !checked.contains($0.key) } }
    var checkedRows: [SetupCandidate] { checkable.filter { checked.contains($0.key) } }
    var uncheckedOffered: [SetupCandidate] { offered.filter { !checked.contains($0.key) } }
    var checkedSkipped: [SetupCandidate] { checkedRows.filter { isSkipped($0.key) } }

    /// Reads the board again: the rows, what is mine and dismissed, whether the first observation is in, and whether the model can be used.
    /// Called when the board changes while the sheet is open.
    func refresh() {
        let current = model.availability()
        if current != availability { availability = current }
        refreshSelection()
        pruneChecked()
        runIfNeeded()
    }

    private func refreshSelection() {
        let collections = collectionsSource()
        let rows = rowsSource()
        let next = SetupCandidates.select(rows, mine: collections.mine, dismissed: collections.dismissed)
        if next != selection { selection = next }
        let titles = SetupCandidates.serverTitles(rows)
        if titles != serverTitles { serverTitles = titles }
        let seen = observationSource()
        if seen != observation { observation = seen }
        let isLoading = loadingSource() || seen.loading
        if isLoading != loading { loading = isLoading }
        bumpGenerations()
        invalidateChanged()
        // The detail pane is not empty when the sheet opens: the first row is the one it shows (the person's own click moves it).
        if !focusedOnce, !isLoading, let first = selection.candidates.first ?? selection.disconnected.first {
            focusedOnce = true
            focused = first.key
        }
        updateProgress()
    }

    /// Notes what each candidate is now, and gives a generation of its own to every one that is not what it was at the last look (another
    /// fingerprint, gone from the candidates, back among them). A refresh that finds nothing changed leaves the generations alone.
    private func bumpGenerations() {
        let current = Dictionary(uniqueKeysWithValues: (selection.candidates + selection.skipped).map { ($0.key, $0.fingerprint) })
        for key in Set(lastSeen.keys).union(current.keys) where lastSeen[key] != current[key] { generations[key, default: 0] += 1 }
        lastSeen = current
    }

    /// Whether a service is still the one a request was made about: the same facts and no generation since it began.
    private func isCurrent(_ key: String, _ request: Request) -> Bool {
        candidate(key)?.fingerprint == request.fingerprint && generations[key, default: 0] == request.generation
    }

    /// A service that was explained (or given up on) and is not the one that was asked about now (another source, state or ports; it stopped
    /// answering; it left) loses its sentence, its suggestion and what was read from its definition. Nothing is asked again by itself. A
    /// request still in flight is judged when its answer comes (`isCurrent`), by the fingerprint and by the generation.
    private func invalidateChanged() {
        for (key, request) in requested where !inFlight.contains(key) && !isCurrent(key, request) {
            requested[key] = nil
            localFacts[key] = nil
            if notes.removeValue(forKey: key) != nil { changed.insert(key) }
        }
    }

    /// The answer (or failure) for this service is about something else: it is not kept, and the row says it changed.
    private func discardAnswer(for key: String) {
        requested[key] = nil
        localFacts[key] = nil
        changed.insert(key)
    }

    private func candidate(_ key: String) -> SetupCandidate? { (selection.candidates + selection.skipped).first { $0.key == key } }

    private func pruneChecked() {
        let keys = Set(checkable.map(\.key))
        if !checked.isSubset(of: keys) { checked = checked.intersection(keys) }
        if let focused, row(focused) == nil { self.focused = nil }
    }

    private func updateProgress() {
        let all = checkable
        let done = all.filter { notes[$0.key] != nil || unexplained.contains($0.key) || changed.contains($0.key) }.count
        let next = Progress(done: done, total: all.count)
        if next != progress { progress = next }
    }

    // MARK: The checkboxes

    func isChecked(_ key: String) -> Bool { checked.contains(key) }
    func setChecked(_ key: String, _ on: Bool) {
        guard checkable.contains(where: { $0.key == key }) else { return }
        if on { checked.insert(key) } else { checked.remove(key) }
        notice = nil
    }
    /// "제안 모두 선택": checks every row the model suggested as mine. It never unchecks one, and it is the person's click.
    func selectSuggested() {
        checked.formUnion(suggestedMine.map(\.key))
        notice = nil
    }

    // MARK: The buttons that change a list (the person's, one `commit` each)

    /// "선택한 N개를 내 서비스에 추가".
    func addChecked() {
        let keys = Set(checkedRows.map(\.key))
        guard !keys.isEmpty else { return }
        save(SetupChange(add: keys), done: "\(keys.count)개를 내 서비스에 추가했습니다.") { self.checked.subtract(keys) }
    }
    /// "나머지는 다음에 묻지 않기": the offered services that are not checked, together, and not the ones not connected.
    func dismissUnchecked() {
        let keys = Set(uncheckedOffered.map(\.key))
        guard !keys.isEmpty else { return }
        save(SetupChange(dismiss: keys), done: "\(keys.count)개는 다음부터 묻지 않습니다. ‘건너뛴 것 다시 보기’로 다시 볼 수 있습니다.") {}
    }
    /// Brings the checked services that were skipped back to the list, without marking them.
    func reviveChecked() {
        let keys = Set(checkedSkipped.map(\.key))
        guard !keys.isEmpty else { return }
        save(SetupChange(revive: keys), done: "\(keys.count)개를 다시 후보에 넣었습니다.") { self.checked.subtract(keys) }
    }

    private func save(_ change: SetupChange, done: String, then: () -> Void) {
        if let error = commit(change) {
            failure = error
            notice = nil
            return
        }
        failure = nil
        notice = done
        then()
        refreshSelection()
        pruneChecked()
    }

    // MARK: The run

    /// Starts the run, or settles on the list alone when the model cannot be used. Once.
    func start() {
        guard !started else { return }
        started = true
        availability = model.availability()
        refreshSelection()
        guard availability.isAvailable else { phase = .unavailable; return }
        runIfNeeded()
    }

    /// The sheet closed (or the person left): the request in flight is cancelled and nothing more is asked.
    func cancel() {
        runTask?.cancel()
        runTask = nil
        runToken = UUID()
        inFlight = []
        if phase == .running { phase = .idle }
        started = false
    }

    /// "설명 다시 요청": asks again for the services whose batch failed and for those that changed since they were asked about.
    func retryUnexplained() {
        guard availability.isAvailable, runTask == nil else { return }
        unexplained = []
        changed = []
        updateProgress()
        runIfNeeded()
    }

    private func runIfNeeded() {
        guard started, availability.isAvailable, runTask == nil, !loading, !pending.isEmpty else { return }
        phase = .running
        let token = UUID()
        runToken = token
        runTask = Task { [weak self] in await self?.runLoop(token: token) }
    }

    private func runLoop(token: UUID) async {
        // Halves waiting after a batch the model's window could not take, in the order they are to be asked.
        var carried: [[String]] = []
        while !Task.isCancelled {
            let batch: [SetupCandidate]
            if carried.isEmpty {
                batch = Array(pending.prefix(SetupBatching.size))
                if batch.isEmpty { break }
            } else {
                // The halves are of the services as they are now, not as the batch that was too long saw them.
                let waiting = Dictionary(pending.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                batch = carried.removeFirst().compactMap { waiting[$0] }
                if batch.isEmpty { continue }
            }
            // The request begins here: what each service is, and its generation, is written down before anything is awaited, so a change
            // while the definitions are read or the model works can be told from the answer.
            for row in batch { requested[row.key] = Request(generation: generations[row.key, default: 0], fingerprint: row.fingerprint) }
            inFlight.formUnion(batch.map(\.key))
            await ensureFacts(for: batch)
            guard !Task.isCancelled else { break }
            // Facts read since the rows were listed go into the request: a program's name, the folder of the definition.
            let request = SetupAssistantPrompt.request(for: batch.map { row in
                var withFacts = row
                withFacts.local = localFacts[row.key] ?? row.local
                return withFacts
            })
            updateProgress()
            do {
                let model = self.model
                let drafts = try await SetupBatchRace().run(timeout: batchTimeout) { try await model.suggestions(for: request) }
                guard !Task.isCancelled else { break }
                let result = SetupAssistantPrompt.notes(from: drafts, for: request)
                for key in request.keys {
                    // It changed, left, or stopped answering and came back while the model was working (the facts may be the same again,
                    // but the answer was given about a service that was not there all the while): the answer is not kept.
                    guard let record = requested[key], isCurrent(key, record) else { discardAnswer(for: key); continue }
                    if let note = result[key] { notes[key] = note } else { unexplained.insert(key) }
                }
            } catch is CancellationError {
                break
            } catch let failure as ExplainFailure where failure == .contextTooLong {
                guard !Task.isCancelled else { break }
                // The window cannot take this many: the same services in two halves, the first one asked first. One that is alone has no
                // explanation.
                if let halves = SetupBatching.halves(batch) {
                    for key in request.keys { requested[key] = nil }
                    carried.insert(contentsOf: [halves.0.map(\.key), halves.1.map(\.key)], at: 0)
                } else { markUnexplained(request.keys) }
            } catch {
                // Failed, refused, or past the timeout: this batch has no explanation, and the next one begins.
                guard !Task.isCancelled else { break }
                markUnexplained(request.keys)
            }
            inFlight.subtract(request.keys)
            updateProgress()
        }
        inFlight = []
        guard runToken == token else { return }
        runTask = nil
        if phase == .running { phase = .finished }
        updateProgress()
        // Rows that came or were asked for while the last batch ran.
        if !Task.isCancelled { runIfNeeded() }
    }

    /// No explanation for these: a failed batch. A service that changed meanwhile says it changed instead.
    private func markUnexplained(_ keys: [String]) {
        for key in keys {
            guard let record = requested[key], isCurrent(key, record) else { discardAnswer(for: key); continue }
            unexplained.insert(key)
        }
    }

    /// Reads, off the main thread, the definitions of the given local services that have not been read.
    func ensureFacts(for rows: [SetupCandidate]) async {
        let missing = rows.filter { localFacts[$0.key] == nil }
        guard !missing.isEmpty else { return }
        let enrich = self.enrich
        let read = await Task.detached(priority: .userInitiated) { missing.map { ($0.key, enrich($0)) } }.value
        for (key, facts) in read where localFacts[key] == nil { localFacts[key] = facts ?? SetupLocalFacts() }
    }
}
