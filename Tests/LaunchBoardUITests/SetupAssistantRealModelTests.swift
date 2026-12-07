import XCTest
import FoundationModels
@testable import LaunchBoard
import LaunchBoardCore

/// Opt-in: `LAUNCH_BOARD_FM_TEST=1 scripts/test.sh` (or `--filter SetupAssistantRealModelTests`). These call the real on-device Apple Intelligence
/// model. The first reads this Mac's own services (read-only: `launchctl list`, the definition folders and listening ports, as the board does), takes the
/// first batch of ten the sheet would offer and asks the model about it, once; the others use invented names. Nothing is sent off this Mac and
/// nothing is changed. Skipped by default, so the normal suite never depends on the model, the setting or the machine. Output goes to stderr.
final class SetupAssistantRealModelTests: XCTestCase {
    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["LAUNCH_BOARD_FM_TEST"] == "1" else {
            throw XCTSkip("Opt-in: calls the on-device Apple Intelligence model (set LAUNCH_BOARD_FM_TEST=1)")
        }
        guard SystemSetupAssistantModel().availability().isAvailable else {
            throw XCTSkip("Apple Intelligence is not available here: \(String(describing: SystemSetupAssistantModel().availability()))")
        }
    }

    func log(_ items: Any...) { FileHandle.standardError.write(Data((items.map { "\($0)" }.joined(separator: " ") + "\n").utf8)) }

    // MARK: This Mac's first batch

    /// The services of this Mac as the board lists them, as candidates.
    func thisMacsRows() throws -> [SetupCandidate] {
        let snapshot = try ServiceLoader.load()
        return snapshot.services.map { service in
            let ports: [Int]? = service.observed && service.runtime?.pid != nil ? service.tcpListeners.map { Set($0.map(\.port)).sorted() } : nil
            return SetupCandidate(key: "local|" + service.id, label: service.label, name: service.name, domain: service.domain, serverName: "이 Mac", isLocalServer: true,
                                  kind: service.provenance.kind, homebrew: service.provenance.homebrew, appName: service.provenance.appName, evidence: service.provenance.evidence,
                                  state: service.state, termination: service.runtime?.termination, hasPID: service.runtime?.pid != nil, ports: ports, current: true,
                                  definitionPath: service.path)
        }
    }

    func testRealFirstBatchOfThisMacsActualCandidates() async throws {
        let all = try thisMacsRows()
        let selection = SetupCandidates.select(all, mine: [], dismissed: [])
        let byKind = Dictionary(grouping: selection.candidates, by: \.kind).mapValues(\.count)
        log("FM setup candidates: \(all.count) services in all, \(selection.candidates.count) offered (직접 띄움 \(byKind[.launched, default: 0]) · 앱이 설치함 \(byKind[.appInstalled, default: 0]) · 미분류 \(byKind[.unclassified, default: 0])), macOS 기본 \(all.filter { $0.kind == .macOS }.count) left out")
        let brew = all.filter(\.homebrew)
        log("FM setup Homebrew-flagged: \(brew.count) in all; by kind \(Dictionary(grouping: brew, by: \.kind).mapValues(\.count).map { "\($0.key.title) \($0.value)" }.sorted())")
        let unsignedAgents = selection.candidates.filter { $0.definitionPath?.contains("/LaunchAgents/") == true }
        log("FM setup offered with a definition in a LaunchAgents folder: \(unsignedAgents.count)")

        var first = try XCTUnwrap(SetupBatching.batches(selection.candidates).first, "this Mac has candidates")
        for index in first.indices { first[index].local = SetupLocalFacts.read(definitionPath: first[index].definitionPath) }
        let request = SetupAssistantPrompt.request(for: first)
        log("FM setup request — instructions (\(request.instructions.count) characters) and list as the model saw them:\n" + request.prompt)

        let model = SystemSetupAssistantModel()
        let start = Date()
        let generated = try await model.generate(for: request)
        let drafts = SystemSetupAssistantModel.drafts(from: generated.content)
        let seconds = Date().timeIntervalSince(start)
        log("FM setup raw answer (\(String(format: "%.1f", seconds))s, \(drafts.count) entries):")
        for draft in drafts { log("  \(draft.serviceID) | \(draft.suggestion.rawValue) | \(draft.explanation) | \(draft.reason)") }
        let notes = SetupAssistantPrompt.notes(from: drafts, for: request)
        let counts = Dictionary(grouping: notes.values, by: \.suggestion).mapValues(\.count)
        log("FM setup after the output check: \(notes.count) of \(first.count) have a note; mine \(counts[.mine, default: 0]) · appHelper \(counts[.appHelper, default: 0]) · unsure \(counts[.unsure, default: 0]); rewritten \(notes.values.filter(\.rewritten).count)")
        for candidate in first {
            let note = notes[candidate.key]
            log("  \(candidate.label) → \(note.map { "\($0.suggestion.rawValue): \($0.explanation) (\($0.reason))" } ?? "설명 없음")")
        }
        XCTAssertFalse(drafts.isEmpty)
        XCTAssertTrue(notes.values.allSatisfy { !ExplainOutputGuard.containsAssertion($0.explanation) })

        if #available(macOS 26.4, *) {
            let system = SystemLanguageModel.default
            let instructions = try await system.tokenCount(for: Instructions(request.instructions))
            let prompt = try await system.tokenCount(for: request.prompt)
            let schema = try await system.tokenCount(for: GeneratedSetupBatch.generationSchema)
            let answered = Array(generated.session.transcript).filter { if case .response = $0 { true } else { false } }
            let output = try await system.tokenCount(for: answered)
            log("FM setup tokens for this Mac's first batch: instructions \(instructions) + list \(prompt) = \(instructions + prompt) input (target ≤ \(SetupBudget.inputTokens)); schema \(schema); output \(output) (limit \(SetupBudget.outputTokens))")
            XCTAssertLessThanOrEqual(output, SetupBudget.outputTokens)
        }
    }

    /// Supplementary, not the one run the task asks for: a batch with some of every section (this Mac's first three launched, the first three
    /// app-installed, the first four unclassified), because the first batch of this Mac is all `직접 띄움` and cannot show the other two judgements.
    func testRealMixedBatchShowsTheOtherTwoSuggestions() async throws {
        let selection = SetupCandidates.select(try thisMacsRows(), mine: [], dismissed: [])
        var batch = Array(selection.candidates.filter { $0.kind == .launched }.prefix(3)) + Array(selection.candidates.filter { $0.kind == .appInstalled }.prefix(3))
            + Array(selection.candidates.filter { $0.kind == .unclassified }.prefix(4))
        for index in batch.indices { batch[index].local = SetupLocalFacts.read(definitionPath: batch[index].definitionPath) }
        let request = SetupAssistantPrompt.request(for: batch)
        log("FM setup mixed batch — list as the model saw it:\n" + request.prompt)
        let drafts = try await SystemSetupAssistantModel().suggestions(for: request)
        let notes = SetupAssistantPrompt.notes(from: drafts, for: request)
        let counts = Dictionary(grouping: notes.values, by: \.suggestion).mapValues(\.count)
        log("FM setup mixed batch: \(notes.count) of \(batch.count) have a note; mine \(counts[.mine, default: 0]) · appHelper \(counts[.appHelper, default: 0]) · unsure \(counts[.unsure, default: 0])")
        for candidate in batch {
            let note = notes[candidate.key]
            log("  [\(candidate.kind.title)] \(candidate.label) → \(note.map { "\($0.suggestion.rawValue): \($0.explanation) (\($0.reason))" } ?? "설명 없음")")
        }
        XCTAssertFalse(drafts.isEmpty)
    }

    // MARK: Tokens, in the two kinds of names

    enum Names: String, CaseIterable {
        case latin, hangul
        /// The review's synthetic configuration: rare Hangul syllables, two at a time apart by spaces, all of them syllables that cost three tokens
        /// (a token for each UTF-8 byte; others cost one: measured per syllable). The estimate takes it for about 1,450 tokens and the system
        /// counts about 3,000; it is what the whole-request check exists for, so it is not among the configurations the design target holds for.
        case rareSpaced
        var flavor: ChatRealModelTests.Flavor { self == .latin ? .latin : .hangulSpaced }
        /// The two the design target (input ≤ 1,500) is measured on.
        static let designed: [Names] = [.latin, .hangul]

        func text(_ length: Int, salt: Int = 0) -> String {
            guard self == .rareSpaced else { return flavor.text(length, salt: salt) }
            let syllables = ["쀍", "꿿", "쌰", "퉤", "뙗", "돐", "쏅", "쌹", "뙇", "뿧", "뛄", "뾟", "꽵"]
            var out = ""
            var index = salt
            while out.count < length {
                out += syllables[index % syllables.count] + syllables[(index + 1) % syllables.count] + " "
                index += 3
            }
            return String(out.prefix(length))
        }
    }

    func worstBatch(_ names: Names, count: Int = SetupBatching.size) -> [SetupCandidate] {
        (0..<count).map { index in
            SetupCandidate(key: "local|gui/501/\(names.text(80, salt: index))", label: names.text(80, salt: index), kind: .appInstalled, homebrew: true,
                           appName: names.text(60, salt: index + 2), evidence: "", state: .failed, termination: .signal(9), hasPID: true, ports: [8080, 8081, 8082, 8083],
                           local: SetupLocalFacts(program: names.text(40, salt: index + 3), interpreter: "python3", programRoot: "~", programDepth: 3, definitionFolder: "…/" + names.text(37, salt: index + 4)))
        }
    }

    /// The longest answer the app takes in: ten entries, each at the length cap of the output check, in the shape the framework emits.
    func worstAnswer(_ names: Names) -> String {
        let items = (1...SetupBatching.size).map { index in
            #"{"serviceID":"C\#(index)","explanation":"\#(names.text(SetupAssistantPrompt.maxExplanationCharacters, salt: index))","suggestion":"appHelper","reason":"\#(names.text(SetupAssistantPrompt.maxReasonCharacters, salt: index + 1))"}"#
        }
        return #"{"items":["# + items.joined(separator: ",") + "]}"
    }

    func testRealTokensOfATenBatchInHangulAndLatinNamesStayInsideTheWindow() async throws {
        guard #available(macOS 26.4, *) else { throw XCTSkip("tokenCount needs macOS 26.4") }
        let system = SystemLanguageModel.default
        let schema = try await system.tokenCount(for: GeneratedSetupBatch.generationSchema)
        XCTAssertLessThanOrEqual(schema, SetupBudget.schemaTokensBound, "the bound used where tokens cannot be counted covers the schema")
        for names in Names.designed {
            let request = SetupAssistantPrompt.request(for: worstBatch(names))
            let instructions = try await system.tokenCount(for: Instructions(request.instructions))
            let prompt = try await system.tokenCount(for: request.prompt)
            let input = instructions + prompt
            let longest = try await system.tokenCount(for: worstAnswer(names))
            let estimate = ChatTokenEstimate.tokens(request.instructions) + ChatTokenEstimate.tokens(request.prompt)
            log("FM setup worst case [\(names.rawValue) names]: instructions \(instructions) + list \(prompt) = input \(input) (estimate \(estimate), target ≤ \(SetupBudget.inputTokens)); schema \(schema); longest accepted answer \(longest) (limit \(SetupBudget.outputTokens)); window use with the output limit \(input + schema + SetupBudget.outputTokens) of \(SetupBudget.windowTokens), with the longest accepted answer \(input + schema + longest)")
            XCTAssertLessThanOrEqual(input, SetupBudget.inputTokens, "\(names): input")
            XCTAssertGreaterThanOrEqual(estimate, input, "\(names): the estimate must not be below the count")
            XCTAssertLessThanOrEqual(instructions, SetupBudget.instructionTokensBound, "\(names): the bound used where tokens cannot be counted covers the instructions")
            XCTAssertGreaterThanOrEqual(SetupBudget.conservativeTokens(request.prompt), prompt, "\(names): the byte bound is not below the real count of the list")
            XCTAssertTrue(SetupBudget.conservativelyFits(request) || names == .hangul, "\(names): the bound alone lets the Latin worst case through")
            let whole = await SystemSetupAssistantModel.fitsWindow(request)
            XCTAssertTrue(whole, "\(names): the whole-request check passes the designed worst case")
            XCTAssertLessThanOrEqual(input + schema + SetupBudget.outputTokens, SetupBudget.windowTokens - 500, "\(names): room left over")
        }
    }

    func testRealAnswerTokensForTenInventedServicesInHangulAndLatinNames() async throws {
        guard #available(macOS 26.4, *) else { throw XCTSkip("tokenCount needs macOS 26.4") }
        let system = SystemLanguageModel.default
        for names in Names.designed {
            let request = SetupAssistantPrompt.request(for: worstBatch(names))
            let session = LanguageModelSession(instructions: request.instructions)
            let start = Date()
            let response = try await session.respond(to: request.prompt, generating: GeneratedSetupBatch.self, options: SystemSetupAssistantModel.options)
            let seconds = Date().timeIntervalSince(start)
            let entries = Array(session.transcript)
            let answerEntries = entries.filter { if case .response = $0 { true } else { false } }
            let output = try await system.tokenCount(for: answerEntries)
            let drafts = SystemSetupAssistantModel.drafts(from: response.content)
            let notes = SetupAssistantPrompt.notes(from: drafts, for: request)
            log("FM setup real answer [\(names.rawValue) names, worst-case input]: \(String(format: "%.1f", seconds))s, \(drafts.count) entries, output \(output) tokens (limit \(SetupBudget.outputTokens)); \(notes.count) pass the output check")
            for draft in drafts.prefix(3) { log("  \(draft.serviceID) | \(draft.suggestion.rawValue) | \(draft.explanation) | \(draft.reason)") }
            XCTAssertLessThanOrEqual(output, SetupBudget.outputTokens)
            XCTAssertEqual(drafts.count, SetupBatching.size, "every service of the batch is answered")
        }
    }

    // MARK: The whole request (review Medium 2)

    /// Rare syllables apart by spaces: the estimate says 1,478 tokens and the system 3,020, so the list alone passes the design target by the
    /// estimate and not the window by the count. The check before generation sees it with the real count; the byte bound sees it without one.
    func testRealRareSyllablesAreRefusedBeforeGenerationAndTheirHalvesFit() async throws {
        guard #available(macOS 26.4, *) else { throw XCTSkip("tokenCount needs macOS 26.4") }
        let system = SystemLanguageModel.default
        let schema = try await system.tokenCount(for: GeneratedSetupBatch.generationSchema)
        let ten = SetupAssistantPrompt.request(for: worstBatch(.rareSpaced))
        let instructions = try await system.tokenCount(for: Instructions(ten.instructions))
        let prompt = try await system.tokenCount(for: ten.prompt)
        let estimate = ChatTokenEstimate.tokens(ten.instructions) + ChatTokenEstimate.tokens(ten.prompt)
        log("FM setup rare syllables, ten: instructions \(instructions) + list \(prompt) = input \(instructions + prompt) (estimate \(estimate)); schema \(schema); with the output limit \(instructions + prompt + schema + SetupBudget.outputTokens) of \(SetupBudget.windowTokens)")
        XCTAssertGreaterThan(instructions + prompt, 2 * estimate - 200, "the estimate is about half of the count for this text")
        XCTAssertFalse(SetupBudget.fits(instructions: instructions, prompt: prompt, schema: schema))
        let tenFits = await SystemSetupAssistantModel.fitsWindow(ten)
        XCTAssertFalse(tenFits, "refused before anything is generated")
        XCTAssertFalse(SetupBudget.conservativelyFits(ten), "and by the byte bound, where tokens cannot be counted")
        XCTAssertGreaterThanOrEqual(SetupBudget.conservativeTokens(ten.prompt), prompt, "the byte bound is above the real count")
        let halves = try XCTUnwrap(SetupBatching.halves(worstBatch(.rareSpaced)))
        for half in [halves.0, halves.1] {
            let request = SetupAssistantPrompt.request(for: half)
            let counted = try await system.tokenCount(for: request.prompt)
            let fits = await SystemSetupAssistantModel.fitsWindow(request)
            log("FM setup rare syllables, a half of \(half.count): list \(counted); the check says \(fits ? "fits" : "does not fit"); by the byte bound \(SetupBudget.conservativelyFits(request) ? "fits" : "does not fit")")
            XCTAssertTrue(fits)
            XCTAssertTrue(SetupBudget.conservativelyFits(request))
        }
    }

    /// Records what the system model was asked and how each request ended, so the test can see the split without reaching into the controller:
    /// answered, refused for its size (`contextTooLong`), or failed some other way (the error is kept, so a refusal, a timeout or a decoding
    /// failure of a half is not mistaken for a half that went well).
    final class RecordingModel: SetupAssistantModel, @unchecked Sendable {
        enum Outcome: Equatable, CustomStringConvertible {
            case answered, tooLong, failed(String)
            var description: String {
                switch self {
                case .answered: "answered"
                case .tooLong: "too long"
                case let .failed(text): "failed (\(text))"
                }
            }
        }
        private let lock = NSLock()
        private var _calls: [(count: Int, outcome: Outcome)] = []
        let inner: any SetupAssistantModel
        init(_ inner: any SetupAssistantModel) { self.inner = inner }
        var calls: [(count: Int, outcome: Outcome)] { lock.withLock { _calls } }
        func availability() -> ExplainAvailability { inner.availability() }
        func suggestions(for request: SetupBatchRequest) async throws -> [SetupSuggestionDraft] {
            do {
                let drafts = try await inner.suggestions(for: request)
                lock.withLock { _calls.append((request.keys.count, .answered)) }
                return drafts
            } catch {
                let outcome: Outcome = (error as? ExplainFailure) == .contextTooLong ? .tooLong : .failed(String(describing: error))
                lock.withLock { _calls.append((request.keys.count, outcome)) }
                throw error
            }
        }
    }

    /// The sheet's own run over ten rare-syllable services with the real system model: the first request is refused for its size, then the same
    /// services go in two requests of five that the window takes and the model answers, and the run ends with all ten explained.
    func testRealTenRareSyllableServicesAreSplitIntoTwoFivesBySheetsRun() async throws {
        guard #available(macOS 26.4, *) else { throw XCTSkip("tokenCount needs macOS 26.4") }
        let recorder = RecordingModel(SystemSetupAssistantModel())
        let rows = worstBatch(.rareSpaced)
        let controller = await SetupAssistantController(model: recorder, rows: { rows }, collections: { ([], []) }, commit: { _ in nil }, enrich: { $0.local })
        await controller.start()
        let end = Date().addingTimeInterval(180)
        while await controller.phase != .finished, Date() < end { try await Task.sleep(for: .milliseconds(200)) }
        let calls = recorder.calls
        let phase = await controller.phase
        let notes = await controller.notes.count
        let missing = await controller.unexplainedCount
        log("FM setup rare syllables through the sheet's run: \(calls.map { "\($0.count) \($0.outcome)" }); phase \(phase), notes \(notes), without explanation \(missing)")
        XCTAssertEqual(phase, .finished, "the run ended; it did not time out waiting")
        XCTAssertEqual(calls.map(\.count), [10, 5, 5])
        XCTAssertEqual(calls.map(\.outcome), [.tooLong, .answered, .answered], "only the whole ten was refused for its size, and both halves were answered, not failed some other way")
        XCTAssertEqual(notes, 10, "every service has its explanation")
        XCTAssertEqual(missing, 0, "and none is left without one")
    }
}
