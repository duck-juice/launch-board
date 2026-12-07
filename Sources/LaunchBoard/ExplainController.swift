import Foundation
import AppKit
import LaunchBoardCore

/// State and requests for the Apple Intelligence explanations. It lives outside `BoardModel` on purpose: the board model is shared
/// with other work in progress, and this feature only needs a row's facts and its stable ID.
///
/// Results are kept in memory for this run, keyed by the service's row ID, and are never written to disk. One request runs at a time,
/// whether it is an explanation or the attention summary: a new request replaces the running one (its answer would no longer be
/// wanted), and asking again for what is already running does nothing. A finished answer stays so coming back to the service shows it
/// again, marked outdated if what it was made from has changed since.
@MainActor
final class ExplainController: ObservableObject {
    static let shared = ExplainController(model: ExplainController.defaultModel(), observesSystem: true)

    enum Phase: Equatable { case idle, loading, ready, failed(String) }

    /// What the inspector shows for one service.
    struct ServiceState: Equatable {
        var phase = Phase.idle
        var explanation: ServiceExplanation?
        /// What the explanation was made from differs from the service as it is now.
        var outdated = false
        var generatedAt: Date?
    }

    /// What the attention strip shows.
    struct AttentionState: Equatable {
        var phase = Phase.idle
        var summary: AttentionSummary?
        var outdated = false
        var generatedAt: Date?
    }

    /// What is being generated. Explanations and the summary share this one slot, which is what keeps it to one request at a time.
    private enum Target: Equatable { case service(String), attention }
    private struct Active {
        let target: Target
        let token = UUID()
        var task: Task<Void, Never>?
        var timeout: Task<Void, Never>?
        var timedOut = false
        var partial: ServiceExplanation?
        var attentionPartial: AttentionSummary?
    }

    let model: any ExplainModel
    let timeout: Duration
    @Published private(set) var availability: ExplainAvailability
    private var cache: ExplainCache<ServiceExplanation>
    /// The signature and definition summary last read for each explained local service. They enter the fingerprint, so a change in
    /// either marks the explanation outdated once `revalidate` has read them again.
    @Published private var localDetails: ExplainCache<ExplainLocalDetails>
    private let inspectLocal: @Sendable (String) -> ExplainLocalDetails
    private var revalidating: Set<String> = []
    private var attentionResult: (summary: AttentionSummary, fingerprint: String, date: Date)?
    @Published private var active: Active?
    @Published private var failures: [String: String] = [:]
    @Published private var attentionFailure: String?

    static let attentionKey = "attention"

