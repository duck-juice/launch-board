import Foundation

/// What the chat does to any text before it reaches the model or the screen: the question, the board's facts in the instructions, a
/// lookup result and the model's own answer. It wraps `ExplainSanitizer` (which the explanation feature shares and which is not changed)
/// and adds what a free-form chat meets that a fixed-field prompt does not:
///
/// - assignments the single-token rules miss: `API_KEY = value` with spaces, `NAME="a value with spaces"`, `password: 'two words'`,
///   `--password value`, `Authorization: Bearer …`, and the user and password of a URL;
/// - every absolute path that is not under the home folder (`/private/tmp/…`, `/etc/hosts`, `/var/folders/…`, `file:///…`). A path
///   under the home folder is already `~/…` and stays so; a string such as `TCP/UDP`, `10/20` or `https://host/page` is not a path.
///
/// A value of several unquoted words (`password = correct horse battery`) cannot be told from a sentence, so only its first word is
/// hidden; a secret under 16 characters that is not named by a key word is not recognisable at all. Both are limits of pattern
/// matching, not of the call sites: every surface goes through this one function.
public enum ChatSanitizer {
    private static func expression(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }

    /// Applied before `ExplainSanitizer`, whose `NAME=value` rule would otherwise cut a quoted value at its first space.
    private static let secretPatterns: [(regex: NSRegularExpression, replacement: String)] = [
        (expression(#"(?i)\bauthorization\s*[=:：]\s*(?:(?:basic|bearer|token|digest)\s+)?\S+"#), "[비밀값 생략]"),
        (expression(#"(?i)(?<![A-Za-z0-9])--?(?:password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|key)(?:=|\s+)(?:"[^"]*"|'[^']*'|\S+)"#), "[비밀값 생략]"),
        (expression(#"(?<=://)[^/\s:@]+:[^/\s@]+@"#), "[비밀값 생략]@"),
        (expression(#"(?i)\b[A-Za-z0-9_]*(?:password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|credential)s?\s*[=:：]\s*(?:"[^"]*"|'[^']*'|\S+)"#), "[비밀값 생략]"),
        (expression(#"\b[A-Za-z_][A-Za-z0-9_]*\s*=\s*(?:"[^"]*"|'[^']*')"#), "[환경값 생략]"),
        (expression(#"\b[A-Z][A-Z0-9_]{2,}\s+=\s+\S+"#), "[환경값 생략]"),
        (expression(#"(?i)\bfile:/{1,3}\S*"#), "[경로 생략]"),
    ]

    /// Applied after `ExplainSanitizer` has turned the home folder into `~`: what is left that starts with a slash is outside it. Either a
    /// well-known top-level folder with anything below it, or at least two path segments.
    private static let absolutePath = expression(
        #"(?<![A-Za-z0-9_.~:/\\-])(?:/(?:tmp|etc|var|opt|usr|bin|sbin|dev|cores|srv|mnt|private|home|root|Users|Volumes|Library|Applications|System|nix)\b[^\s"'<>|;,)\]}]*|(?:/[A-Za-z0-9._@+%=-]+){2,}/?)"#)

    private static func replace(_ regex: NSRegularExpression, in text: String, with replacement: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
    }

    /// One line of text, cleaned and capped at `limit` characters like `ExplainSanitizer.clean`.
    public static func clean(_ text: String, limit: Int = 200, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        var value = text
        for pattern in secretPatterns { value = replace(pattern.regex, in: value, with: pattern.replacement) }
        value = ExplainSanitizer.clean(value, limit: Int.max, home: home)
        value = replace(absolutePath, in: value, with: "[경로 생략]")
        return ChatLines.cap(value, limit).text
    }
}
