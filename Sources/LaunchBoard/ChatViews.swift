import SwiftUI
import AppKit
import LaunchBoardCore

/// Where the chat says it came from, shown under the input like the explanation's disclosure.
private let chatDisclosure = "Apple Intelligence가 이 Mac 안에서 생성했습니다. 보드가 가진 사실만 사용하며 틀릴 수 있습니다. 대화는 저장되지 않고 이 앱을 끝내면 사라집니다."

/// The conversation: the chip naming what "이것" means, a list of messages (the person's on the right, the model's on the left), the input
/// box and the state of the on-device model. The inspector panel hosts it as its "대화" tab, so it is built for a narrow column.
struct ChatView: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var chat: ChatController
    /// Raised to give the input box the keyboard focus (an example question was chosen).
    @State private var focusToken = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            messageList
            Divider()
            composer
        }
        .onAppear {
            chat.refreshAvailability()
        }
        .onChange(of: chat.answers) { _, _ in AccessibilityNotification.Announcement("Apple Intelligence의 답변이 준비되었습니다").post() }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ChatSelectionChip(model: model)
                Spacer(minLength: 0)
                Button { chat.newConversation() } label: { Label("새 대화", systemImage: "square.and.pencil") }
                    .controlSize(.small)
                    .disabled(chat.messages.isEmpty && !chat.isResponding)
                    .help("지금까지의 대화를 지우고 새로 시작합니다")
            }
            if let status = chat.availability.statusText {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(status).foregroundStyle(.secondary)
                    Button("다시 확인") { chat.refreshAvailability() }.buttonStyle(.link)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
            if chat.truncatedHistory {
                Label("이전 대화 일부가 잘렸습니다", systemImage: "scissors").font(.callout).foregroundStyle(.secondary)
                    .help("모델이 한 번에 읽는 양에 한도가 있어 오래된 대화부터 요약 없이 뺐습니다. 위의 대화 기록은 그대로 보입니다.")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    // MARK: Messages

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if chat.messages.isEmpty {
                    emptyState
                } else {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(chat.messages) { message in ChatBubble(message: message).id(message.id) }
                    }
                    .padding(16)
                }
            }
            .onChange(of: chat.messages.last?.id) { _, id in if let id { proxy.scrollTo(id, anchor: .bottom) } }
            .onChange(of: chat.messages.last?.text) { _, _ in if let id = chat.messages.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.secondary).accessibilityHidden(true)
            Text("보드의 서비스에 대해 물어보세요").font(.title3.bold())
            Text("서비스 수, 출처별 개수, 주의가 필요한 서비스, 서비스 하나의 정체와 상태를 이 Mac 안의 Apple Intelligence가 보드가 가진 사실로 답합니다. 목록에서 고른 항목은 ‘이것’이라고 물으면 됩니다. 서비스를 시작하거나 멈추지는 않습니다.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            VStack(spacing: 6) {
                ForEach(["주의가 필요한 서비스가 뭐가 있어?", "출처별로 몇 개씩이야?", "이거 뭐야?"], id: \.self) { example in
                    Button(example) { chat.draft = example; focusToken += 1 }.buttonStyle(.link).disabled(!chat.availability.isAvailable)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
    }

    // MARK: Input

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice = chat.notice {
                HStack(spacing: 6) {
                    Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "info.circle").symbolRenderingMode(.multicolor).accessibilityHidden(true)
                    Text(notice.text).frame(maxWidth: .infinity, alignment: .leading)
                    Button { chat.dismissNotice() } label: { Label("알림 닫기", systemImage: "xmark").labelStyle(.iconOnly) }.buttonStyle(.borderless)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
            HStack(alignment: .bottom, spacing: 8) {
                ChatInputField(text: $chat.draft, placeholder: "물어보기 (⏎ 전송, ⇧⏎ 줄바꿈)", isEnabled: chat.availability.isAvailable,
                               focusToken: focusToken, onSend: send)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                if chat.isResponding {
                    ProgressView().controlSize(.small).padding(.bottom, 6)
                    Button { chat.cancel() } label: { Label("취소", systemImage: "stop.circle.fill").labelStyle(.iconOnly).font(.title2) }
                        .buttonStyle(.borderless).keyboardShortcut(.cancelAction).help("답변 생성을 멈춥니다 (esc)")
                } else {
                    Button(action: send) { Label("보내기", systemImage: "arrow.up.circle.fill").labelStyle(.iconOnly).font(.title2) }
                        .buttonStyle(.borderless).foregroundStyle(chat.canSend ? Color.accentColor : Color.secondary)
                        .disabled(!chat.canSend).help("질문을 보냅니다 (⏎)")
                }
            }
            Text(chatDisclosure).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func send() {
        chat.send { ChatContext.make(model: model) }
    }
}

/// "선택: oMLX", "선택: 3개" or the server's name: what "이것" and "이 서비스" mean in the next question. It reads the same selection the
/// instructions carry, so what is shown is what the model is told.
struct ChatSelectionChip: View {
    @ObservedObject var model: BoardModel

    var body: some View {
        let selection = ChatContext.selection(model: model).selection
        Label {
            Text(selection.chipText).lineLimit(1).truncationMode(.tail)
        } icon: {
            Image(systemName: selection.serverName != nil ? "server.rack" : selection.isEmpty ? "circle.dashed" : "checkmark.circle").accessibilityHidden(true)
        }
        .font(.callout)
        .foregroundStyle(selection.isEmpty ? .secondary : .primary)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .help(selection.isEmpty ? "목록에서 서비스를 고르면 ‘이것’이 그 서비스를 뜻합니다" : "‘이것’·‘이 서비스’라고 물으면 이 항목을 뜻합니다 (한 번에 5개까지 전달)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("대화가 보는 선택 항목")
        .accessibilityValue(selection.chipText)
    }
}

/// The model's text as it is drawn. Models write a little Markdown (bold, code), which is shown; but the text is not trusted, so a
/// link in it (`[text](url)` or `<url>`) is reduced to its words and nothing in a message can be clicked.
enum ChatMarkdown {
    static func attributed(_ text: String) -> AttributedString {
        var result = (try? AttributedString(markdown: text, options: .init(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        // Collected first: the runs cannot be changed while they are walked.
        for range in result.runs.filter({ $0.link != nil || $0.imageURL != nil }).map(\.range) {
            result[range].link = nil
            result[range].imageURL = nil
        }
        return result
    }
}

/// One message. The text is the checked one; what the check replaced, and an answer that stopped early, are said under it.
struct ChatBubble: View {
    let message: ChatController.Message

    private var mine: Bool { message.role == .user }

    private var text: AttributedString { ChatMarkdown.attributed(message.text) }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if mine { Spacer(minLength: 56) }
            VStack(alignment: .leading, spacing: 4) {
                if message.streaming, message.text.isEmpty {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("답을 만드는 중…").foregroundStyle(.secondary) }
                } else {
                    Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        // Defence in depth: whatever a message holds, opening a URL from it does nothing.
                        .environment(\.openURL, OpenURLAction { _ in .discarded })
                }
                if message.interrupted { Text("생성이 중단되어 여기까지만 보입니다.").font(.caption).foregroundStyle(.orange) }
                if message.rewritten { Text("정상·안전 여부나 삭제 가능 여부를 단정한 문장은 확인되지 않았다는 문장으로 바꿨습니다.").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(mine ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: 680, alignment: mine ? .trailing : .leading)
            if !mine { Spacer(minLength: 56) }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel((mine ? "내 질문. " : "Apple Intelligence의 답. ") + (message.text.isEmpty ? "답을 만드는 중" : message.text))
    }
}
