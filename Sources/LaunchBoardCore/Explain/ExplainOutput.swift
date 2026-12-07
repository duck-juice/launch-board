import Foundation

// What comes back from the model, and what the board does with it before a person reads it.

/// Post-check for assertions the board cannot support. Health is not observed, so "정상입니다" or "안전합니다" must never be shown,
/// and whether a service may be turned off or deleted is never a yes. A sentence holding such a phrase is replaced as a whole
/// by a fixed neutral sentence; the model is not asked again, so the answer arrives once and never loops.
///
/// A claim that is negated in the same clause ("정상적으로 작동하지 않습니다", "is not working properly") says the opposite, so it is
/// kept: erasing it would hide the one thing the reader needs. Reassurances that are phrased with a negative word themselves
/// ("문제 없습니다") are never excused. Only Korean and English are checked; an answer in another language is not shown at all
/// (`ExplainLanguage`).
public enum ExplainOutputGuard {
    public static let healthReplacement = "건강 상태는 확인되지 않았습니다."
    public static let removalReplacement = "끄거나 지우면 영향이 있을 수 있으니 용도를 확인한 뒤 판단하세요."

    private struct Rule {
        let regex: NSRegularExpression
        /// False for reassurances whose own wording is negative ("문제 없다"); a negator after them does not turn them into a warning.
        let honorsNegation: Bool
    }
    private static func rules(_ patterns: [String], honorsNegation: Bool = true) -> [Rule] {
        patterns.map { Rule(regex: try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]), honorsNegation: honorsNegation) }
    }
    private static func expression(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) }

    private static let health = rules([
        // "비정상"(abnormal) and "불안전" are the opposite claim and must pass. "정상 종료" (a clean exit) and "정상 여부" are facts or doubts, not health.
        #"(?<!비)정상(?:적)?(?:으로|이|인|임)?\s*(?:동작|작동|실행|운영|가동|구동|상태|서비스|프로세스|입니다|이에요|예요|이다|이며|이고|합니다|해요|하게|하고|이라|보|판단|추정|생각|여겨|간주|확인됩|확인되었|확인돼|확인된|인\s*것)"#,
        #"(?<!불)안전(?:합니다|해|하다|하며|하고|한|하게|함|성이?\s*(?:높|확보))"#,
        #"(?:건강|양호|원활)(?:합니다|해요|해\s*보|한|하게|하다|함|히)"#,
        #"(?:잘|제대로|안정적으로|원활하게|무리\s*없이|순조롭게)\s*(?:동작|작동|실행|돌아|운영|구동|가동|처리|진행)"#,
        #"괜찮(?:습니다|아요|아\s*보|은\s*상태|다)"#,
        #"\b(?:is|are|was|were|seems?|looks?|appears?(?:\s+to\s+be)?|remains?|considered|be)\s+(?:(?:perfectly|completely|totally|quite|generally|mostly|probably|currently)\s+)?(?:healthy|normal|fine|safe|ok|okay|good|stable)\b"#,
        #"\b(?:working|running|operating|functioning|behaving)\s+(?:fine|normally|properly|correctly|well|as\s+expected|smoothly)\b"#,
        #"\ball\s+(?:good|fine|normal|clear)\b"#,
    ]) + rules([
        #"문제(?:가|는|도|를)?\s*(?:전혀\s*|특별히\s*|별로\s*|딱히\s*)?없"#,
        #"이상(?:이|은|도)?\s*(?:징후\s*|증상\s*)?(?:전혀\s*|특별히\s*)?없"#,
        #"(?:별다른|별)\s*(?:문제|이상|탈)(?:이|은|도)?\s*없"#,
        #"걱정(?:은|을)?\s*(?:하실\s*|하지\s*않(?:아도|으셔도)|안\s*하셔도|안\s*해도|마세요|말고|필요|없)"#,
        #"\bno\s+(?:issues?|problems?|errors?|failures?)\b"#,
        #"\bnothing\s+(?:is\s+)?(?:wrong|unusual)\b"#,
    ], honorsNegation: false)

    private static let removal = rules([
        #"(?:삭제|제거|중지|중단|비활성화|종료|정리|없애|치워|지워|지우|꺼|끄|빼)(?:도|셔도|해도|하셔도|해\s*버려도|\s*버려도)\s*(?:모두\s*)?(?:됩니다|돼요|되며|된다|되고|괜찮|무방|상관|문제\s*(?:없|되지)|안전|좋습니다)"#,
        #"안전하게\s*(?:삭제|제거|중지|끄|꺼|종료|지울|지워)"#,
        #"(?:불필요|쓸모\s*없)(?:한|합니다|해요|는|다)"#,
        #"\b(?:safe|ok(?:ay)?|fine)\s+to\s+(?:delete|remove|disable|stop|turn\s+off)\b"#,
        #"\bcan\s+(?:be\s+)?(?:safely\s+)?(?:deleted|removed|disabled|stopped)\b"#,
        #"\byou\s+(?:can|may|could)\s+(?:safely\s+)?(?:delete|remove|disable|stop|turn\s+off|uninstall)\b"#,
    ])

    /// A Korean negator within the next few words, or an English one earlier in the same clause.
    private static let koreanNegation = expression(#"지\s*(?:는\s*)?(?:않|못)|않|못\s*(?:하|합|해|한|했|됩|되)|아니|아닙|(?:^|\s)안\s*(?:되|돼|하|함|작동|동작|실행)|수\s*없|불가|어렵"#)
    /// Where one Korean clause ends and the next begins; a negator after it belongs to the next clause.
    private static let koreanClauseEnd = expression(#"하며|이며|으며|면서|지만|는데|은데|으나|그러나|다만|그리고"#)
    private static let englishNegation = expression(#"\b(?:not|never|no\s+longer|cannot|unable|fails?\s+to|failed\s+to|without)\b|n't\b"#)

    private static func isHangul(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0xAC00...0xD7A3).contains($0.value) }
    }

    private static func isNegated(_ sentence: String, match range: Range<String.Index>) -> Bool {
        var window = ""
        for character in sentence[range.upperBound...].prefix(16) {
            guard character.isWhitespace || isHangul(character) else { break }
            window.append(character)
        }
        if let end = koreanClauseEnd.firstMatch(in: window, range: NSRange(window.startIndex..., in: window)), let cut = Range(end.range, in: window) {
            window = String(window[..<cut.lowerBound])
        }
        if firstMatch(koreanNegation, in: window) { return true }
        let before = sentence[..<range.lowerBound]
        let clause = before.split(whereSeparator: { ",;，；".contains($0) }).last.map(String.init) ?? ""
        return firstMatch(englishNegation, in: String(clause.suffix(40)))
    }

    private static func firstMatch(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func matches(_ list: [Rule], _ sentence: String) -> Bool {
        let whole = NSRange(sentence.startIndex..., in: sentence)
        for rule in list {
            for found in rule.regex.matches(in: sentence, range: whole) {
                guard rule.honorsNegation, let range = Range(found.range, in: sentence) else { return true }
                if !isNegated(sentence, match: range) { return true }
            }
        }
        return false
    }

    /// Splits at sentence ends and keeps the terminator with its sentence. A full stop counts only before a space or the end,
    /// so a label such as "com.example.sync" stays in one piece.
    static func sentences(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result.append(trimmed) }
            current = ""
        }
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            current.append(character)
            let atBoundary = index + 1 == characters.count || characters[index + 1].isWhitespace
            if character == "\n" || "。！？".contains(character) || (".!?".contains(character) && atBoundary) { flush() }
        }
        flush()
        return result
    }

    public static func containsAssertion(_ text: String) -> Bool {
        sentences(text).contains { matches(health, $0) || matches(removal, $0) }
    }

    /// `rewritten` is true when any sentence had to be replaced.
    public static func soften(_ text: String) -> (text: String, rewritten: Bool) {
        var rewritten = false
        var kept: [String] = []
        for sentence in sentences(text) {
            // Removal wording first: "지워도 안전합니다" is a claim about deleting, not about health.
            let replacement: String? = matches(removal, sentence) ? removalReplacement : matches(health, sentence) ? healthReplacement : nil
            if let replacement {
                rewritten = true
                if !kept.contains(replacement) { kept.append(replacement) }
            } else { kept.append(sentence) }
        }
        return (kept.joined(separator: " "), rewritten)
    }
}

