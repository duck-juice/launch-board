import Foundation

/// What one control request did: refused before any command, a failed command, or a sent command and the follow-up observation.
public struct ControlReport: Sendable {
    public let action: ServiceAction
    public let serviceID: String
    public let before: Service?
    /// Refusal before any command was sent (policy, missing service, failed observation).
    public let denial: String?
    public let commandError: String?
    /// launchctl argument lists the action uses (sent only when `commandSent`).
    public let commands: [[String]]
    public let after: Service?
    public let followUpError: String?
    public let confirmed: Bool
    public var commandSent: Bool { denial == nil && commandError == nil }
}

/// The app's control sequence in one place, so the GUI and MCP apply the same policy, commands and follow-up check:
/// a fresh observation, `ControlPolicy`, `ServiceLoader.control` (30 s per launchctl call), a short settle, then one explicit
/// observation of the command's own target. Health is never inferred from the run state.
public enum ServiceControlFlow {
    public static let settleDelay: TimeInterval = 0.65

    /// Target run state for the action: stop wants no runtime entry, start and restart want a running process.
    public static func achieved(_ action: ServiceAction, current: Service?) -> Bool {
        action == .stop ? current?.runtime == nil : current?.state == .running
    }

    /// `beforeCommand` runs after the policy allows the action and immediately before the first launchctl call; if it throws,
    /// the request is refused and no command runs (MCP uses it to make sure the request is recorded first).
    public static func run(_ action: ServiceAction, serviceID: String, home: URL, uid: UInt32,
                           load: () throws -> Snapshot, control: (ServiceAction, Service) throws -> Void, pause: (TimeInterval) -> Void,
                           beforeCommand: ((Service, [[String]]) throws -> Void)? = nil) -> ControlReport {
        func refused(_ message: String, before: Service? = nil) -> ControlReport {
            ControlReport(action: action, serviceID: serviceID, before: before, denial: message, commandError: nil, commands: [], after: nil, followUpError: nil, confirmed: false)
        }
        let snapshot: Snapshot
        do { snapshot = try load() } catch { return refused("현재 상태를 확인하지 못해 제어를 막았습니다. \(error.localizedDescription)") }
        guard let service = snapshot.services.first(where: { $0.id == serviceID }) else { return refused("이 Mac에서 서비스 \(serviceID)을(를) 찾지 못했습니다.") }
        if let denial = ControlPolicy.denial(service, home: home, uid: uid, issues: snapshot.issues) { return refused(denial.message, before: service) }
        let commands = ControlPolicy.commands(action, service: service)
        if let beforeCommand {
            do { try beforeCommand(service, commands) } catch { return refused(error.localizedDescription, before: service) }
        }
        do { try control(action, service) } catch {
            return ControlReport(action: action, serviceID: serviceID, before: service, denial: nil, commandError: error.localizedDescription, commands: commands, after: nil, followUpError: nil, confirmed: false)
        }
        pause(settleDelay)
        do {
            let current = try load().services.first { $0.id == serviceID }
            return ControlReport(action: action, serviceID: serviceID, before: service, denial: nil, commandError: nil, commands: commands, after: current, followUpError: nil,
                                 confirmed: achieved(action, current: current))
        } catch {
            return ControlReport(action: action, serviceID: serviceID, before: service, denial: nil, commandError: nil, commands: commands, after: nil,
                                 followUpError: error.localizedDescription, confirmed: false)
        }
    }
}

/// One local definition found by label, read with the same bounded reader as the scan.
public enum LocalDefinitionLookup {
    case found(path: String, plist: [String: Any])
    case missing
    /// Several files define the same domain/label; none is used (like the scan's fail-closed rule).
    case duplicate
}

public enum LocalDefinitions {
    /// Searches the standard definition folders that belong to `domain`. Symlinked and unreadable files are skipped as in the scan.
    public static func find(domain: String, label: String, roots: [DefinitionRoot]) -> LocalDefinitionLookup {
        var matches: [(String, [String: Any])] = []
        for root in roots where root.domain == domain {
            guard let urls = try? FileManager.default.contentsOfDirectory(at: root.url, includingPropertiesForKeys: nil) else { continue }
            for url in urls where url.pathExtension == "plist" {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), attrs[.type] as? FileAttributeType == .typeRegular else { continue }
                if case let .definition(plist, parsed) = DefinitionReader.read(url), parsed == label { matches.append((url.path, plist)) }
            }
        }
        switch matches.count {
        case 0: return .missing
        case 1: return .found(path: matches[0].0, plist: matches[0].1)
        default: return .duplicate
        }
    }
}
