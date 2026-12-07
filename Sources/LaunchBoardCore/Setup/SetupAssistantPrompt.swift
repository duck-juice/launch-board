import Foundation

// What the setup assistant tells the on-device model about a batch of services, and what it does with the answer. The model only describes and
// suggests: the answer becomes a note beside a row (SetupNote). Nothing here, and nothing the model writes, can mark a service or change a list.

/// What the model thinks a service is to the person. Only `mine` gets a badge in the sheet, and nothing is ever checked for the person.
public enum SetupSuggestion: String, Sendable, Equatable, CaseIterable {
    /// Looks like something the person set up themselves: a script, a Homebrew service, a tool they run.
    case mine
    /// Looks like a helper an installed app registered for its own use.
    case appHelper
    /// The facts do not say.
    case unsure

    public var title: String {
        switch self {
        case .mine: "내 서비스"
        case .appHelper: "앱의 도우미"
        case .unsure: "판단 어려움"
        }
    }
}

/// One entry of the model's answer, before the output check. `serviceID` holds the batch code ("C3") the request gave the service.
public struct SetupSuggestionDraft: Sendable, Equatable {
    public var serviceID: String
    public var explanation: String
    public var suggestion: SetupSuggestion
    public var reason: String
    public init(serviceID: String, explanation: String, suggestion: SetupSuggestion, reason: String) {
        self.serviceID = serviceID; self.explanation = explanation; self.suggestion = suggestion; self.reason = reason
    }
}

/// What the sheet shows beside a row, after the output check.
public struct SetupNote: Sendable, Equatable {
    public var explanation: String
    public var suggestion: SetupSuggestion
    public var reason: String
    /// A sentence about health or about deleting was replaced by the board's neutral one.
    public var rewritten: Bool
    public init(explanation: String, suggestion: SetupSuggestion, reason: String, rewritten: Bool = false) {
        self.explanation = explanation; self.suggestion = suggestion; self.reason = reason; self.rewritten = rewritten
    }
}

/// One request: ten services (or the last, fewer), as text. The codes are the model's only handle on a service, so a name it garbles or
/// invents maps to nothing.
public struct SetupBatchRequest: Sendable, Equatable {
    public var instructions: String
    public var prompt: String
    /// Code ("C1") to the candidate's key, in the order of the list.
    public var codes: [String: String]
    public var keys: [String]
    public init(instructions: String, prompt: String, codes: [String: String], keys: [String]) {
        self.instructions = instructions; self.prompt = prompt; self.codes = codes; self.keys = keys
    }
}

/// How much of the on-device model's 4,096-token window a batch may use. Input is the instructions and the list; the schema of the answer
/// (351 tokens, measured) and the longest answer come on top. `fits` is the check the whole request must pass before it is sent
/// (`SystemSetupAssistantModel`); `inputTokens` and `lineTokens` are only the design target the fields are cut to.
public enum SetupBudget {
    public static let windowTokens = 4_096
    public static let inputTokens = 1_500
    public static let outputTokens = 800
    /// One list line, by the estimate of `ChatTokenEstimate`, which is rounded up. Ten of them and the fixed instructions stay under `inputTokens`.
    public static let lineTokens = 105
    /// How long one batch may take before it is given up ("설명 없음") and the next begins.
    public static let batchTimeout: Duration = .seconds(90)

    /// Whether a request whose three parts are `instructions`, `prompt` and `schema` tokens long, and the longest answer, fit the window.
    public static func fits(instructions: Int, prompt: Int, schema: Int, window: Int = windowTokens) -> Bool {
        instructions + prompt + schema + outputTokens <= min(window, windowTokens)
    }

    /// For the macOS versions that cannot count tokens (`tokenCount` is 26.4 and later): the fixed instructions and the schema at their
    /// measured size (352 and 351) plus a margin, and the list at one token for every UTF-8 byte. No text takes more: the tokenizer falls back
    /// to bytes, and the worst measured text (rare Hangul syllables apart by spaces) took 3,020 tokens for 10 lines of about 4,200 bytes. It
    /// is far above the real count for ordinary names (a line of Latin letters is about 0.4 token a byte), so it only turns a batch of ten
    /// into two of five when the names are long or written in a script that costs a token a byte.
    public static let instructionTokensBound = 400
    public static let schemaTokensBound = 400
    public static func conservativeTokens(_ text: String) -> Int { text.utf8.count + 2 }
    public static func conservativelyFits(_ request: SetupBatchRequest) -> Bool {
        fits(instructions: instructionTokensBound, prompt: conservativeTokens(request.prompt), schema: schemaTokensBound)
    }
}