/// Whether an answer is in Korean, the only language (with English) whose assertions `ExplainOutputGuard` can read. Words that are
/// identifiers ("dev.example.sync") say nothing about the language and are not counted.
public enum ExplainLanguage {
    public enum Verdict: Sendable, Equatable { case korean, notKorean, undecided }

    private struct Counts { var hangul = 0; var other = 0 }
    private static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        (0xAC00...0xD7A3).contains(scalar.value) || (0x1100...0x11FF).contains(scalar.value) || (0x3130...0x318F).contains(scalar.value)
    }
    private static func counts(_ text: String) -> Counts {
        var counts = Counts()
        for token in text.split(whereSeparator: \.isWhitespace) {
            let hasHangul = token.unicodeScalars.contains(where: isHangul)
            if !hasHangul, token.trimmingCharacters(in: .punctuationCharacters).contains(where: { ".-_/:@=".contains($0) }) { continue }
            for scalar in token.unicodeScalars {
                if isHangul(scalar) { counts.hangul += 1 } else if scalar.properties.isAlphabetic { counts.other += 1 }
            }
        }
        return counts
    }

    /// Not Korean when there is no Hangul at all, when a text of some length (24 letters or more) has fewer than three Hangul letters
    /// in ten, or when any one sentence of 12 letters or more has none. Undecided when there are too few letters to tell (a number,
    /// an abbreviation, a half-streamed word). A short start such as "Sync Studio 앱의" is Korean: a product name leads many answers.
    public static func verdict(_ text: String) -> Verdict {
        let total = counts(text)
        let letters = total.hangul + total.other
        guard letters >= 4 else { return .undecided }
        if total.hangul == 0 { return .notKorean }
        if letters >= 24, total.hangul * 10 < letters * 3 { return .notKorean }
        for sentence in ExplainOutputGuard.sentences(text) {
            let part = counts(sentence)
            if part.hangul == 0, part.other >= 12 { return .notKorean }
        }
        return .korean
    }
}

