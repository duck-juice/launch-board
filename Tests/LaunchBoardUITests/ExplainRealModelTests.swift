import XCTest
import FoundationModels
@testable import LaunchBoard
import LaunchBoardCore

/// Opt-in: `LAUNCH_BOARD_FM_TEST=1 scripts/test.sh`. These call the real on-device Apple Intelligence model with synthetic facts
/// only (invented labels, no definition files, nothing read from this Mac's services). They are skipped by default so the normal
/// suite never depends on the model, the setting or the machine. Output is printed so a run leaves evidence.
final class ExplainRealModelTests: XCTestCase {
    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["LAUNCH_BOARD_FM_TEST"] == "1" else {
            throw XCTSkip("Opt-in: calls the on-device Apple Intelligence model (set LAUNCH_BOARD_FM_TEST=1)")
        }
        guard SystemExplainModel().availability().isAvailable else {
            throw XCTSkip("Apple Intelligence is not available here: \(String(describing: SystemExplainModel().availability()))")
        }
    }

    /// stderr is unbuffered, so the evidence survives however the runner ends the process.
    func log(_ items: Any...) { FileHandle.standardError.write(Data((items.map { "\($0)" }.joined(separator: " ") + "\n").utf8)) }

    let syntheticFacts = ExplainFacts(label: "dev.example.sync", domain: "gui/501", sourceKind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.",
                                      appName: "Sync Studio", signature: .thirdParty, state: .failed, termination: .exitCode(78), hasPID: false, scheduled: false,
                                      definition: ExplainDefinitionSummary(runAtLoad: true, keepAlive: .conditional(["SuccessfulExit"])), tcpPorts: nil)

    func collect(_ request: ExplainRequest) async throws -> (draft: ServiceExplanationDraft, snapshots: Int, seconds: Double) {
        let start = Date()
        var last = ServiceExplanationDraft()
        var snapshots = 0
        for try await draft in SystemExplainModel().explanation(for: request) { last = draft; snapshots += 1 }
        return (last, snapshots, Date().timeIntervalSince(start))
    }

    func testRealAvailabilityIsReportedFromTheFramework() {
        let model = SystemExplainModel()
        log("FM availability:", model.availability(), "| contextSize:", SystemLanguageModel.default.contextSize, "| ko_KR:", SystemLanguageModel.default.supportsLocale(Locale(identifier: "ko_KR")))
        XCTAssertTrue(model.availability().isAvailable)
    }

    func testRealServiceExplanationStreamsKoreanAndPassesTheOutputCheck() async throws {
        let request = ExplainPromptBuilder.serviceRequest(syntheticFacts)
        let result = try await collect(request)
        let explanation = ServiceExplanation.compose(result.draft)
        log("FM explanation (\(String(format: "%.1f", result.seconds))s, \(result.snapshots) snapshots, rewritten=\(explanation.rewritten), confidence=\(String(describing: explanation.confidence))):")
        log(explanation.text)
        XCTAssertFalse(explanation.isEmpty)
        XCTAssertGreaterThan(result.snapshots, 1, "the answer streams in more than one piece")
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(explanation.text))
        XCTAssertNotNil(explanation.text.range(of: #"\p{Hangul}"#, options: .regularExpression), "the answer is Korean")
        XCTAssertLessThanOrEqual(result.draft.unknowns.count, 3)
        XCTAssertFalse(explanation.text.contains("/Users/"))
    }

    func testRealAttentionSummaryNamesOnlyListedServices() async throws {
        let candidates = (0..<25).map { index -> AttentionCandidate in
            index < 6 ? AttentionCandidate(id: "local|gui/501/dev.example.fail\(index)", label: "dev.example.fail\(index)", displayName: "Fail \(index)", state: .failed,
                                           termination: index % 2 == 0 ? .exitCode(78) : .signal(9), sourceKind: .appInstalled)
                      : AttentionCandidate(id: "local|gui/501/dev.example.unknown\(index)", label: "dev.example.unknown\(index)", displayName: "Unknown \(index)", state: .running,
                                           termination: .success, sourceKind: .unclassified, evidence: "실행 파일 위치와 서명으로 출처를 판단할 근거가 부족합니다.")
        }
        let selection = AttentionSelector.select(candidates)
        let request = ExplainPromptBuilder.attentionRequest(selection)
        var last = AttentionSummaryDraft()
        let start = Date()
        for try await draft in SystemExplainModel().attentionSummary(for: request) { last = draft }
        let summary = AttentionSummary.compose(last, allowed: request.allowed)
        log("FM attention summary (\(String(format: "%.1f", Date().timeIntervalSince(start)))s, \(selection.items.count) items):")
        log(summary.overview.joined(separator: " "))
        for priority in summary.priorities { log(" -", priority.label, ":", priority.reason) }
        XCTAssertFalse(summary.priorities.isEmpty, "at least one listed service was named")
        XCTAssertFalse(summary.isEmpty)
        XCTAssertTrue(summary.priorities.allSatisfy { priority in request.allowed.values.contains { $0.label == priority.label } })
        XCTAssertLessThanOrEqual(summary.priorities.count, 3)
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(summary.overview.joined(separator: " ")))
    }

    func testRealAttentionSummaryWithTheDefinitionProblemLine() async throws {
        let candidates = (0..<8).map { index in
            AttentionCandidate(id: "local|gui/501/dev.example.fail\(index)", label: "dev.example.fail\(index)", displayName: "Fail \(index)", state: .failed, termination: .exitCode(78), sourceKind: .appInstalled)
        }
        let selection = AttentionSelector.select(candidates, definitionIssues: DefinitionIssueCounts(warnings: 5, empty: 2))
        let request = ExplainPromptBuilder.attentionRequest(selection)
        log("FM attention input:\n" + request.prompt)
        var last = AttentionSummaryDraft()
        for try await draft in SystemExplainModel().attentionSummary(for: request) { last = draft }
        let summary = AttentionSummary.compose(last, allowed: request.allowed)
        log("FM attention summary with definition line:")
        log(summary.overview.joined(separator: " "))
        for priority in summary.priorities { log(" -", priority.label, ":", priority.reason) }
        XCTAssertFalse(summary.isEmpty)
        XCTAssertTrue(summary.priorities.allSatisfy { priority in request.allowed.values.contains { $0.label == priority.label } })
    }

    func testRealInputStaysFarUnderTheContextWindow() async throws {
        guard #available(macOS 26.4, *) else { throw XCTSkip("tokenCount needs macOS 26.4") }
        let model = SystemLanguageModel.default
        var huge = syntheticFacts
        huge.evidence = String(repeating: "근거 문장 ", count: 100)
        huge.tcpPorts = Array(1...300)
        huge.hasPID = true
        huge.state = .running
        let service = ExplainPromptBuilder.serviceRequest(huge)
        let attention = ExplainPromptBuilder.attentionRequest(AttentionSelector.select((0..<60).map {
            AttentionCandidate(id: "local|gui/501/dev.example.service.with.a.rather.long.label.number.\($0)", label: "dev.example.service.with.a.rather.long.label.number.\($0)", state: .failed,
                               termination: .signal(9), sourceKind: .unclassified, evidence: "")
        }))
        for request in [service, attention] {
            let tokens = try await model.tokenCount(for: Instructions(request.instructions)) + model.tokenCount(for: request.prompt)
            let schemaTokens = try await request.kind == .service ? model.tokenCount(for: GeneratedServiceExplanation.generationSchema) : model.tokenCount(for: GeneratedAttentionSummary.generationSchema)
            log("FM tokens \(request.kind): instructions+prompt=\(tokens) schema=\(schemaTokens) window=\(model.contextSize)")
            XCTAssertLessThan(tokens + schemaTokens, model.contextSize / 2, "input and schema take under half the window, leaving room for the answer")
        }
    }

    func testRealOversizedInputMapsToAPlainFailure() async throws {
        let oversized = ExplainRequest(kind: .service, instructions: ExplainPromptBuilder.serviceInstructions, prompt: String(repeating: "서비스 사실 문장입니다. ", count: 6_000))
        do {
            _ = try await collect(oversized)
            XCTFail("an input far over the window must not succeed")
        } catch let failure as ExplainFailure {
            log("FM oversized input →", failure)
            XCTAssertEqual(failure, .contextTooLong)
        } catch {
            XCTFail("the framework error must be mapped, got \(type(of: error)): \(error)")
        }
    }

    /// Records which error type this system throws for an over-long input (LanguageModelError on macOS 27, GenerationError before),
    /// so the mapping in `SystemExplainModel.failure(from:)` is checked against the real framework and not only the documentation.
    func testRealFrameworkErrorTypeForOversizedInput() async throws {
        let session = LanguageModelSession(instructions: "한국어로 짧게 답합니다.")
        do {
            _ = try await session.respond(to: String(repeating: "서비스 사실 문장입니다. ", count: 6_000))
            XCTFail("an input far over the window must not succeed")
        } catch {
            log("FM raw oversized error type:", type(of: error), "→ mapped:", SystemExplainModel.failure(from: error))
            XCTAssertEqual(SystemExplainModel.failure(from: error) as? ExplainFailure, .contextTooLong)
        }
    }

    func testRealCancellationStopsTheStream() async throws {
        let request = ExplainPromptBuilder.serviceRequest(syntheticFacts)
        let task = Task { () -> Int in
            var seen = 0
            for try await _ in SystemExplainModel().explanation(for: request) { seen += 1; if seen == 1 { break } }
            return seen
        }
        let seen = try await task.value
        XCTAssertEqual(seen, 1)
        // Breaking out of the loop ends the stream; a new request afterwards works (no stuck session).
        let again = try await collect(request)
        XCTAssertFalse(again.draft.identity?.isEmpty ?? true)
    }
}
