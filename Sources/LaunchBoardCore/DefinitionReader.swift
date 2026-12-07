import Foundation
import Darwin

/// Bounded reads; never stores raw parser errors or plist values in diagnostics.
enum DefinitionReader {
    static let limit = 1_048_576
    enum Result {
        case definition([String: Any], String)
        case issue(DefinitionIssue.Kind)
    }
    static func read(_ url: URL) -> Result {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .issue(readError(errno)) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .issue(.unreadableDefinition) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .issue(.unreadableDefinition) }
        guard info.st_size < limit else { return .issue(.tooLarge) }
        do {
            return classify(try file.read(upToCount: limit) ?? Data())
        } catch {
            return .issue(.unreadableDefinition)
        }
    }
    static func readError(_ code: Int32) -> DefinitionIssue.Kind {
        switch code {
        case EACCES, EPERM: return .permissionDenied
        case ENOENT: return .disappeared
        default: return .unreadableDefinition
        }
    }
    static func classify(_ data: Data) -> Result {
        guard data.count < limit else { return .issue(.tooLarge) }
        let value: Any
        do { value = try PropertyListSerialization.propertyList(from: data, format: nil) }
        catch { return .issue(.invalidPlist) }
        guard let dict = value as? [String: Any] else { return .issue(.notDictionary) }
        guard !dict.isEmpty else { return .issue(.emptyDefinition) }
        guard let raw = dict["Label"] else { return .issue(.missingLabel) }
        guard let label = raw as? String, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .issue(.invalidLabel) }
        return .definition(dict, label)
    }
}