public enum ExplainConfidence: String, Sendable, Equatable {
    case low, medium, high
    public var title: String {
        switch self {
        case .low: "낮음"
        case .medium: "보통"
        case .high: "높음"
        }
    }
}

/// Fields of the guided generation, any of which may still be missing while the answer streams.
public struct ServiceExplanationDraft: Sendable, Equatable {
    public var identity: String?
    public var stateMeaning: String?
    public var caution: String?
    public var unknowns: [String]
    public var confidence: ExplainConfidence?
    public init(identity: String? = nil, stateMeaning: String? = nil, caution: String? = nil, unknowns: [String] = [], confidence: ExplainConfidence? = nil) {
        self.identity = identity; self.stateMeaning = stateMeaning; self.caution = caution; self.unknowns = unknowns; self.confidence = confidence
    }
}

/// What the inspector shows: the model's fields assembled into sentences after the output check.
public struct ServiceExplanation: Sendable, Equatable {
    public var sentences: [String]
    public var confidence: ExplainConfidence?
    /// True when a sentence was replaced by the output check.
    public var rewritten: Bool
    /// The language of what the model wrote, judged before any sentence was replaced: a Korean replacement does not make an English answer Korean.
    public var language: ExplainLanguage.Verdict
    public var text: String { sentences.joined(separator: " ") }
    public var isEmpty: Bool { sentences.isEmpty }

    static func tidy(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = ExplainSanitizer.clean(raw, limit: 400)
        return value.isEmpty ? nil : value
    }
    static func terminated(_ text: String) -> String {
        guard let last = text.last else { return text }
        return ".!?。！？…".contains(last) ? text : text + "."
    }

