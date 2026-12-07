import SwiftUI
import LaunchBoardCore

/// "내 서비스" is empty: the board says so instead of showing macOS's own services in its place (D-0024), and offers the other categories
/// of the current server scope as buttons with their counts. The row of buttons ends where `trailingAccessory` puts a view: the setup
/// assistant of the next task goes there; this task fills it with nothing.
struct MyServicesEmptyView<Accessory: View>: View {
    static var title: String { "아직 내 서비스로 표시한 것이 없습니다" }

    let scopeName: String
    let counts: [ServiceSourceKind: Int]
    let choose: (ServiceSourceKind) -> Void
    let trailingAccessory: () -> Accessory

    init(scopeName: String, counts: [ServiceSourceKind: Int], choose: @escaping (ServiceSourceKind) -> Void, @ViewBuilder trailingAccessory: @escaping () -> Accessory) {
        self.scopeName = scopeName; self.counts = counts; self.choose = choose; self.trailingAccessory = trailingAccessory
    }

    private var choices: [MyServicesEmptyState.Choice] { MyServicesEmptyState.choices(counts) }

    var body: some View {
        ContentUnavailableView {
            Label(Self.title, systemImage: "person.crop.circle.badge.checkmark")
        } description: {
            VStack(spacing: 6) {
                Text("서비스를 선택해 우클릭한 뒤 ‘내 서비스에 추가’를 고르거나, 인스펙터의 ‘내 서비스’ 체크를 켜세요.")
                if !choices.isEmpty {
                    Text("\(scopeName)의 서비스를 분류별로 볼 수 있습니다.").font(.callout).foregroundStyle(.secondary)
                }
            }
        } actions: {
            // Two buttons to a row, always: a layout that chose between one row and several by the width it was offered made the split view's
            // minimum size flip back and forth, and AppKit aborted on the layout loop.
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(Array(choices.enumerated()).filter { $0.offset % 2 == 0 }, id: \.element.kind) { pair in
                    GridRow {
                        button(pair.element)
                        if choices.indices.contains(pair.offset + 1) { button(choices[pair.offset + 1]) } else { Color.clear.frame(width: 0, height: 0) }
                    }
                }
                GridRow { trailingAccessory().gridCellColumns(2) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func button(_ choice: MyServicesEmptyState.Choice) -> some View {
        Button { choose(choice.kind) } label: {
            Text("\(choice.kind.title) \(choice.count)").monospacedDigit().frame(minWidth: 118)
        }
        .accessibilityLabel("\(choice.kind.title) 서비스 \(choice.count)개 보기")
        .help("\(choice.kind.title) 목록으로 이동합니다")
    }
}

extension MyServicesEmptyView where Accessory == EmptyView {
    init(scopeName: String, counts: [ServiceSourceKind: Int], choose: @escaping (ServiceSourceKind) -> Void) {
        self.init(scopeName: scopeName, counts: counts, choose: choose) { EmptyView() }
    }
}