/// The seam the sheet knows the model by, so the states of the sheet (running, failing, slow, cancelled) can be tested with a fake.
public protocol SetupAssistantModel: Sendable {
    func availability() -> ExplainAvailability
    /// One answer for a batch; cancelling the calling task stops the generation. Throws `ExplainFailure` or any framework error.
    func suggestions(for request: SetupBatchRequest) async throws -> [SetupSuggestionDraft]
}

/// What the assistant does to a text on top of `ChatSanitizer`, for the fields of a list (a label, an app, a program, a folder) and for what
/// the model writes back. `ChatSanitizer` leaves a path under the home folder as `~/…` (a person may type one in a question), and a URL as
/// it is; here a label such as `/Users/me/private-folder/work.py` or `https://host.example/work` is a name that carries a place, and the place
/// is not something the model needs: the whole path, and the scheme and host (with what follows) of a URL, become a mark.
public enum SetupSanitizer {
    public static let pathMark = "[경로 생략]"
    public static let urlMark = "[URL 생략]"

    private static func expression(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    /// `scheme://anything` up to a space or a closing quote, and `//host/…` written without a scheme.
    private static let url = expression(#"(?i)(?:\b[a-z][a-z0-9+.\-]*://|(?<![A-Za-z0-9_:/])//)[^\s"'<>)\]}]*"#)
    /// `~/…` and `~name/…`, to the next space, quote or closing bracket.
    private static let homePath = expression(#"(?<![A-Za-z0-9_.])~[A-Za-z0-9_.\-]*/[^\s"'<>|;,)\]}]*"#)

    private static func replace(_ regex: NSRegularExpression, in text: String, with mark: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: NSRegularExpression.escapedTemplate(for: mark))
    }

    /// Removes the places a text names, and nothing else (a bare `~`, a label, a version number stay).
    public static func scrub(_ text: String) -> String {
        replace(homePath, in: replace(url, in: text, with: urlMark), with: pathMark)
    }

    /// URLs first (`ChatSanitizer` writes a space into one that holds a user and a password, which would cut it short), then
    /// `ChatSanitizer.clean`, then `scrub` for what it leaves (a home path), then the length cap again (a mark can be shorter or longer than
    /// what it replaced).
    public static func clean(_ text: String, limit: Int = 200, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let cleaned = ChatSanitizer.clean(replace(url, in: text, with: urlMark), limit: Int.max, home: home)
        return ChatLines.cap(scrub(cleaned), limit).text
    }
}

public enum SetupAssistantPrompt {
    /// The fixed part. The facts are in the list below it; this says what is asked and what may not be claimed.
    public static let instructions = """
    launchd 서비스 목록을 정리하는 도우미입니다. 서비스마다 suggestion을 하나 제안합니다.
    - mine: 사용자가 직접 만들거나 띄운 서비스로 보임. 출처가 '직접 띄움'이면 보통 이쪽입니다.
    - appHelper: 설치한 앱이 등록한 도우미로 보임. 출처가 '앱이 설치함'이면 보통 이쪽입니다.
    - unsure: 사실만으로는 알 수 없음. 출처가 '미분류'이면 보통 이쪽입니다.
    규칙:
    - 목록에 적힌 사실만 근거로 씁니다. '-'는 알 수 없다는 뜻이며 추측하지 않습니다.
    - 목록의 모든 서비스에 하나씩, 순서대로 답합니다. serviceID에는 맨 앞의 번호 코드(C1 …)를 그대로 씁니다.
    - explanation은 존댓말 한 문장으로, 목록의 사실(프로그램, 정의 폴더, 상태)을 풀어 쓰고 '~로 보입니다'로 끝냅니다. 이름에 없는 용도를 짐작해 쓰지 않습니다. 쓸 사실이 없으면 '이름만으로는 하는 일을 알 수 없습니다.'라고 씁니다.
    - reason은 판단 근거가 된 사실 하나를 20자 안팎 명사구로 씁니다.
    - 건강 상태는 확인되지 않았습니다. 정상·안전하다거나 지워도 된다는 말은 쓰지 않습니다.
    """

    /// Names and counts only, one line a service. A free-text field is cleaned like everything else the model sees (`ChatSanitizer`), then by
    /// `SetupSanitizer`, cut to its share of the line, and `|` (the column mark) is taken out of it.
    static func field(_ text: String, characters: Int, tokens: Int, home: String) -> String {
        let cleaned = SetupSanitizer.clean(text, limit: characters, home: home).replacingOccurrences(of: "|", with: " ")
        let words = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return ChatTokenEstimate.cap(words, tokens: tokens).text
    }

    static func stateText(_ candidate: SetupCandidate) -> String {
        switch candidate.state {
        case .failed:
            switch candidate.termination {
            case let .exitCode(code)?: return "실패(코드 \(code))"
            case let .signal(number)?: return "실패(시그널 \(number))"
            default: return "실패"
            }
        case .unknown: return "미확인"
        case .stopped: return "미등록"
        default: return candidate.state.rawValue
        }
    }

    static func portText(_ candidate: SetupCandidate) -> String {
        guard candidate.hasPID, let ports = candidate.ports, !ports.isEmpty else { return "-" }
        return ports.prefix(3).map(String.init).joined(separator: ",") + (ports.count > 3 ? " 외 \(ports.count - 3)" : "")
    }

    static func line(code: String, _ candidate: SetupCandidate, home: String) -> String {
        // The label only: a row's name is the label (but for a demo row's invented name, which the model has no use for).
        let label = field(candidate.label, characters: 56, tokens: 26, home: home)
        var source = candidate.kind.title
        if candidate.kind == .appInstalled, let app = candidate.appName.map({ field($0, characters: 32, tokens: 14, home: home) }), !app.isEmpty { source += "(\(app))" }
        if candidate.homebrew { source += "·Homebrew" }
        var program = candidate.local?.program.map { field($0, characters: 28, tokens: 16, home: home) } ?? ""
        if let interpreter = candidate.local?.interpreter, !program.isEmpty { program += "(\(field(interpreter, characters: 12, tokens: 8, home: home)))" }
        let folder = candidate.local?.definitionFolderName.map { field($0, characters: 32, tokens: 14, home: home) } ?? ""
        return [code, label, source, program.isEmpty ? "-" : program, folder.isEmpty ? "-" : folder, stateText(candidate), portText(candidate)].joined(separator: " | ")
    }

    public static func request(for batch: [SetupCandidate], home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> SetupBatchRequest {
        var codes: [String: String] = [:]
        var lines = ["서비스 \(batch.count)개 (코드 | label | 출처 | 프로그램 | 정의 폴더 | 상태 | 수신 포트):"]
        for (index, candidate) in batch.enumerated() {
            let code = "C\(index + 1)"
            codes[code] = candidate.key
            lines.append(line(code: code, candidate, home: home))
        }
        return SetupBatchRequest(instructions: instructions, prompt: lines.joined(separator: "\n"), codes: codes, keys: batch.map(\.key))
    }

    /// "C3", " c3 ", "C03" and "C3." are the same code; anything else (a label, "서비스 3", a number past the list) is none.
    static func normalized(code raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,:;)]}")))
        guard let first = trimmed.first, first == "C" || first == "c", let number = Int(trimmed.dropFirst().trimmingCharacters(in: .whitespaces)), number > 0 else { return nil }
        return "C\(number)"
    }