    public static func compose(_ draft: ServiceExplanationDraft) -> ServiceExplanation {
        var sentences: [String] = []
        var rewritten = false
        var written: [String] = []
        func add(_ raw: String?) {
            guard let text = tidy(raw) else { return }
            written.append(text)
            let checked = ExplainOutputGuard.soften(text)
            rewritten = rewritten || checked.rewritten
            for sentence in ExplainOutputGuard.sentences(checked.text) where !sentences.contains(terminated(sentence)) { sentences.append(terminated(sentence)) }
        }
        add(draft.identity)
        add(draft.stateMeaning)
        add(draft.caution)
        // The model is asked for short phrases but often writes sentences; their own full stops would double up in the joined line.
        let unknowns = draft.unknowns.compactMap(tidy).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".。!?！？… ")) }.filter { !$0.isEmpty }.prefix(3)
        written.append(contentsOf: unknowns)
        if !unknowns.isEmpty {
            let checked = ExplainOutputGuard.soften("모델이 알지 못하는 점: " + unknowns.joined(separator: ", ") + ".")
            rewritten = rewritten || checked.rewritten
            sentences.append(checked.text)
        }
        return ServiceExplanation(sentences: sentences, confidence: draft.confidence, rewritten: rewritten, language: ExplainLanguage.verdict(written.joined(separator: " ")))
    }
}

public struct AttentionPriorityDraft: Sendable, Equatable {
    /// The code from the request ("S1"); a model may still send a label or a whole list row, which `AttentionSummary.compose` resolves.
    public var code: String?
    public var reason: String?
    public init(code: String? = nil, reason: String? = nil) { self.code = code; self.reason = reason }
}

public struct AttentionSummaryDraft: Sendable, Equatable {
    public var overview: String?
    public var priorities: [AttentionPriorityDraft]
    public init(overview: String? = nil, priorities: [AttentionPriorityDraft] = []) { self.overview = overview; self.priorities = priorities }
}

public struct AttentionSummary: Sendable, Equatable {
    public struct Priority: Sendable, Equatable, Identifiable {
        /// The row ID of the listed service (its server and its ID), so two servers' services with one label stay apart.
        public var id: String
        public var label: String
        public var name: String
        public var reason: String
    }
    public var overview: [String]
    public var priorities: [Priority]
    public var rewritten: Bool
    /// True when a sentence that counted services, named an unlisted one or quoted an internal code was left out.
    public var dropped: Bool
    /// The language of what the model wrote, judged before any replacement; see `ServiceExplanation.language`.
    public var language: ExplainLanguage.Verdict
    public var isEmpty: Bool { overview.isEmpty && priorities.isEmpty }

