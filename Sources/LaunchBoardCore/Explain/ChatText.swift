import Foundation

// What a person types into the chat, what the model answers, and the history that is cut to fit the on-device window.
// Everything that reaches the model passes `ChatSanitizer`; everything the model writes is checked before it is shown.

/// Line-wise cleaning shared by the input and the reply: the sanitizers join a text into one line, but a chat message keeps its line breaks.
enum ChatLines {
    /// Runs `transform` on every line, drops blank lines at both ends and keeps at most one blank line in a row.
    static func map(_ text: String, _ transform: (String) -> String) -> String {
        var out: [String] = []
        var blank = false
        for line in text.components(separatedBy: .newlines) {
            let value = transform(line)
            if value.isEmpty {
                blank = !out.isEmpty
                continue
            }
            if blank { out.append("") }
            blank = false
            out.append(value)
        }
        return out.joined(separator: "\n")
    }

    static func words(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    static func cap(_ text: String, _ limit: Int) -> (text: String, cut: Bool) {
        text.count > limit ? (String(text.prefix(max(0, limit - 1))) + "…", true) : (text, false)
    }
}

/// What the person typed, as it is shown and sent: no environment values, no tokens, the home folder as `~`, and a length cap.
public struct ChatInput: Sendable, Equatable {
    public var text: String
    /// Something was hidden or rewritten (extra spaces do not count), so the person can be told.
    public var changed: Bool
    public var truncated: Bool
    public var isEmpty: Bool { text.isEmpty }
}

public enum ChatInputSanitizer {
    public static let maxCharacters = 500
    /// A pasted wall of text is cut before any pattern runs over it.
    static let scanLimit = 4_000

    public static func clean(_ raw: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> ChatInput {
        let scanned = String(raw.prefix(scanLimit))
        let cleaned = ChatLines.map(scanned) { ChatSanitizer.clean($0, limit: scanLimit, home: home) }
        let capped = ChatLines.cap(cleaned, maxCharacters)
        // The characters are capped first; a question of characters that cost more than a token each is then cut by its estimated tokens.
        let fitted = ChatTokenEstimate.cap(capped.text, tokens: ChatBudget.questionTokens)
        return ChatInput(text: fitted.text, changed: ChatLines.words(scanned) != ChatLines.words(cleaned), truncated: capped.cut || fitted.cut || raw.count > scanLimit)
    }
}

/// What the model answered, after the output check. Health and "safe to delete" claims are replaced sentence by sentence as in the
/// service explanation; a line keeps its list marker, and line breaks stay.
public struct ChatReply: Sendable, Equatable {
    public static let maxCharacters = 900
    static let scanLimit = 6_000

    public var text: String
    public var rewritten: Bool
    /// Judged on what the model wrote before any replacement: a Korean replacement sentence does not make an English answer Korean.
    public var language: ExplainLanguage.Verdict
    public var isEmpty: Bool { text.isEmpty }

    private static let listMarker = try! NSRegularExpression(pattern: #"^\s*(?:[-*•]|\d{1,2}[.)])\s+"#)
    /// A whole token "S" plus one or two digits: the handle the instructions give a service in the attention list.
    private static let internalCode = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])S[0-9]{1,2}(?![0-9A-Za-z])"#)

    /// Whether an "S3" in a sentence names a product ("AWS S3", "S3 bucket") rather than a listed service: a plain English word on either
    /// side of it. A word after it that is part of the service's own label ("S3 fail2" for "dev.example.fail2") is not a product.
    private static func looksLikeProductName(in text: String, code range: Range<String.Index>, label: String?) -> Bool {
        func plainWord(_ word: Substring) -> Bool { word.count >= 2 && word.allSatisfy { $0.isASCII && $0.isLetter } }
        let head = text[..<range.lowerBound]
        if head.last == " ", let previous = head.split(separator: " ").last, plainWord(previous) { return true }
        let tail = text[range.upperBound...]
        if tail.first == " ", let next = tail.split(separator: " ", maxSplits: 1).first, plainWord(next), label.map({ !$0.contains(next) }) ?? true { return true }
        return false
    }

    /// The handles ("S1") are for the model; a person never saw them. An echoed one is replaced by the service's label (or dropped when
    /// the label follows it anyway, or when the list never had that handle). Without a list there are no handles, so nothing changes,
    /// and a code that sits next to an English word ("AWS S3", "S3 bucket") is taken for a product name and left alone.
    static func replacingCodes(_ text: String, codes: [String: String]) -> String {
        guard !codes.isEmpty else { return text }
        var result = text
        for found in internalCode.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(found.range, in: result) else { continue }
            let label = codes[String(result[range])]
            var end = range.upperBound
            var replacement = label ?? ""
            if let label, result[end...].drop(while: { $0 == " " }).hasPrefix(label) {
                replacement = ""
                while end < result.endIndex, result[end] == " " { end = result.index(after: end) }
            } else if looksLikeProductName(in: result, code: range, label: label) {
                continue
            } else if label == nil {
                while end < result.endIndex, result[end] == " " { end = result.index(after: end) }
            }
            result.replaceSubrange(range.lowerBound..<end, with: replacement)
        }
        return result
    }