    public static let maxExplanationCharacters = 140
    public static let maxReasonCharacters = 70

    /// The model's entries become notes for the rows of the request. An entry for a code that is not in the list is ignored, and so is a
    /// second entry for a code already answered. Text goes through the same checks as the chat: secrets and paths hidden, a claim about health or
    /// about deleting replaced, and an answer that is not Korean dropped altogether (it cannot be checked, so it is not shown).
    public static func notes(from drafts: [SetupSuggestionDraft], for request: SetupBatchRequest, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String: SetupNote] {
        var result: [String: SetupNote] = [:]
        for draft in drafts {
            guard let code = normalized(code: draft.serviceID), let key = request.codes[code], result[key] == nil else { continue }
            let explanation = SetupSanitizer.clean(draft.explanation, limit: 600, home: home)
            let reason = SetupSanitizer.clean(draft.reason, limit: 600, home: home)
            guard !explanation.isEmpty, ExplainLanguage.verdict(explanation) == .korean else { continue }
            let softExplanation = ExplainOutputGuard.soften(explanation)
            let softReason = ExplainOutputGuard.soften(reason)
            let showsReason = !reason.isEmpty && ExplainLanguage.verdict(reason) != .notKorean
            result[key] = SetupNote(explanation: ChatLines.cap(softExplanation.text, maxExplanationCharacters).text,
                                    suggestion: draft.suggestion,
                                    reason: showsReason ? ChatLines.cap(softReason.text, maxReasonCharacters).text : "",
                                    rewritten: softExplanation.rewritten || (showsReason && softReason.rewritten))
        }
        return result
    }

    /// The sentence at the top of the sheet when the model cannot be used; the list, the checkboxes and the buttons work all the same.
    public static func fallbackLine(for availability: ExplainAvailability) -> String? {
        guard !availability.isAvailable else { return nil }
        let base = "이 Mac에서는 Apple Intelligence를 쓸 수 없어 설명 없이 목록만 보입니다"
        return availability.statusText.map { base + " (\($0))" } ?? base
    }
}
