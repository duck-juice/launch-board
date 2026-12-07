import SwiftUI
import LaunchBoardCore

/// Help ▸ 상태·관측 용어 (persona round 1, item 2; D-0028): one screen that says what the board's state and observation words mean. Every
/// sentence here is one the board already shows next to the value (the inspector's banners and captions, the status bar, the group badge of
/// D-0026, the ‘주의 필요’ summary), so the window never introduces a term the screen does not use.
struct GlossaryHelpView: View {
    static let windowTitle = "상태·관측 용어"
    struct Entry: Identifiable { let term: String; let meaning: String; var id: String { term } }
    static let runStates: [Entry] = [
        Entry(term: RunState.running.rawValue, meaning: "launchd에 등록되어 있고 프로세스가 있습니다. 프로세스 실행 여부만 보며 HTTP 응답이나 업무 성공을 뜻하지 않습니다."),
        Entry(term: RunState.waiting.rawValue, meaning: "launchd에 등록되어 있지만 지금은 프로세스가 없고 마지막 종료는 정상(0)이었습니다. 조건(요청·소켓·파일 감시 등)이 맞으면 launchd가 띄웁니다."),
        Entry(term: RunState.scheduled.rawValue, meaning: "예약 작업(StartInterval·StartCalendarInterval)으로 등록되어 다음 실행 시각을 기다립니다."),
        Entry(term: RunState.stopped.rawValue, meaning: "정의 파일은 있지만 현재 세션의 launchd에 등록되어 있지 않습니다. 시작하면 정의 파일로 등록한 뒤 실행합니다."),
        Entry(term: RunState.failed.rawValue, meaning: "프로세스가 없고 마지막 종료가 비정상입니다(종료 코드나 신호를 함께 표시). 로그를 확인하세요."),
        Entry(term: "실행 미확인", meaning: "이 서비스의 실행 상태를 관측하지 못했습니다(구버전 수집기, 권한 제한, 조회 실패). 정상도 정지도 아니며 ‘—’나 ‘미확인’으로 표시합니다."),
        Entry(term: "건강 상태 미확인", meaning: "건강 상태는 아직 확인하지 않습니다. 프로세스 실행 여부만으로 HTTP 응답이나 업무 성공을 정상으로 추정하지 않습니다. 건강 상태 확인은 후속 버전에서 제공합니다."),
        Entry(term: "주의 필요", meaning: "다음 네 가지 사유 중 하나에 들어온 서비스입니다 — " + AttentionGroup.allCases.map { "\($0.title): \($0.meaning)" }.joined(separator: " · ")
              + ". 지난 관측은 제외했고 실행 상태와 출처만 보며 서비스 건강 상태는 별도로 확인하지 않습니다. 인스펙터 정보 탭 맨 위에 그 행의 사유를 표시합니다."),
    ]
    static let observation: [Entry] = [
        Entry(term: "현재 관측", meaning: "그 시각에 서버(또는 이 Mac의 수집기)에 연결해 읽은 값입니다. 앱이 실행 중이면 10초마다 서비스 상태와 각 서버 연결을 확인합니다."),
        Entry(term: "지난 관측", meaning: ObservationHelp.lastObservationMeaning + ". 현재 상태가 아닐 수 있습니다. 시계 표시와 흐린 글자로 구별하고 ‘주의 필요’ 집계에서 제외합니다."),
        Entry(term: "마지막 확인 (이 Mac)", meaning: "이 Mac의 목록을 마지막으로 읽은 시각(이 Mac의 시계)입니다. 수집기 모드에서는 수집기 스냅샷의 관측 시각입니다."),
        Entry(term: "마지막 관측 (원격)", meaning: "원격 Mac의 수집기가 마지막으로 관측한 시각을 이 Mac의 시계로 환산한 값입니다. 두 Mac의 벽시계를 직접 비교하지 않으므로 시계 차이로 새것·오래된 것이 바뀌지 않습니다."),
        Entry(term: "묶음 상태", meaning: "앱·그룹으로 묶은 줄의 상태입니다(D-0026). 묶음 N개의 상태이며 하나라도 미확인이거나 지난 관측이면 그 상태를 그대로 보이고, 실행 중이라고 합산하지 않습니다. 합계(CPU·메모리)는 값이 없는 서비스가 하나라도 있으면 내지 않습니다."),
    ]
    static var entries: [Entry] { runStates + observation }

    var body: some View {
        Form {
            Section("실행 상태·주의 필요") { ForEach(Self.runStates) { row($0) } }
            Section("관측 시각") { ForEach(Self.observation) { row($0) } }
            Section {
                Text("관측 시각 옆과 인스펙터의 ‘실행 상태’·‘건강 상태’ 행에 마우스를 올리면 같은 설명이 보입니다.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 640)
    }

    func row(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.term).font(.headline)
            Text(entry.meaning).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// One-line tooltips for the places the words are used (status bar, inspector). The same sentences as the glossary window.
enum ObservationHelp {
    /// The one sentence for ‘지난 관측’ everywhere (glossary, status-bar tooltip, inspector banner): a last observation is left behind by a dropped
    /// connection, a failed collection or an observation that aged past its interval (`FeedClock.isFresh`), and says nothing about the service.
    static let lastObservationMeaning = "연결 끊김·수집 실패·관측 노후화로 남은 마지막 값이며, 서비스 정지를 뜻하지 않습니다"
    static let freshness = "현재 관측 = 이 시각에 연결해 읽은 값 · 지난 관측 = " + lastObservationMeaning + ". 자세한 설명은 도움말 ▸ 상태·관측 용어."
    static let runState = "실행 중·대기·예약 대기·미등록·실패는 launchd 등록과 프로세스 유무로 판단합니다. ‘미확인’은 실행 상태를 관측하지 못한 것으로 정상도 정지도 아닙니다. 도움말 ▸ 상태·관측 용어."
    static let healthState = "건강 상태는 아직 확인하지 않습니다. 프로세스 실행 여부만으로 HTTP 응답이나 업무 성공을 정상으로 추정하지 않습니다. 건강 상태 확인은 후속 버전에서 제공합니다."
}

extension BoardRow {
    /// Why this row is under ‘주의 필요’ (its group's title and meaning, from `AttentionSelector`), or nil when it is not counted. No new rule:
    /// the same decision as the sidebar filter and the counts.
    var attentionReason: String? {
        guard needsAttention, let group = AttentionSelector.group(for: attentionCandidate) else { return nil }
        return "\(group.title) · \(group.meaning)"
    }
}