    init(model: any ExplainModel, observesSystem: Bool = false, timeout: Duration = .seconds(120), cacheCapacity: Int = 64,
         inspectLocal: @escaping @Sendable (String) -> ExplainLocalDetails = { ExplainLocalInspector.inspect(definitionPath: $0) }) {
        self.model = model
        self.timeout = timeout
        self.cache = ExplainCache(capacity: cacheCapacity)
        self.localDetails = ExplainCache(capacity: cacheCapacity)
        self.inspectLocal = inspectLocal
        self.availability = model.availability()
        if observesSystem {
            // The setting can change while the app runs (Apple Intelligence turned on, the model finishing its download),
            // so it is read again whenever the app or any of its windows, the settings window included, comes forward.
            for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshAvailability() }
                }
            }
        }
    }

    static func defaultModel() -> any ExplainModel {
        #if DEBUG
        if let model = ExplainDebug.model() { return model }
        #endif
        return SystemExplainModel()
    }

    func refreshAvailability() {
        let current = model.availability()
        if current != availability { availability = current }
    }

    // MARK: One service

    /// The fingerprint to judge a service's explanation by: the row's facts plus the signature and definition read for it before.
    func fingerprint(rowID: String, facts: ExplainFacts) -> String {
        guard !facts.isRemote, let details = localDetails.entry(for: rowID)?.value else { return facts.stateFingerprint }
        var applied = facts
        applied.definition = details.definition
        applied.signature = details.signature
        return applied.stateFingerprint
    }

    func state(for rowID: String, fingerprint: String) -> ServiceState {
        if let active, active.target == .service(rowID) {
            return ServiceState(phase: .loading, explanation: active.partial, outdated: false, generatedAt: nil)
        }
        if let message = failures[rowID] {
            // A failed retry keeps the earlier answer on screen, judged against the current state like any finished one.
            let earlier = cache.entry(for: rowID)
            return ServiceState(phase: .failed(message), explanation: earlier?.value, outdated: earlier.map { $0.fingerprint != fingerprint } ?? false, generatedAt: earlier?.date)
        }
        if let entry = cache.entry(for: rowID) {
            return ServiceState(phase: .ready, explanation: entry.value, outdated: entry.fingerprint != fingerprint, generatedAt: entry.date)
        }
        return ServiceState()
    }

    func isRunning(_ rowID: String) -> Bool { active?.target == .service(rowID) }

    /// Whether asking for this service's explanation can start now: the model answers and none is under way for it.
    /// The inspector button and the menu item share this rule.
    func canExplain(rowID: String) -> Bool { availability.isAvailable && !isRunning(rowID) }

    /// Starts an explanation unless one is already running for this service or the model is unavailable. Anything else that was
    /// running (another service's explanation, the attention summary) is stopped: one request at a time.
    /// `definitionPath` is the local definition file, or nil for a remote row, which only has its snapshot.
    func explain(rowID: String, facts: ExplainFacts, definitionPath: String?) {
        refreshAvailability()
        guard !isRunning(rowID) else { return }
        guard availability.isAvailable else {
            failures[rowID] = ExplainFailure.unavailable(availability).message
            return
        }
        cancelActive()
        failures[rowID] = nil
        start(.service(rowID)) { [weak self] token in await self?.run(rowID: rowID, token: token, facts: facts, definitionPath: definitionPath) }
    }

    func cancel(rowID: String) {
        if isRunning(rowID) { cancelActive() }
    }

    /// The selection moved: a request for any other service is dropped and an old failure message is forgotten.
    func selectionChanged(to rowID: String?) {
        if case let .service(running)? = active?.target, running != rowID { cancelActive() }
        failures = failures.filter { $0.key == rowID }
    }

    /// Reads the signature and definition of an explained local service again, off the main thread, so a change in either shows the
    /// explanation as outdated. Nothing is read for a service without an explanation or without a local definition.
    func revalidate(rowID: String, definitionPath: String?) {
        guard let definitionPath, cache.entry(for: rowID) != nil, !isRunning(rowID), !revalidating.contains(rowID) else { return }
        revalidating.insert(rowID)
        let inspect = inspectLocal
        Task { [weak self] in
            let details = await Task.detached(priority: .utility) { inspect(definitionPath) }.value
            guard let self else { return }
            self.revalidating.remove(rowID)
            // A new run stores its own reading, and an explanation that is gone has nothing to be judged against.
            guard !self.isRunning(rowID), self.cache.entry(for: rowID) != nil else { return }
            if self.localDetails.entry(for: rowID)?.value != details { self.localDetails.store(details, key: rowID, fingerprint: "") }
        }
    }

    private func run(rowID: String, token: UUID, facts: ExplainFacts, definitionPath: String?) async {
        var enriched = facts
        if let definitionPath {
            // Reads the definition and checks the executable's signature, which can take a moment; never on the main thread.
            let inspect = inspectLocal
            let details = await Task.detached(priority: .userInitiated) { inspect(definitionPath) }.value
            enriched.definition = details.definition
            enriched.signature = details.signature
            if !Task.isCancelled, active?.token == token { localDetails.store(details, key: rowID, fingerprint: "") }
        }
        guard !Task.isCancelled, active?.token == token else { return }
        let request = ExplainPromptBuilder.serviceRequest(enriched)
        do {
            var last: ServiceExplanation?
            for try await draft in model.explanation(for: request) {
                try Task.checkCancellation()
                guard active?.token == token else { return }
                let composed = ServiceExplanation.compose(draft)
                last = composed
                // A fragment that is not Korean cannot be checked, so it is not shown while it streams; the end of the stream decides.
                active?.partial = composed.language == .notKorean ? nil : composed
            }
            try Task.checkCancellation()
            guard active?.token == token else { return }
            guard let final = last, !final.isEmpty else { throw ExplainFailure.other }
            // While it streams, an answer too short to judge is shown; the final one must be Korean, like the one that is not.
            guard final.language == .korean else { throw ExplainFailure.notKorean }
            cache.store(final, key: rowID, fingerprint: enriched.stateFingerprint)
            finish(rowID: rowID, token: token, failure: nil)
        } catch {
            finish(rowID: rowID, token: token, failure: Self.message(for: error, timedOut: active?.timedOut == true))
        }
    }

    private func finish(rowID: String, token: UUID, failure: String?) {
        guard let current = active, current.token == token else { return }
        current.timeout?.cancel()
        active = nil
        // A cancelled request leaves no trace: the person (or a selection change) asked for it to stop.
        if let failure, !failure.isEmpty { failures[rowID] = failure }
    }

    // MARK: Attention summary

    func attentionState(fingerprint: String) -> AttentionState {
        if let active, active.target == .attention { return AttentionState(phase: .loading, summary: active.attentionPartial) }
        if let message = attentionFailure {
            return AttentionState(phase: .failed(message), summary: attentionResult?.summary, outdated: attentionResult.map { $0.fingerprint != fingerprint } ?? false, generatedAt: attentionResult?.date)
        }
        if let result = attentionResult { return AttentionState(phase: .ready, summary: result.summary, outdated: result.fingerprint != fingerprint, generatedAt: result.date) }
        return AttentionState()
    }

    var isSummarizing: Bool { active?.target == .attention }

    /// Starts the summary unless it is already running or the model is unavailable; a running explanation is stopped for it.
    func summarize(_ selection: AttentionSelection) {
        refreshAvailability()
        guard !isSummarizing, !selection.isEmpty else { return }
        guard availability.isAvailable else { attentionFailure = ExplainFailure.unavailable(availability).message; return }
        attentionFailure = nil
        cancelActive()
        start(.attention) { [weak self] token in await self?.runAttention(token: token, selection: selection) }
    }

    func cancelSummary() {
        if isSummarizing { cancelActive() }
    }

    private func runAttention(token: UUID, selection: AttentionSelection) async {
        let request = ExplainPromptBuilder.attentionRequest(selection)
        do {
            var last: AttentionSummary?
            for try await draft in model.attentionSummary(for: request) {
                try Task.checkCancellation()
                guard active?.token == token else { return }
                let composed = AttentionSummary.compose(draft, allowed: request.allowed)
                last = composed
                active?.attentionPartial = composed.language == .notKorean ? nil : composed
            }
            try Task.checkCancellation()
            guard active?.token == token else { return }
            guard let final = last else { throw ExplainFailure.other }
            guard !final.isEmpty else { throw ExplainFailure.other }
            guard final.language == .korean else { throw ExplainFailure.notKorean }
            attentionResult = (final, selection.fingerprint, Date())
            active?.timeout?.cancel()
            active = nil
        } catch {
            guard active?.token == token else { return }
            let message = Self.message(for: error, timedOut: active?.timedOut == true)
            active?.timeout?.cancel()
            active = nil
            if !message.isEmpty { attentionFailure = message }
        }
    }

    // MARK: Shared

    private func start(_ target: Target, work: @escaping @MainActor (UUID) async -> Void) {
        var entry = Active(target: target)
        let token = entry.token
        entry.task = Task { await work(token) }
        entry.timeout = timeoutTask { [weak self] in
            guard let self, self.active?.token == token else { return }
            self.active?.timedOut = true
            self.active?.task?.cancel()
        }
        active = entry
    }

    private func cancelActive() {
        guard let current = active else { return }
        current.task?.cancel()
        current.timeout?.cancel()
        active = nil
    }

    private func timeoutTask(_ fire: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let limit = timeout
        return Task { @MainActor in
            do { try await Task.sleep(for: limit) } catch { return }
            fire()
        }
    }

    /// Empty for a cancellation, which is silent. Framework errors never reach the screen as text.
    static func message(for error: Error, timedOut: Bool) -> String {
        if timedOut { return ExplainFailure.timedOut.message }
        if error is CancellationError { return "" }
        return (error as? ExplainFailure)?.message ?? ExplainFailure.other.message
    }
}
