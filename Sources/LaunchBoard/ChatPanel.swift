import SwiftUI
import AppKit
import LaunchBoardCore

// The Apple Intelligence conversation lives in the inspector panel, as its "대화" tab (D-0024, which revises D-0022's window tab): the
// service list stays on screen beside it, and the conversation knows what is selected. This file holds the entry points that open it.

/// The toolbar button for the conversation: opens the inspector on its conversation tab (already open, only the tab changes; it never
/// closes it: ⌘L and ⌥⌘I fold the panel). A plain `Button`: menu-style toolbar controls lose their label on macOS 26 and later (D-0021).
struct ChatToolbarButton: View {
    @ObservedObject var ui: BoardUIState

    var body: some View {
        Button { ui.showChat() } label: {
            Label("Apple Intelligence 대화", systemImage: "sparkles")
        }
        .accessibilityLabel("Apple Intelligence 대화")
        .accessibilityValue(ui.inspectorShown && ui.inspectorPane == .chat ? "열림" : "닫힘")
        .help("Apple Intelligence와 대화하는 인스펙터 탭 열기 (\(AppShortcut.chat.display))")
    }
}

/// The app menu item (⇧⌘A). It also brings the board window forward, or opens it when it was closed, since the conversation is in it.
struct ChatMenuItem: View {
    @ObservedObject var ui: BoardUIState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Apple Intelligence 대화 열기") {
            ui.showChat()
            openWindow(id: "board")
            NSApp.activate()
        }
        .keyboardShortcut(AppShortcut.chat.key, modifiers: AppShortcut.chat.modifiers)
    }
}

/// The inspector's conversation tab: the selection chip and the conversation.
struct ChatPanel: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var ui: BoardUIState

    /// A floor under the panel's size. Without one, the split view asks the conversation for its minimum size with a width of zero, where
    /// every line of text wraps at each letter and the minimum height is thousands of points: the layout never settles and AppKit aborts.
    static let minimumSize = CGSize(width: 280, height: 300)

    var body: some View {
        ChatView(model: model, chat: ui.chat)
            .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
    }
}