    public static func compose(_ raw: String, codes: [String: String] = [:], home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> ChatReply {
        var written: [String] = []
        var rewritten = false
        let composed = ChatLines.map(replacingCodes(String(raw.prefix(scanLimit)), codes: codes)) { line in
            let cleaned = ChatSanitizer.clean(line, limit: scanLimit, home: home)
            guard !cleaned.isEmpty else { return "" }
            written.append(cleaned)
            var marker = ""
            var body = cleaned
            if let found = listMarker.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)), let range = Range(found.range, in: cleaned) {
                marker = String(cleaned[range]).trimmingCharacters(in: .whitespaces) + " "
                body = String(cleaned[range.upperBound...])
            }
            let checked = ExplainOutputGuard.soften(body)
            rewritten = rewritten || checked.rewritten
            return checked.text.isEmpty ? "" : marker + checked.text
        }
        return ChatReply(text: ChatLines.cap(composed, maxCharacters).text, rewritten: rewritten, language: ExplainLanguage.verdict(written.joined(separator: " ")))
    }
}

/// One finished question and answer.
public struct ChatTurn: Sendable, Equatable {
    public let user: String
    public let assistant: String
    public init(user: String, assistant: String) { self.user = user; self.assistant = assistant }
    var size: Int { user.count + assistant.count }
    /// What the turn is estimated to take of the window, whatever it is written in.
    public var tokens: Int { ChatTokenEstimate.tokens(user) + ChatTokenEstimate.tokens(assistant) }
}

/// How much of the roughly 4k-token window the history may take. The instructions, the tool's description and answer, the question
/// and a lookup result share the rest, so the history gets what the instructions leave, within a floor that always holds one full turn.
public enum ChatBudget {
    /// Characters, not tokens: Korean runs near a token per character or less, so this stays under the window with room for the answer.
    public static let contextCharacters = 3_400
    public static let maxHistoryCharacters = 2_400
    public static var minHistoryCharacters: Int { ChatInputSanitizer.maxCharacters + ChatReply.maxCharacters }

    // The same limits in estimated tokens (`ChatTokenEstimate`), which hold whatever the text is written in (Hangul run together and rare
    // characters excepted). What is left of the 4,096-token window after the tools' definitions (438), the longest answer (420) and the
    // fixed rules (356 counted) is shared by these four, and the measured worst cases (the report's table) keep a margin of 150 or more.
    /// The part of the instructions after the fixed rules: the board's facts and the selection.
    public static let instructionVariableTokens = 640
    /// The two lookup tools' answers, which may both come in one turn: together they stay within `SystemChatModel.toolOutputReserveTokens`
    /// (1,060). The definition-problem answer is the longer one, since it carries the app's explanation of each kind of problem.
    public static let serviceToolOutputTokens = 380
    public static let issueToolOutputTokens = 680
    /// The question the person typed: a question of the longest length the box takes (500 characters) written as ordinary Korean sentences,
    /// about 330 estimated tokens, is sent whole; only characters that cost more (Chinese, digits) are cut by it.
    public static let questionTokens = 400
    /// The earlier turns the model is shown: room for one full turn, a question and an answer of up to 420 tokens.
    public static let maxHistoryTokens = 1_000

    public static func historyCharacters(instructionsLength: Int) -> Int {
        min(max(contextCharacters - instructionsLength, minHistoryCharacters), maxHistoryCharacters)
    }
}

public enum ChatHistory {
    public struct Trimmed: Sendable, Equatable {
        public var kept: [ChatTurn]
        public var dropped: Int
    }

    /// Drops the oldest whole turns until the rest fits, without summarising them. A turn is never cut in half.
    /// The rest has to fit both the character budget and, when one is given, the estimated-token budget (Korean and Chinese text takes more
    /// of the window per character than Latin).
    public static func trim(_ turns: [ChatTurn], budget: Int, tokenBudget: Int = .max) -> Trimmed {
        var kept = turns
        var total = kept.reduce(0) { $0 + $1.size }
        var tokens = tokenBudget == .max ? 0 : kept.reduce(0) { $0 + $1.tokens }
        while total > budget || tokens > tokenBudget, let oldest = kept.first {
            total -= oldest.size
            if tokenBudget != .max { tokens -= oldest.tokens }
            kept.removeFirst()
        }
        return Trimmed(kept: kept, dropped: turns.count - kept.count)
    }
}
