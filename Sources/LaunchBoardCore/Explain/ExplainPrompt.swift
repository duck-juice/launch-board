import Foundation

/// Cleans any text before it can enter a prompt: control characters out, the home folder as `~`, `NAME=value` assignments and
/// long token-like strings redacted, and a length cap. Defence in depth: the prompt is built from fixed fields, never from plist
/// contents or command output, so this only has to catch what a label, an app name or an evidence phrase could carry.
public enum ExplainSanitizer {
    private static func expression(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    private static let assignment = expression(#"[A-Za-z_][A-Za-z0-9_]*=\S+"#)
    private static let userFolder = expression(#"/Users/[^/\s]+"#)
    private static let secretPrefixes = expression(#"(?:sk-|ghp_|gho_|github_pat_|xox[abprs]-|AKIA|AIza|eyJ)[A-Za-z0-9_\-\.]{8,}|Bearer\s+\S+"#)
    private static let longToken = expression(#"[A-Za-z0-9_\-+/]{32,}={0,2}"#)
    /// "password: value", "token: value" and the like; the `NAME=value` form is covered by `assignment`.
    private static let labeledSecret = expression(#"(?i)\b(?:password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|credential)s?\s*[:：]\s*\S+"#)
    /// A whole run of token characters 16 to 31 long (longer ones are `longToken`'s), judged by `looksLikeToken`.
    private static let tokenRun = expression(#"(?<![A-Za-z0-9_\-+/=])[A-Za-z0-9_\-+/=]{16,31}(?![A-Za-z0-9_\-+/=])"#)
    private static let uuid = expression(#"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#)

    public static func clean(_ text: String, limit: Int = 200, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        var value = String(String.UnicodeScalarView(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : $0 }))
        if home.count > 1 { value = value.replacingOccurrences(of: home, with: "~") }
        value = replace(userFolder, in: value) { _ in "~" }
        value = replace(secretPrefixes, in: value) { _ in "[비밀값 생략]" }
        value = replace(assignment, in: value) { _ in "[환경값 생략]" }
        value = replace(labeledSecret, in: value) { _ in "[비밀값 생략]" }
        value = replace(longToken, in: value) { token in
            uuid.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) != nil ? token : "[긴 값 생략]"
        }
        value = replace(tokenRun, in: value) { run in looksLikeToken(run) ? "[긴 값 생략]" : run }
        value = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard value.count > limit else { return value }
        return String(value.prefix(max(0, limit - 1))) + "…"
    }

    /// A label such as "Office365ServiceV2" mixes letters and digits too, but in words; a key or hash changes kind almost every
    /// character. Letters and digits both present, and either all hex digits or a change of kind (upper, lower, digit, other) in at
    /// least two of five positions.
    static func looksLikeToken(_ run: String) -> Bool {
        let scalars = Array(run.unicodeScalars)
        guard scalars.count > 1 else { return false }
        let hasDigit = scalars.contains { ("0"..."9").contains($0) }
        let hasLetter = scalars.contains { CharacterSet.letters.contains($0) }
        guard hasDigit, hasLetter else { return false }
        if run.allSatisfy(\.isHexDigit) { return true }
        func kind(_ scalar: Unicode.Scalar) -> Int {
            if ("A"..."Z").contains(scalar) { return 0 }
            if ("a"..."z").contains(scalar) { return 1 }
            if ("0"..."9").contains(scalar) { return 2 }
            return 3
        }
        var changes = 0
        for index in 1..<scalars.count where kind(scalars[index]) != kind(scalars[index - 1]) { changes += 1 }
        return Double(changes) / Double(scalars.count) >= 0.4
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with transform: (String) -> String) -> String {
        var result = ""
        var cursor = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            result += text[cursor..<range.lowerBound] + transform(String(text[range]))
            cursor = range.upperBound
        }
        return result + text[cursor...]
    }
}

/// A service the attention answer may name, found by the short code the request gave it.
public struct ExplainAllowedItem: Sendable, Equatable {
    /// The row ID of the service (its server and its ID). Two servers can list the same label, so the label alone does not say which.
    public let id: String
    public let label: String
    public let name: String
    public init(label: String, name: String, id: String? = nil) { self.label = label; self.name = name; self.id = id ?? label }
}

/// One request for the model: fixed instructions and a prompt made only of facts.
public struct ExplainRequest: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case service, attention }
    public let kind: Kind
    public let instructions: String
    public let prompt: String
    /// Attention requests: the services the answer may name, by code. Anything else the model names is dropped.
    public let allowed: [String: ExplainAllowedItem]
    public init(kind: Kind, instructions: String, prompt: String, allowed: [String: ExplainAllowedItem] = [:]) {
        self.kind = kind; self.instructions = instructions; self.prompt = prompt; self.allowed = allowed
    }
    /// Characters sent in total, a coarse input measure for the context budget.
    public var characterCount: Int { instructions.count + prompt.count }
}

public enum ExplainPromptBuilder {
    /// The on-device model reads about 4k tokens including instructions, the response schema and the answer.
    /// Korean runs close to a token per character, so the facts stay well under half of that.
    public static let maxServicePromptCharacters = 1_400
    public static let maxAttentionPromptCharacters = 2_400
    public static let maxAttentionItems = 20

    static let commonGuidelines = """
    - 건강 상태는 확인되지 않았습니다. '정상', '안전', '문제 없음'처럼 단정하는 표현을 쓰지 않습니다.
    - 실행 상태는 관측 시점의 사실이며 그 이유나 의도를 추정하지 않습니다.
    - 파일 경로, 환경변수, 비밀값은 쓰지 않습니다.
    """

    public static let serviceInstructions = """
    당신은 macOS의 launchd 서비스를 처음 보는 사람에게 설명하는 도우미입니다.
    작성 지침:
    - 모든 문장을 존댓말(~입니다, ~합니다)로 쓰고, 전체를 3~5문장으로 설명합니다.
    - 아래 '사실'에 적힌 내용만 근거로 씁니다. 사실에 없는 것은 추측하지 말고 알 수 없다고 씁니다.
    - 끄거나 지워도 되는지는 단정하지 말고 일반적인 주의만 씁니다. 사실의 '끄거나 지울 때 참고'를 쉬운 말로 옮기고, 그 밖의 영향은 지어내지 않습니다.
    \(commonGuidelines)
    """

    public static let attentionInstructions = """
    당신은 macOS의 launchd 서비스 목록에서 먼저 살펴볼 항목을 알려 주는 도우미입니다.
    작성 지침:
    - overview는 존댓말(~입니다, ~합니다) 3문장 이내입니다. 숫자·개수와 서비스 이름, 번호 코드는 쓰지 않고(개수는 앱이 따로 보여 줍니다) 묶음의 뜻과 어떤 종류의 서비스가 있는지만 씁니다.
    - 사실에 '정의 파일 문제'가 있으면 서비스 실행 실패와 다른 별도 집계입니다. 있을 때만 overview에 숫자 없이 "위 서비스들과 별개로 정의 파일 확인이 필요합니다" 같은 한 문장을 씁니다. priorities에는 넣지 않습니다.
    - priorities에는 목록의 번호 코드(S1, S2 …)를 그대로 쓰고 최대 3개를 고릅니다. 실패 묶음을 먼저 고르고, 이유는 그 항목 줄에 적힌 최근 종료나 출처를 인용한 한 문장(존댓말)이며, 묶음 뜻을 그대로 반복하지 않습니다.
    \(commonGuidelines)
    """

    /// "gui/501" is the signed-in user's session; "system" is the machine-wide domain.
    static func domainText(_ domain: String) -> String {
        if domain.hasPrefix("gui/") { return "\(domain) (로그인한 사용자 세션)" }
        if domain == "system" { return "system (시스템 전체)" }
        return domain
    }

    static func stateText(_ facts: ExplainFacts) -> String {
        facts.current ? facts.state.rawValue : "\(facts.state.rawValue) (지난 관측, 현재 상태가 아닐 수 있음)"
    }

    public static func sourceText(_ facts: ExplainFacts) -> String {
        facts.sourceKind.title + " — " + sourceMeaning(facts.sourceKind) + (facts.manualSource ? " (사용자가 직접 지정한 분류)" : "")
    }

    static func sourceMeaning(_ kind: ServiceSourceKind) -> String {
        switch kind {
        case .launched: "사용자가 스크립트나 사용자 경로의 프로그램으로 직접 띄운 것으로 보임"
        case .appInstalled: "설치된 앱이 등록한 것으로 보임"
        case .macOS: "macOS에 기본으로 포함된 것으로 보임"
        case .unclassified: "근거가 부족해 분류하지 않음"
        }
    }

    /// Fixed, general cautions per source, so the answer restates a safe sentence instead of inventing a consequence.
    static func removalNote(_ facts: ExplainFacts) -> String {
        switch facts.sourceKind {
        case .appInstalled:
            let app = facts.appName.map { "‘\(ExplainSanitizer.clean($0, limit: 60))’ 앱" } ?? "설치한 앱"
            return "\(app)의 기능이나 업데이트가 멈출 수 있음"
        case .macOS: return "macOS의 기본 기능에 영향이 있을 수 있음"
        case .launched: return "이 서비스를 쓰는 다른 프로그램이나 스크립트가 영향을 받을 수 있음"
        case .unclassified: return "용도를 알 수 없어 끄거나 지울 때의 영향을 예측하기 어려움"
        }
    }

    static func portText(_ ports: [Int]?, hasPID: Bool) -> String {
        guard hasPID else { return "실행 중인 프로세스가 없어 해당 없음" }
        guard let ports else { return "확인할 수 없음" }
        return ports.isEmpty ? "관측 없음" : ports.prefix(8).map(String.init).joined(separator: ", ") + (ports.count > 8 ? " 외 \(ports.count - 8)개" : "")
    }

    static func usageText(_ facts: ExplainFacts) -> String {
        var parts: [String] = []
        if let cpu = facts.cpuPercent, cpu.isFinite { parts.append("CPU 약 \(String(format: "%.1f", min(max(cpu, 0), 100_000)))% (코어 1개=100%)") }
        if let rss = facts.rssBytes { parts.append("메모리 약 \(String(format: "%.1f", Double(rss) / 1_048_576)) MB") }
        return parts.isEmpty ? "측정값 없음" : parts.joined(separator: ", ")
    }

    /// Facts first, each on a line of its own. A field that is not known says so instead of being left out.
    public static func serviceRequest(_ facts: ExplainFacts, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> ExplainRequest {
        func clean(_ text: String, _ limit: Int = 200) -> String { ExplainSanitizer.clean(text, limit: limit, home: home) }
        var lines = ["사실:"]
        lines.append("- 이름(label): \(clean(facts.label, 120))")
        lines.append("- 도메인: \(clean(domainText(facts.domain), 60))")
        lines.append("- 관측 위치: " + (facts.isRemote ? "원격 Mac의 스냅샷(정의 파일과 실행 파일은 보지 못함)" : "이 Mac"))
        lines.append("- 출처 분류: \(sourceText(facts))")
        lines.append("- 출처 근거: \(clean(facts.evidence.isEmpty ? "근거 없음" : facts.evidence, 220))")
        if let appName = facts.appName { lines.append("- 설치한 앱: \(clean(appName, 80))") }
        if facts.homebrew { lines.append("- Homebrew 경로: 예") }
        lines.append("- 실행 파일 서명: " + (facts.signature?.phrase ?? "확인하지 않음"))
        lines.append("- 실행 상태: \(stateText(facts))")
        if let termination = facts.termination { lines.append("- 최근 종료: \(clean(termination.summary, 120))") }
        lines.append("- 예약 작업: " + (facts.scheduled ? "예" : "아니오"))
        lines.append("- 시작 조건(정의): " + (facts.definition?.line.map { clean($0, 200) } ?? "확인하지 않음"))
        lines.append("- 수신 TCP 포트: \(portText(facts.tcpPorts, hasPID: facts.hasPID))")
        lines.append("- 사용량: \(usageText(facts))")
        lines.append("- 건강 상태: 확인하지 않음(미확인)")
        lines.append("- 끄거나 지울 때 참고: \(removalNote(facts))")
        var prompt = lines.joined(separator: "\n")
        if prompt.count > maxServicePromptCharacters { prompt = String(prompt.prefix(maxServicePromptCharacters - 1)) + "…" }
        return ExplainRequest(kind: .service, instructions: serviceInstructions, prompt: prompt)
    }

    public static func attentionRequest(_ selection: AttentionSelection, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> ExplainRequest {
        var lines = ["사실:"]
        let counts = AttentionGroup.allCases.map { "\($0.title) \(selection.totals[$0, default: 0])개" }.joined(separator: ", ")
        lines.append("- 후보 전체: \(counts)")
        if selection.items.count < selection.candidateCount { lines.append("- 아래에는 우선순위 상위 \(selection.items.count)개만 있습니다.") }
        if selection.staleExcluded > 0 { lines.append("- 지난 관측이라 제외한 서비스: \(selection.staleExcluded)개") }
        // Only when there is something: a line of zeros would invite the summary to recommend a check of definition files that have no problem.
        if let issues = selection.definitionIssues, issues.warnings + issues.empty > 0 {
            lines.append("- 정의 파일 문제(서비스 실행 실패와 별개, 목록 없음): 정의 확인 필요 \(issues.warnings)개 · 빈 정의 파일 \(issues.empty)개")
        }
        lines.append("- 건강 상태는 확인하지 않음(미확인)")
        let present = AttentionGroup.allCases.filter { group in selection.items.contains { $0.group == group } }
        for group in present { lines.append("- 묶음 뜻 · \(group.title): \(group.meaning)") }
        lines.append("목록(코드 | label | 묶음 | 출처 | 최근 종료):")
        var allowed: [String: ExplainAllowedItem] = [:]
        for item in selection.items {
            let label = ExplainSanitizer.clean(item.label, limit: 80, home: home)
            let termination = item.termination.map { ExplainSanitizer.clean($0.summary, limit: 60, home: home) } ?? "-"
            let group = item.group == .failed ? item.group.title : "\(item.group.title)(\(item.state.rawValue))"
            lines.append("\(item.code) | \(label) | \(group) | \(item.sourceKind.title) | \(termination)")
            allowed[item.code] = ExplainAllowedItem(label: item.label, name: ExplainSanitizer.clean(item.displayName, limit: 60, home: home), id: item.id)
        }
        var prompt = lines.joined(separator: "\n")
        if prompt.count > maxAttentionPromptCharacters { prompt = String(prompt.prefix(maxAttentionPromptCharacters - 1)) + "…" }
        return ExplainRequest(kind: .attention, instructions: attentionInstructions, prompt: prompt, allowed: allowed)
    }
}
