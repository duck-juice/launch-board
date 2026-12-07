import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// Persona round 1, item 2 (D-0028): the state and observation words are explained where they are used — a Help window, tooltips on the
/// status bar and the inspector, and the reason a row is under ‘주의 필요’. The wording is the one the board already uses, never a new term.
@MainActor
final class GlossaryHelpTests: XCTestCase {
    func testTheGlossaryExplainsEveryStateAndObservationTerm() {
        let terms = GlossaryHelpView.entries.map(\.term)
        for required in ["실행 중", "대기", "예약 대기", "미등록", "실패", "실행 미확인", "건강 상태 미확인", "주의 필요", "현재 관측", "지난 관측", "마지막 확인 (이 Mac)", "마지막 관측 (원격)", "묶음 상태"] {
            XCTAssertTrue(terms.contains(required), "\(required) is missing from the glossary: \(terms)")
        }
        XCTAssertEqual(Set(terms).count, terms.count, "each term once")
        for entry in GlossaryHelpView.entries { XCTAssertFalse(entry.meaning.trimmingCharacters(in: .whitespaces).isEmpty, entry.term) }
        for state in [RunState.running, .waiting, .scheduled, .stopped, .failed] { XCTAssertTrue(terms.contains(state.rawValue), "the run state \(state.rawValue) is listed under its own name") }
    }

    func testTheGlossaryReusesTheBoardsOwnWording() {
        let text = GlossaryHelpView.entries.map { $0.term + " " + $0.meaning }.joined(separator: "\n")
        XCTAssertTrue(text.contains(ObservationHelp.lastObservationMeaning), "the one sentence every ‘지난 관측’ explanation uses")
        XCTAssertFalse(text.contains("연결이 끊긴 것이지"), "a last observation is not only a dropped connection (collection failure and ageing count too)")
        XCTAssertTrue(text.contains("건강 상태는 아직 확인하지 않습니다"), "the inspector's health line")
        XCTAssertTrue(text.contains("실행 중이라고 합산하지 않습니다"), "the group badge tooltip (D-0026)")
        for group in AttentionGroup.allCases { XCTAssertTrue(text.contains(group.title), "‘주의 필요’ names its reason \(group.title)") }
        XCTAssertTrue(text.contains("10초"), "how often the board checks, as the shortcuts window says")
    }

    func testTheInlineHelpTextsExistAndSayWhatTheGlossarySays() {
        XCTAssertTrue(ObservationHelp.freshness.contains("현재 관측"))
        XCTAssertTrue(ObservationHelp.freshness.contains("지난 관측"))
        XCTAssertEqual(ObservationHelp.lastObservationMeaning, "연결 끊김·수집 실패·관측 노후화로 남은 마지막 값이며, 서비스 정지를 뜻하지 않습니다")
        XCTAssertTrue(ObservationHelp.freshness.contains(ObservationHelp.lastObservationMeaning))
        XCTAssertTrue(InspectorView.lastObservationBanner(at: nil).contains(ObservationHelp.lastObservationMeaning), "the inspector banner says the same")
        XCTAssertTrue(ObservationHelp.runState.contains("실행 미확인") || ObservationHelp.runState.contains("미확인"))
        XCTAssertTrue(ObservationHelp.healthState.contains("건강 상태는 아직 확인하지 않습니다"))
        XCTAssertTrue(ShortcutsHelpView.glossaryHint.contains("상태·관측 용어"), "the shortcuts window points at the glossary window")
        XCTAssertEqual(GlossaryHelpView.windowTitle, "상태·관측 용어")
    }

    func testARowUnderAttentionSaysWhyAndOthersDoNot() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let failed = try XCTUnwrap(model.rows.first { $0.current && $0.service.state == .failed })
        let reason = try XCTUnwrap(failed.attentionReason)
        XCTAssertTrue(reason.hasPrefix(AttentionGroup.failed.title), reason)
        XCTAssertTrue(reason.contains(AttentionGroup.failed.meaning), "the reason is the selector's own meaning, not a new rule")
        let fine = try XCTUnwrap(model.rows.first { !$0.needsAttention })
        XCTAssertNil(fine.attentionReason)
        let stale = try XCTUnwrap(model.rows.first { !$0.current && AttentionSelector.group(for: $0.attentionCandidate) != nil })
        XCTAssertNil(stale.attentionReason, "a last observation is not counted, so it has no reason")
    }
}
