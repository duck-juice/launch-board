import Foundation

/// A guess at how many tokens of the on-device model's 4k window a text takes, for the macOS versions that cannot count them
/// (`SystemLanguageModel.tokenCount` is macOS 26.4 and later) and for budgets that are set before a request is built. Characters are a poor
/// measure: the same 1,000 characters are about 370 tokens of Latin letters, 570 of Korean prose and 1,000 of digits, accented letters or
/// Chinese characters. The weights below are tokens per character, taken from `tokenCount` measurements (`testRealTokensPerCharacterByScript`)
/// and rounded up, so an estimate is not below the count for the texts the app builds
/// from names, labels, file names and Korean sentences.
///
/// What it does not cover, because no weight fits both a name and these: Hangul run together without spaces (0.9 per character), and strings
/// of rare syllables or ideographs (2 to 2.75 per character, a token for nearly every UTF-8 byte). A request made of those can still outgrow
/// the window; the pre-check (macOS 26.4 and later) and the framework's own error then turn it into the "대화가 모델의 처리 한도를 넘어…" sentence.
public enum ChatTokenEstimate {
    /// Hundredths of a token per character: whole numbers, so the sums do not drift (100 × 0.45 is not exactly 45 in floating point).
    static func weight(_ scalar: Unicode.Scalar) -> Int {
        switch scalar.value {
        case 0x20, 0x09, 0x0A, 0x0D: return 30                         // measured 0.03: a space is nearly free
        case 0x30...0x39: return 100                                   // digits: a token each
        case 0x41...0x5A, 0x61...0x7A: return 45                       // Latin letters: labels 0.37, prose 0.2
        case 0x21...0x7E: return 60                                    // punctuation 0.5
        case 0xAC00...0xD7A3, 0x1100...0x11FF, 0x3130...0x318F: return 75   // Hangul syllables and jamo: prose 0.57, words with spaces 0.60
        case 0x80...0xFFFF: return 100                                 // accented letters, kana, Chinese characters, symbols: up to 1.0
        default: return 200                                            // beyond the BMP (emoji, rare characters)
        }
    }

    /// The framework counts a start marker with every text: 1,000 digits are 1,001 tokens.
    static let overhead = 2

    /// Estimated tokens, rounded up.
    public static func tokens(_ text: String) -> Int {
        var hundredths = 0
        for scalar in text.unicodeScalars { hundredths += weight(scalar) }
        return (hundredths + 99) / 100 + overhead
    }

    /// The longest start of `text` that is estimated at `limit` tokens or fewer, with "…" when something was cut (the mark's own weight is
    /// counted, so the result is within the limit).
    public static func cap(_ text: String, tokens limit: Int) -> (text: String, cut: Bool) {
        guard tokens(text) > limit else { return (text, false) }
        let mark = "…"
        let room = max(0, limit - overhead) * 100 - mark.unicodeScalars.reduce(0) { $0 + weight($1) }
        var total = 0
        var kept = String.UnicodeScalarView()
        for character in text {
            let cost = character.unicodeScalars.reduce(0) { $0 + weight($1) }
            if total + cost > room { break }
            total += cost
            kept.append(contentsOf: character.unicodeScalars)
        }
        return (String(kept) + mark, true)
    }
}