    /// Finds the listed service an answer means: the code first, then the first word of what was sent (a model sometimes repeats
    /// the whole list row or a numbered prefix), then a label that is exactly or uniquely ends with it ("fail1" for "dev.example.fail1").
    /// A label shared by two listed services names neither: only the code tells them apart.
    static func resolve(_ raw: String, in allowed: [String: ExplainAllowedItem]) -> ExplainAllowedItem? {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "|,:;()[]"))
        let words = raw.components(separatedBy: separators).filter { !$0.isEmpty }
        for word in words.prefix(3) {
            if let item = allowed[word.uppercased()] { return item }
            let sameLabel = allowed.values.filter { $0.label == word }
            if sameLabel.count == 1 { return sameLabel[0] }
            if sameLabel.count > 1 { return nil }
        }
        guard let word = words.first(where: { $0.count >= 3 }) else { return nil }
        let matches = allowed.values.filter { $0.label.hasSuffix("." + word) || $0.label.hasSuffix("-" + word) }
        return matches.count == 1 ? matches[0] : nil
    }

    // MARK: What the model may claim

    private static func expression(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    /// Digits, or a Korean number word with a counting unit ("스무 개", "한 건"): the app counts, the model does not.
    private static let countClaim = expression(#"[0-9０-９]|(?:[일이삼사오육칠팔구십백천만]+|한|두|세|네|다섯|여섯|일곱|여덟|아홉|열|스무|스물|수십|수백)\s*(?:개|건|가지|곳)"#)
    /// The short handles of the request ("S3") mean nothing to the person reading.
    private static let internalCode = expression(#"(?<![A-Za-z0-9])S[0-9]{1,2}(?![0-9])"#)
    /// Something shaped like a label: dotted at least once, with letters (the caller drops "0.4.0" and "12.5"). A name of several
    /// unquoted words ("Ghost Helper") has no shape to find and is not caught.
    private static let labelShape = expression(#"[A-Za-z0-9][A-Za-z0-9_\-]*(?:\.[A-Za-z0-9_\-]+)+"#)
    private static let quoted = expression(#"(?:^|(?<=[\s(\[]))(['"‘“「])(.{1,60}?)(['"’”」])(?=$|[\s.,;:)\]]|[가-힣])"#)

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> [String] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }
    private static func has(_ regex: NSRegularExpression, _ text: String) -> Bool { regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }

    /// Whether the sentence names a service that is not on the list: a label-shaped word, or a quoted name with Latin letters or digits,
    /// that is neither a listed label nor a listed name.
    static func namesUnlistedService(_ sentence: String, allowed: [String: ExplainAllowedItem]) -> Bool {
        let known = Set(allowed.values.flatMap { [$0.label, $0.name] })
        for word in matches(labelShape, sentence) where word.contains(where: \.isLetter) {
            let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
            if !known.contains(trimmed) { return true }
        }
        for found in quoted.matches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)) {
            guard found.numberOfRanges > 2, let range = Range(found.range(at: 2), in: sentence) else { continue }
            let name = String(sentence[range])
            if name.contains(where: { $0.isASCII && ($0.isLetter || $0.isNumber) }), !known.contains(name) { return true }
        }
        return false
    }

    /// A suggestion that names anything not in the request is dropped, because a model can name a service that is not on the list;
    /// at most three are kept and the same service is never listed twice. The overview may not count services (the app shows the
    /// counts it made) or name one that is not on the list, and a reason may not name another service.
    public static func compose(_ draft: AttentionSummaryDraft, allowed: [String: ExplainAllowedItem]) -> AttentionSummary {
        var rewritten = false, dropped = false
        var written: [String] = []
        var overview: [String] = []
        if let text = ServiceExplanation.tidy(draft.overview) {
            written.append(text)
            for sentence in ExplainOutputGuard.sentences(text) {
                if has(countClaim, sentence) || has(internalCode, sentence) || namesUnlistedService(sentence, allowed: allowed) { dropped = true; continue }
                let checked = ExplainOutputGuard.soften(sentence)
                rewritten = rewritten || checked.rewritten
                for part in ExplainOutputGuard.sentences(checked.text) where !overview.contains(ServiceExplanation.terminated(part)) { overview.append(ServiceExplanation.terminated(part)) }
            }
        }
        var priorities: [Priority] = []
        for item in draft.priorities {
            guard priorities.count < 3, let raw = item.code, let found = resolve(raw, in: allowed), !priorities.contains(where: { $0.id == found.id }) else { continue }
            var reason = ServiceExplanation.tidy(item.reason) ?? ""
            written.append(reason)
            if has(internalCode, reason) || namesUnlistedService(reason, allowed: allowed) { reason = ""; dropped = true }
            let checked = ExplainOutputGuard.soften(reason)
            rewritten = rewritten || checked.rewritten
            priorities.append(Priority(id: found.id, label: found.label, name: found.name, reason: checked.text.isEmpty ? "" : ServiceExplanation.terminated(checked.text)))
        }
        return AttentionSummary(overview: overview, priorities: priorities, rewritten: rewritten, dropped: dropped, language: ExplainLanguage.verdict(written.joined(separator: " ")))
    }
}

// MARK: Availability and failure

/// Whether the on-device model can answer right now, with the sentence a person sees when it cannot.
public enum ExplainAvailability: Sendable, Equatable {
    case available
    case appleIntelligenceOff
    case preparing
    case deviceUnsupported
    case languageUnsupported
    case unavailable

    public var isAvailable: Bool { self == .available }
    /// nil when available.
    public var statusText: String? {
        switch self {
        case .available: nil
        case .appleIntelligenceOff: "Apple Intelligence가 꺼져 있습니다 — 시스템 설정에서 켜세요"
        case .preparing: "모델을 준비하는 중입니다"
        case .deviceUnsupported: "이 Mac에서는 지원되지 않습니다"
        case .languageUnsupported: "이 Mac의 기기 내 모델이 한국어를 지원하지 않습니다"
        case .unavailable: "Apple Intelligence를 지금은 사용할 수 없습니다"
        }
    }
}

/// A failed request in terms a person can act on. Raw framework errors can quote the prompt, so none of their text is shown.
public enum ExplainFailure: Error, Sendable, Equatable {
    case unavailable(ExplainAvailability)
    case contextTooLong, refused, unsupportedLanguage, notKorean, rateLimited, decoding, timedOut, other

    public var message: String {
        switch self {
        case let .unavailable(availability): availability.statusText ?? "Apple Intelligence를 지금은 사용할 수 없습니다"
        case .contextTooLong: "입력이 모델의 처리 한도를 넘어 설명하지 못했습니다. 다른 서비스로 다시 시도해 보세요."
        case .refused: "모델이 이 내용을 설명하지 않았습니다. 사실만으로는 설명을 만들 수 없는 경우입니다."
        case .unsupportedLanguage: "기기 내 모델이 한국어 답변을 지원하지 않아 설명하지 못했습니다."
        case .notKorean: "한국어로 받지 못했습니다. 모델이 한국어가 아닌 말로 답해 내용을 확인할 수 없어 표시하지 않았습니다. 다시 시도하세요."
        case .rateLimited: "요청이 잠시 제한되었습니다. 조금 뒤에 다시 시도하세요."
        case .decoding: "모델 응답을 해석하지 못했습니다. 다시 시도하세요."
        case .timedOut: "응답이 오래 걸려 중단했습니다. 다시 시도하세요."
        case .other: "설명을 만들지 못했습니다. 다시 시도하세요."
        }
    }
}

// MARK: Model seam

/// The only thing the board knows about the model, so the state of the buttons, cancellation and errors can be tested with a fake.
/// An implementation streams growing drafts and finishes (or throws `ExplainFailure`); cancelling the consuming task stops generation.
public protocol ExplainModel: Sendable {
    func availability() -> ExplainAvailability
    func explanation(for request: ExplainRequest) -> AsyncThrowingStream<ServiceExplanationDraft, Error>
    func attentionSummary(for request: ExplainRequest) -> AsyncThrowingStream<AttentionSummaryDraft, Error>
}

// MARK: Session cache

/// Results kept for this run only, newest last, never written to disk. An entry remembers the facts it was made from, so a later
/// state change can be told apart from a routine refresh.
public struct ExplainCache<Value: Sendable & Equatable>: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var value: Value
        public var fingerprint: String
        public var date: Date
    }
    public let capacity: Int
    private var order: [String] = []
    private var entries: [String: Entry] = [:]
    public init(capacity: Int = 64) { self.capacity = max(1, capacity) }
    public var count: Int { entries.count }
    public func entry(for key: String) -> Entry? { entries[key] }
    public mutating func store(_ value: Value, key: String, fingerprint: String, date: Date = Date()) {
        order.removeAll { $0 == key }
        order.append(key)
        entries[key] = Entry(value: value, fingerprint: fingerprint, date: date)
        while order.count > capacity { entries[order.removeFirst()] = nil }
    }
    public mutating func remove(_ key: String) { order.removeAll { $0 == key }; entries[key] = nil }
    public mutating func removeAll() { order = []; entries = [:] }
}
