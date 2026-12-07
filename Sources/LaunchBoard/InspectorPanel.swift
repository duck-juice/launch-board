import SwiftUI
import LaunchBoardCore

/// The inspector panel on the right of the board: a "정보 | 대화" switch over the information of what is selected (a service, several
/// services or a server) and the conversation about it. ⌘L and ⌥⌘I fold the whole panel and leave the tab as it is.
struct InspectorPanel: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var ui: BoardUIState

    var body: some View {
        VStack(spacing: 0) {
            Picker("인스펙터 탭", selection: $ui.inspectorPane) {
                ForEach(InspectorPane.allCases, id: \.self) { pane in Text(pane.rawValue).tag(pane) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityLabel("인스펙터 탭")
            .help("정보: 선택한 서비스나 서버의 상세 · 대화: 선택한 항목에 대해 Apple Intelligence에게 묻기")
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
            Divider()
            switch ui.inspectorPane {
            case .info: InspectorView(model: model, ui: ui)
            case .chat: ChatPanel(model: model, ui: ui)
            }
        }
    }
}
