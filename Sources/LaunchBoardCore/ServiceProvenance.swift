import Foundation
import Darwin
import Security
import CoreServices

/// Where a service comes from, in the order the sidebar shows it. Decided from the definition, its executable and the
/// executable's code signature; never from the label or domain alone. Without enough evidence the answer is `unclassified`.
public enum ServiceSourceKind: String, Codable, Sendable, CaseIterable, Hashable {
    case launched, appInstalled, macOS, unclassified

    /// A value from a newer collector or app that this version does not know reads as unclassified instead of failing the snapshot.
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unclassified
    }
    public var title: String {
        switch self {
        case .launched: "직접 띄움"
        case .appInstalled: "앱이 설치함"
        case .macOS: "macOS 기본"
        case .unclassified: "미분류"
        }
    }
    public var symbol: String {
        switch self {
        case .launched: "terminal"
        case .appInstalled: "app.badge"
        case .macOS: "apple.logo"
        case .unclassified: "questionmark.folder"
        }
    }
    public var rank: Int { Self.allCases.firstIndex(of: self) ?? Self.allCases.count }
}

/// A source classification with the evidence behind it. `evidence` names locations by category, app or vendor folder,
/// never a full user path, so it can cross the collector boundary like the other snapshot fields.
public struct ServiceProvenance: Codable, Sendable, Equatable {
    public var kind: ServiceSourceKind
    public var evidence: String
    /// Installing app (bundle display name, else bundle ID, else vendor folder) when known.
    public var appName: String?
    public var homebrew: Bool
    /// Set by the app for a person's own choice; never on the wire.
    public var manual = false
    /// Rebuilt from a collector that predates this field; never on the wire.
    public var legacyCollector = false

    public init(kind: ServiceSourceKind, evidence: String, appName: String? = nil, homebrew: Bool = false) {
        self.kind = kind; self.evidence = evidence; self.appName = appName; self.homebrew = homebrew
    }
    private enum CodingKeys: String, CodingKey { case kind, evidence, appName, homebrew }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decodeIfPresent(ServiceSourceKind.self, forKey: .kind) ?? .unclassified
        evidence = try container.decodeIfPresent(String.self, forKey: .evidence) ?? ""
        appName = try container.decodeIfPresent(String.self, forKey: .appName)
        homebrew = try container.decodeIfPresent(Bool.self, forKey: .homebrew) ?? false
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(evidence, forKey: .evidence)
        try container.encodeIfPresent(appName, forKey: .appName)
        if homebrew { try container.encode(true, forKey: .homebrew) }
    }

    /// Short text for the table: the app's name for installed services, otherwise the category.
    public var shortTitle: String {
        if kind == .appInstalled, let appName { return appName }
        return kind.title
    }
    public var accessibilityText: String {
        var parts = ["출처 \(kind.title)"]
        if kind == .appInstalled, let appName { parts.append(appName) }
        if homebrew { parts.append("Homebrew") }
        if manual { parts.append("직접 지정") }
        return parts.joined(separator: ", ")
    }

    static let noDefinition = ServiceProvenance(kind: .unclassified, evidence: "정의 파일을 찾지 못했습니다. 실행 등록만 관측됐습니다.")
    static let duplicateDefinition = ServiceProvenance(kind: .unclassified, evidence: "같은 Label의 정의 파일이 여러 개라 출처를 확정할 수 없습니다.")
    static let notInspected = ServiceProvenance(kind: .unclassified, evidence: "실행 파일 정보를 확인하지 않았습니다.")
    static let registrationDeferred = ServiceProvenance(kind: .unclassified, evidence: "정의 파일이 없고, 등록 정보 조회는 시간 예산을 넘어 다음 수집으로 미뤘습니다.")

    /// Initial value for a service built without a scan: only a definition under /System is evidence on its own.
    public static func definitionOnly(path: String?) -> ServiceProvenance {
        guard let path else { return noDefinition }
        if let root = ServiceProvenanceClassifier.systemRoot(of: path) { return ServiceProvenance(kind: .macOS, evidence: "정의 파일이 \(root)에 있습니다.") }
        return notInspected
    }

    /// Display value for a snapshot from a collector before 0.3.3, which only sent the path-based `origin`.
    /// Its macOS answer came from a /System definition and stays; everything else is unclassified rather than guessed.
    public static func legacy(_ origin: ServiceOrigin?) -> ServiceProvenance {
        var value: ServiceProvenance
        switch origin {
        case .macOS?: value = ServiceProvenance(kind: .macOS, evidence: "정의 파일이 /System/Library에 있습니다(구버전 수집기 보고).")
        case .added?: value = ServiceProvenance(kind: .unclassified, evidence: "구버전 수집기가 ‘추가됨’으로만 보고했습니다. 앱 설치인지 직접 띄운 것인지 세부 근거가 없습니다.")
        case .unknown?: value = ServiceProvenance(kind: .unclassified, evidence: "구버전 수집기가 출처를 확인하지 못했습니다.")
        case nil: value = ServiceProvenance(kind: .unclassified, evidence: "구버전 수집기라 출처 정보를 보내지 않습니다.")
        }
        value.legacyCollector = true
        return value
    }

    /// Wire limits; the client rejects anything larger like other oversized fields.
    public static let maxEvidenceBytes = 512
    /// Names come from files any app or local user controls (Info.plist names, folder names, bundle and team IDs).
    /// Control characters are dropped and the length is capped so one odd name can never make a snapshot invalid.
    public static let maxNameCharacters = 60
    /// Byte cap for one name, well under `maxAppNameBytes`, so evidence wording plus a name stays under `maxEvidenceBytes`.
    public static let maxNameBytes = 180
    /// nil when nothing displayable remains or the value looks like a path (a `/` would let a name carry a location off this Mac).
    public static func displayName(_ raw: String) -> String? {
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.contains("/"), !cleaned.hasPrefix("~") else { return nil }
        guard cleaned.count > maxNameCharacters || cleaned.utf8.count > maxNameBytes else { return cleaned }
        var result = ""
        for character in cleaned {
            guard result.count < maxNameCharacters - 1, result.utf8.count + character.utf8.count <= maxNameBytes - 3 else { break }
            result.append(character)
        }
        return result + "…"
    }
    /// What a client shows when a collector sends a provenance it cannot display safely: unclassified, never the raw text.
    public var displayable: ServiceProvenance {
        guard !isWireValid else { return self }
        var value = ServiceProvenance(kind: .unclassified, evidence: "수집기가 보낸 출처 정보가 형식 상한을 넘어 표시하지 않습니다.")
        value.legacyCollector = legacyCollector
        return value
    }
    public static let maxAppNameBytes = 256
    public var isWireValid: Bool {
        func clean(_ text: String, _ limit: Int) -> Bool {
            text.utf8.count <= limit && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
        return clean(evidence, Self.maxEvidenceBytes) && (appName.map { !$0.isEmpty && clean($0, Self.maxAppNameBytes) } ?? true)
    }
}

/// What the classifier needs from one definition. Only launch keys are kept; environment values and other plist content are not.
public struct DefinitionFacts: Sendable, Equatable {
    public enum Status: Sendable, Equatable { case parsed, missing, duplicate, unreadable(DefinitionIssue.Kind) }
    public var status: Status
    public var label: String
    public var path: String?
    public var program: String?
    public var arguments: [String]
    public var bundleProgram: String?
    public var associatedBundleIDs: [String]
    /// `WorkingDirectory`, used to place a relative script argument.
    public var workingDirectory: String?

    public init(status: Status = .parsed, label: String, path: String?, program: String? = nil, arguments: [String] = [], bundleProgram: String? = nil,
                associatedBundleIDs: [String] = [], workingDirectory: String? = nil) {
        self.status = status; self.label = label; self.path = path; self.program = program; self.arguments = arguments
        self.bundleProgram = bundleProgram; self.associatedBundleIDs = associatedBundleIDs; self.workingDirectory = workingDirectory
    }
    public init(label: String, path: String, plist: [String: Any]) {
        let associated: [String]
        if let list = plist["AssociatedBundleIdentifiers"] as? [String] { associated = list }
        else if let single = plist["AssociatedBundleIdentifiers"] as? String { associated = [single] }
        else { associated = [] }
        self.init(label: label, path: path, program: plist["Program"] as? String, arguments: (plist["ProgramArguments"] as? [Any])?.compactMap { $0 as? String } ?? [],
                  bundleProgram: plist["BundleProgram"] as? String, associatedBundleIDs: associated.filter { !$0.isEmpty }, workingDirectory: plist["WorkingDirectory"] as? String)
    }
}

/// Code signature facts used as evidence.
public enum CodeSignature: Sendable, Equatable {
    /// Satisfies `anchor apple`: Apple's own signing (platform binaries and Apple apps).
    case apple
    /// Third-party signature with a Team ID (Developer ID or another Apple-issued certificate).
    case team(String)
    case adHoc, unsigned
    /// A signature is present but does not validate (modified or damaged binary). Its Team ID is not evidence.
    case invalid
    case missing, denied, unknown
}

/// Whether a path can be looked at, checked before its location is used as evidence.
public enum FileStatus: Sendable, Equatable { case present, missing, denied }

public struct AppBundleInfo: Sendable, Equatable {
    public let path: String
    public let displayName: String?
    public let bundleID: String?
    public init(path: String, displayName: String?, bundleID: String?) { self.path = path; self.displayName = displayName; self.bundleID = bundleID }
    /// Display name, else bundle ID, else the bundle's file name.
    public var name: String {
        if let displayName, !displayName.isEmpty { return displayName }
        if let bundleID, !bundleID.isEmpty { return bundleID }
        return ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }
}

/// File system and signature lookups behind the classifier, injectable so the rules can be tested with synthetic paths.
public protocol ProvenanceInspecting: Sendable {
    var home: String { get }
    func resolvingSymlinks(_ path: String) -> String
    func exists(_ path: String) -> Bool
    func fileStatus(_ path: String) -> FileStatus
    func modificationDate(_ path: String) -> Date?
    func signature(_ path: String) -> CodeSignature
    func bundle(at path: String) -> AppBundleInfo?
    func appName(bundleIdentifier: String) -> String?
    /// Installed app bundle for a bundle ID (LaunchServices).
    func appBundlePath(bundleIdentifier: String) -> String?
}

/// Pure rules evaluated top to bottom. The first matching category wins.
public enum ServiceProvenanceClassifier {
    public static let systemRoots = ["/System/Library/LaunchAgents", "/System/Library/LaunchDaemons"]
    public static let homebrewPrefixes = ["/opt/homebrew/", "/usr/local/Cellar/", "/usr/local/opt/", "/usr/local/Homebrew/", "/usr/local/Caskroom/", "/usr/local/var/homebrew/"]
    /// launchd's default PATH for a bare program name.
    static let launchdPath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    static let interpreters: Set<String> = ["python", "python2", "python3", "pythonw", "node", "nodejs", "bash", "sh", "zsh", "dash", "ksh", "fish", "tcsh", "csh",
                                            "ruby", "perl", "php", "java", "deno", "bun", "osascript", "lua", "rscript", "tclsh", "pwsh", "swift", "uv", "uvx"]

    static func systemRoot(of definitionPath: String) -> String? {
        let parent = (definitionPath as NSString).deletingLastPathComponent
        return systemRoots.contains(parent) ? parent : nil
    }

    /// What a definition starts: the executable launchd runs and, for interpreters, the script or inline command it runs.
    struct LaunchTarget: Equatable {
        var executable: String?
        var interpreter: String?
        var script: String?
        /// A relative script argument that could not be placed (no absolute `WorkingDirectory`): still a script, but no location evidence.
        var relativeScript: String?
        /// `-c`, `-e`, `--eval` or `-m`: the command or module is given inline instead of as a script file.
        var inlineFlag: String?
        var hasScript: Bool { script != nil || relativeScript != nil }
        /// Path whose location is the evidence: the script for interpreters, else the executable.
        var subject: String? { interpreter != nil ? script : executable }
    }

    static func interpreterName(_ path: String) -> String? {
        var name = (path as NSString).lastPathComponent.lowercased()
        if interpreters.contains(name) { return name }
        // python3.12, ruby3.3 → python3 / ruby
        while let last = name.last, last.isNumber || last == "." {
            let trimmed = String(name.dropLast())
            if interpreters.contains(trimmed) { return trimmed }
            name = trimmed
        }
        return interpreters.contains(name) ? name : nil
    }

    static func launchTarget(_ facts: DefinitionFacts, environment: ProvenanceInspecting) -> LaunchTarget {
        // SMAppService: BundleProgram is relative to the app bundle holding the definition. Outside a bundle it names nothing.
        if facts.program == nil, let bundleProgram = facts.bundleProgram, !bundleProgram.hasPrefix("/"), !bundleProgram.contains(".."),
           let bundle = facts.path.flatMap(definitionAppBundle) {
            return LaunchTarget(executable: environment.resolvingSymlinks(((bundle as NSString).appendingPathComponent(bundleProgram) as NSString).standardizingPath))
        }
        var arguments = facts.arguments
        guard let first = facts.program ?? arguments.first, !first.isEmpty else { return LaunchTarget() }
        if facts.program == nil { arguments.removeFirst() }
        else if !arguments.isEmpty { arguments.removeFirst() } // argv[0] when Program is set
        var executable = absolute(first, environment: environment)
        var name = interpreterName(first)
        // /usr/bin/env [-flags] [VAR=value…] interpreter script
        if (first as NSString).lastPathComponent == "env" {
            while let next = arguments.first, next.hasPrefix("-") || next.contains("=") { arguments.removeFirst() }
            if let next = arguments.first {
                arguments.removeFirst()
                name = interpreterName(next)
                executable = absolute(next, environment: environment)
                if name == nil { return LaunchTarget(executable: executable) }
            }
        }
        guard let name else { return LaunchTarget(executable: executable) }
        var target = LaunchTarget(executable: executable, interpreter: name)
        /// Absolute and `~/` arguments are resolved; a relative one is placed under an absolute `WorkingDirectory`, else kept as a bare fact.
        func place(_ argument: String) {
            if let resolved = absolute(argument, environment: environment, searchPath: false) { target.script = resolved; return }
            if !argument.contains("~"), let directory = facts.workingDirectory, directory.hasPrefix("/") {
                target.script = environment.resolvingSymlinks(((directory as NSString).appendingPathComponent(argument) as NSString).standardizingPath)
            } else { target.relativeScript = argument }
        }
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if ["-c", "-e", "--eval", "-m"].contains(argument) { target.inlineFlag = argument; return target }
            if name == "java", argument == "-jar", index + 1 < arguments.count { place(arguments[index + 1]); return target }
            if argument.hasPrefix("-") { index += 1; continue }
            if ["deno", "bun", "uv", "uvx"].contains(name), ["run", "x", "tool"].contains(argument) { index += 1; continue }
            place(argument)
            return target
        }
        return target
    }

    /// Absolute, symlink-resolved path. A bare name is looked up on launchd's default PATH; nil when it is not found there.
    static func absolute(_ value: String, environment: ProvenanceInspecting, searchPath: Bool = true) -> String? {
        if value.hasPrefix("/") { return environment.resolvingSymlinks((value as NSString).standardizingPath) }
        if value.hasPrefix("~/") { return environment.resolvingSymlinks((environment.home as NSString).appendingPathComponent(String(value.dropFirst(2)))) }
        guard searchPath, !value.contains("/") else { return nil }
        return launchdPath.lazy.map { ($0 as NSString).appendingPathComponent(value) }.first(where: environment.exists).map(environment.resolvingSymlinks)
    }

    /// Outermost `.app` bundle containing `path`, so a helper app nested inside a larger app names the larger app.
    static func enclosingAppBundle(_ path: String) -> String? {
        var built = ""
        for component in (path as NSString).pathComponents.dropFirst() {
            built += "/" + component
            if component.lowercased().hasSuffix(".app") { return built }
        }
        return nil
    }

    /// App bundle for a definition registered through SMAppService (`<App>.app/Contents/Library/LaunchAgents|LaunchDaemons/…`).
    static func definitionAppBundle(_ definitionPath: String) -> String? {
        let parent = (definitionPath as NSString).deletingLastPathComponent
        for suffix in ["/Contents/Library/LaunchAgents", "/Contents/Library/LaunchDaemons"] where parent.hasSuffix(suffix) {
            let bundle = String(parent.dropLast(suffix.count))
            if bundle.lowercased().hasSuffix(".app") { return bundle }
        }
        return nil
    }

    /// Vendor folder for `…/Library/Application Support/<vendor>/…`, system-wide or in the person's home.
    static func applicationSupportVendor(_ path: String, home: String) -> String? {
        for root in ["/Library/Application Support/", (home as NSString).appendingPathComponent("Library/Application Support") + "/"] where path.hasPrefix(root) {
            let rest = path.dropFirst(root.count)
            guard let slash = rest.firstIndex(of: "/") else { return nil } // directly in Application Support: no vendor folder
            let vendor = String(rest[..<slash])
            return vendor.isEmpty ? nil : vendor
        }
        return nil
    }

    /// Human category for a path outside app bundles, or nil when it is not a user location.
    static func userLocation(_ path: String, home: String) -> String? {
        let homePrefix = home.hasSuffix("/") ? home : home + "/"
        if path.hasPrefix(homePrefix) { return "홈 폴더" }
        if path.hasPrefix("/Users/") { return "사용자 폴더(/Users)" }
        if path.hasPrefix("/opt/") { return "/opt" }
        if path.hasPrefix("/usr/local/") { return "/usr/local" }
        if path.hasPrefix("/Volumes/") { return "외부 볼륨(/Volumes)" }
        return nil
    }

    public static func classify(_ facts: DefinitionFacts, environment: ProvenanceInspecting) -> ServiceProvenance { evaluate(facts, environment: environment).provenance }

    /// The classification plus the file whose modification date invalidates it, for the cache.
    static func evaluate(_ facts: DefinitionFacts, environment env: ProvenanceInspecting) -> (provenance: ServiceProvenance, inspected: String?) {
        switch facts.status {
        case .missing: return (.noDefinition, nil)
        case .duplicate: return (.duplicateDefinition, nil)
        case let .unreadable(kind):
            let reason = kind == .permissionDenied ? "읽기 권한이 없어" : "읽지 못해(\(kind.rawValue))"
            return (ServiceProvenance(kind: .unclassified, evidence: "정의 파일을 \(reason) 출처를 판단하지 않았습니다."), nil)
        case .parsed: break
        }
        guard let path = facts.path else { return (.noDefinition, nil) }
        // 1. macOS: a definition shipped under /System.
        if let root = systemRoot(of: path) { return (ServiceProvenance(kind: .macOS, evidence: "정의 파일이 \(root)에 있습니다."), nil) }

        let target = launchTarget(facts, environment: env)
        let subject = target.subject
        // The cache re-checks the file whose location is the evidence: the script for interpreters, else the executable.
        // An interpreter's own state is not evidence (its path change is caught by comparing the resolved target).
        let inspected = subject ?? target.executable
        // Signatures are only evidence for a binary launchd runs directly; an interpreter's signature says nothing about the script.
        var signatureCache: CodeSignature??
        func signature() -> CodeSignature? {
            if let cached = signatureCache { return cached }
            let value: CodeSignature? = target.interpreter == nil ? target.executable.map(env.signature) : nil
            signatureCache = .some(value)
            return value
        }
        func done(_ kind: ServiceSourceKind, _ evidence: String, app: String? = nil, homebrew: Bool = false) -> (ServiceProvenance, String?) {
            let value = ServiceProvenance(kind: kind, evidence: evidence, appName: app, homebrew: homebrew)
            // Names are capped above; this only guards future wording from producing a snapshot clients would refuse.
            return (value.isWireValid ? value : ServiceProvenance(kind: kind, evidence: String(evidence.prefix(120)), appName: nil, homebrew: homebrew), inspected)
        }
        // AssociatedBundleIdentifiers is the definition's own claim: it counts only for an app LaunchServices finds installed,
        // and the name comes from that app. An ID that resolves to nothing is not evidence (coordinator decision, see review response).
        let associatedApp: String? = facts.associatedBundleIDs.prefix(8).lazy.compactMap { installedAppBundle($0, environment: env) }.first
            .map { appDisplayName(bundlePath: $0, environment: env) }
        /// Team ID of a signature that validated; nil for interpreters, ad-hoc, unsigned, invalid or unreadable executables.
        func validTeam() -> String? {
            guard case let .team(raw)? = signature() else { return nil }
            return ServiceProvenance.displayName(raw) ?? "확인 불가"
        }

        // 1b. macOS: an Apple label whose executable carries Apple's own signature.
        if facts.label.hasPrefix("com.apple."), signature() == .apple {
            return done(.macOS, "Label이 com.apple.로 시작하고 실행 파일이 Apple 서명입니다.")
        }

        // 2. Installed by an app.
        // A definition inside an app bundle is SMAppService's layout; the definition itself was read, so its location is evidence.
        if let definitionBundle = definitionAppBundle(path) {
            let name = appDisplayName(bundlePath: definitionBundle, environment: env)
            return done(.appInstalled, facts.bundleProgram != nil ? "‘\(name)’ 앱 번들 안의 정의입니다(SMAppService · BundleProgram)." : "정의 파일이 ‘\(name)’ 앱 번들 안에 있습니다(SMAppService).", app: name)
        }
        // Location evidence needs a target that can be looked at: a missing or unreadable target is evidence of nothing.
        let what = target.interpreter != nil ? "실행 스크립트가" : "실행 파일이"
        if let subject {
            let problem: String?
            switch env.fileStatus(subject) {
            case .present: problem = nil
            case .missing: problem = target.interpreter != nil ? "실행 스크립트를 찾지 못했습니다." : "실행 파일을 찾지 못했습니다."
            case .denied: problem = target.interpreter != nil ? "실행 스크립트를 읽을 권한이 없어 확인하지 못했습니다." : "실행 파일을 읽을 권한이 없어 서명을 확인하지 못했습니다."
            }
            if let problem {
                // The Homebrew label is evidence on its own; everything else here would have been read from the missing file.
                if facts.label.hasPrefix("homebrew.mxcl.") { return done(.launched, "Homebrew 서비스입니다(homebrew.mxcl. Label). " + problem, homebrew: true) }
                return done(.unclassified, problem)
            }
        }
        if let subject, let bundlePath = enclosingAppBundle(subject) {
            let name = appDisplayName(bundlePath: bundlePath, environment: env)
            return done(.appInstalled, "\(what) ‘\(name)’ 앱 번들 안에 있습니다.", app: name)
        }
        // Helper and vendor locations count only with a validated third-party Team ID signature on the executable:
        // anyone can create an Application Support folder, and an admin-dropped unsigned binary is no app's helper.
        if let subject, subject.hasPrefix("/Library/PrivilegedHelperTools/"), let team = validTeam() {
            return done(.appInstalled, "실행 파일이 /Library/PrivilegedHelperTools에 있고 서드파티 개발자 서명(팀 ID \(team))입니다.", app: associatedApp)
        }
        if let subject, let vendor = applicationSupportVendor(subject, home: env.home).flatMap(ServiceProvenance.displayName), let team = validTeam() {
            return done(.appInstalled, "실행 파일이 Application Support의 ‘\(vendor)’ 폴더에 있고 서드파티 개발자 서명(팀 ID \(team))입니다.", app: associatedApp ?? vendor)
        }
        if let associatedApp {
            return done(.appInstalled, "정의에 연결된 앱 ‘\(associatedApp)’이 설치되어 있습니다(AssociatedBundleIdentifiers).", app: associatedApp)
        }
        // Only a validated signature yields `.team`; an invalid one never counts as a developer's signature.
        if let team = validTeam() {
            return done(.appInstalled, "실행 파일이 서드파티 개발자 서명(팀 ID \(team))입니다.")
        }

        // 3. Launched by the person: interpreters, user locations, unsigned or ad-hoc binaries. Homebrew is labeled, not separated.
        let brewLabel = facts.label.hasPrefix("homebrew.mxcl.")
        let brewPath = subject.map { path in homebrewPrefixes.contains { path.hasPrefix($0) } } ?? false
        let brew = brewLabel || brewPath
        if brewLabel { return done(.launched, "Homebrew 서비스입니다(homebrew.mxcl. Label).", homebrew: true) }
        if let interpreter = target.interpreter, target.hasScript || target.inlineFlag != nil {
            let evidence: String
            if let flag = target.inlineFlag { evidence = flag == "-m" ? "\(interpreter) 모듈(-m)을 실행합니다." : "\(interpreter)로 명령(\(flag))을 직접 실행합니다." }
            else if target.script == nil { evidence = "실행 대상이 \(interpreter) 스크립트입니다(상대 경로라 위치는 확인하지 않음)." }
            else { evidence = "실행 대상이 \(interpreter) 스크립트입니다." }
            return done(.launched, evidence, homebrew: brew)
        }
        if brewPath { return done(.launched, "\(what) Homebrew 경로에 있습니다.", homebrew: true) }
        if let subject, let location = userLocation(subject, home: env.home) {
            return done(.launched, "\(what) 앱 번들 밖 사용자 경로(\(location))에 있습니다.")
        }
        switch signature() {
        case .adHoc?: return done(.launched, "실행 파일이 ad-hoc 서명입니다(배포용 서명 없음).")
        case .unsigned?: return done(.launched, "실행 파일에 코드 서명이 없습니다.")
        default: break
        }

        // 4. Not enough evidence.
        if facts.program == nil && facts.arguments.isEmpty {
            // BundleProgram outside an app bundle has no bundle to be relative to, so it links the job to no app.
            return done(.unclassified, facts.bundleProgram != nil ? "앱 번들 밖 정의의 BundleProgram은 앱과 연결할 근거가 없어 판단하지 않았습니다." : "정의에 실행 파일(Program·ProgramArguments)이 없습니다.")
        }
        if let interpreter = target.interpreter { return done(.unclassified, "\(interpreter) 실행 대상을 정의에서 찾지 못했습니다.") }
        guard target.executable != nil else { return done(.unclassified, "실행 파일 경로를 확인하지 못했습니다(PATH 이름).") }
        switch signature() {
        case .invalid?: return done(.unclassified, "실행 파일 서명이 유효하지 않아 판단하지 않았습니다.")
        case .denied?: return done(.unclassified, "실행 파일을 읽을 권한이 없어 서명을 확인하지 못했습니다.")
        case .missing?: return done(.unclassified, "실행 파일을 찾지 못했습니다.")
        case .apple?: return done(.unclassified, "Apple 서명 실행 파일이지만 Label이 com.apple.이 아니어서 판단하지 않았습니다.")
        default: return done(.unclassified, "실행 파일 위치와 서명으로 출처를 판단할 근거가 부족합니다.")
        }
    }

    /// LaunchServices answer checked against the disk: the bundle must exist and its CFBundleIdentifier must be the one asked for.
    /// A stale or mismatched answer is no installed app, so it is never evidence.
    static func installedAppBundle(_ bundleIdentifier: String, environment: ProvenanceInspecting) -> String? {
        guard let path = environment.appBundlePath(bundleIdentifier: bundleIdentifier), environment.bundle(at: path)?.bundleID == bundleIdentifier else { return nil }
        return path
    }

    /// Safe name for an app bundle: display name, then bundle ID, then the bundle's file name, each cleaned; never a path.
    static func appDisplayName(bundlePath: String, environment: ProvenanceInspecting) -> String {
        let info = environment.bundle(at: bundlePath)
        let candidates = [info?.displayName, info?.bundleID, ((bundlePath as NSString).lastPathComponent as NSString).deletingPathExtension]
        return candidates.lazy.compactMap { $0.flatMap(ServiceProvenance.displayName) }.first ?? "이름 없는 앱"
    }
}

/// Real lookups. Signatures use the Security framework (no `codesign` process) with basic validation only:
/// the signature and code directory are checked, the executable pages and resources are not re-hashed.
public struct SystemProvenanceInspector: ProvenanceInspecting {
    public let home: String
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) { self.home = home.standardizedFileURL.path }
    public func resolvingSymlinks(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
    public func exists(_ path: String) -> Bool { access(path, F_OK) == 0 }
    public func fileStatus(_ path: String) -> FileStatus {
        if access(path, F_OK) != 0 { return errno == EACCES || errno == EPERM ? .denied : .missing }
        return access(path, R_OK) == 0 ? .present : .denied
    }
    public func modificationDate(_ path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
    }
    public func signature(_ path: String) -> CodeSignature {
        if access(path, F_OK) != 0 { return errno == EACCES || errno == EPERM ? .denied : .missing }
        if access(path, R_OK) != 0 { return .denied }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return .unknown }
        let basic = SecCSFlags(rawValue: kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources)
        var requirement: SecRequirement?
        if SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
           SecStaticCodeCheckValidity(code, basic, requirement) == errSecSuccess { return .apple }
        let validity = SecStaticCodeCheckValidity(code, basic, nil)
        if validity == errSecCSUnsigned { return .unsigned }
        // Signing information (Team ID, flags) is read only from a signature that validated.
        guard validity == errSecSuccess else { return .invalid }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess, let dictionary = info as? [String: Any] else { return .unknown }
        if let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty { return .team(team) }
        let flags = (dictionary[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        if flags & SecCodeSignatureFlags.adhoc.rawValue != 0 { return .adHoc }
        if dictionary[kSecCodeInfoIdentifier as String] == nil { return .unsigned }
        return .unknown
    }
    public func bundle(at path: String) -> AppBundleInfo? {
        let plistPath = (path as NSString).appendingPathComponent("Contents/Info.plist")
        // Size is checked before reading so a huge Info.plist cannot stall a collection tick.
        guard let size = (try? FileManager.default.attributesOfItem(atPath: plistPath))?[.size] as? NSNumber, size.intValue < 1_048_576,
              let data = FileManager.default.contents(atPath: plistPath), data.count < 1_048_576,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        let display = (plist["CFBundleDisplayName"] as? String) ?? (plist["CFBundleName"] as? String)
        return AppBundleInfo(path: path, displayName: display, bundleID: plist["CFBundleIdentifier"] as? String)
    }
    public func appName(bundleIdentifier: String) -> String? {
        appBundlePath(bundleIdentifier: bundleIdentifier).map { ServiceProvenanceClassifier.appDisplayName(bundlePath: $0, environment: self) }
    }
    public func appBundlePath(bundleIdentifier: String) -> String? {
        guard !bundleIdentifier.isEmpty, bundleIdentifier.utf8.count <= 255,
              let urls = LSCopyApplicationURLsForBundleIdentifier(bundleIdentifier as CFString, nil)?.takeRetainedValue() as? [URL] else { return nil }
        // LaunchServices can list moved or deleted copies; only a bundle on disk with the same identifier counts.
        return urls.prefix(8).lazy.map(\.path).first { bundle(at: $0)?.bundleID == bundleIdentifier }
    }
}

/// What launchd itself records about a job without a definition file in the standard folders. Only these fields are read from
/// `launchctl print`; environment, arguments and other output are discarded.
public struct JobRegistration: Sendable, Equatable {
    public static let serviceManagement = "com.apple.xpc.ServiceManagement"
    public var managedBy: String?
    public var parentBundleID: String?
    /// `program identifier`: the executable relative to the parent bundle for SMAppService jobs.
    public var programIdentifier: String?
    public init(managedBy: String?, parentBundleID: String?, programIdentifier: String?) {
        self.managedBy = managedBy; self.parentBundleID = parentBundleID; self.programIdentifier = programIdentifier
    }
    public var isServiceManagement: Bool { managedBy == Self.serviceManagement }
}

/// One launchd answer. `timedOut` is kept apart from `none` so a slow call is retried on a later scan instead of cached as "no job".
public enum RegistrationAnswer: Sendable, Equatable { case found(JobRegistration), none, timedOut }

public protocol JobRegistrationReading: Sendable {
    /// Must return within `timeout` seconds (the remaining scan budget, at most the per-call limit).
    func registration(domain: String, label: String, timeout: TimeInterval) -> RegistrationAnswer
}

/// `launchctl print <domain>/<label>`, read-only. Asked only for labels that launchd runs but no standard folder defines,
/// excluding `com.apple.` and `application.` jobs, so a scan makes a handful of calls; results are cached per label and PID.
public final class LaunchctlRegistrations: JobRegistrationReading, @unchecked Sendable {
    public static let shared = LaunchctlRegistrations()
    private let lock = NSLock()
    public init() {}
    /// `timeout` comes from the scan budget in `ProvenanceProvider`; exit and output waits share it.
    public func registration(domain: String, label: String, timeout: TimeInterval) -> RegistrationAnswer {
        let result: CommandResult
        do { result = try Shell.run("/bin/launchctl", ["print", domain + "/" + label], within: timeout) }
        catch { return (error as? BoardError)?.errorDescription?.contains("시간 초과") == true ? .timedOut : .none }
        guard result.code == 0 else { return .none }
        return Self.parse(result.output, domain: domain, label: label).map(RegistrationAnswer.found) ?? .none
    }
    /// Fields are taken only from a complete answer for the requested job: the first line must be `<domain>/<label> = {`,
    /// braces must appear only as a trailing `{` or a lone `}`, the outer block must close, and nothing may follow it.
    /// Only `key = value` lines directly inside that block count; nested blocks (environment, coalitions) are skipped.
    /// Anything else is an unknown format and yields nil, which leaves the job unclassified.
    public static func parse(_ text: String, domain: String, label: String) -> JobRegistration? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let header = lines.first, header == domain + "/" + label + " = {" else { return nil }
        var managedBy: String?, parent: String?, program: String?
        var depth = 1
        for (index, line) in lines.enumerated().dropFirst() {
            if line == "}" {
                depth -= 1
                if depth == 0 { guard index == lines.count - 1 else { return nil }; break }
                continue
            }
            if line.hasSuffix("{") { depth += 1; continue }
            guard !line.contains("{"), !line.contains("}") else { return nil }
            guard depth == 1, let range = line.range(of: " = ") else { continue }
            let key = line[..<range.lowerBound], value = String(line[range.upperBound...])
            switch key {
            case "managed_by": managedBy = value
            case "parent bundle identifier": parent = value
            case "program identifier": program = value.range(of: " (mode:").map { String(value[..<$0.lowerBound]) } ?? value
            default: break
            }
        }
        guard depth == 0, managedBy != nil || parent != nil else { return nil }
        return JobRegistration(managedBy: managedBy, parentBundleID: parent, programIdentifier: program)
    }
}

/// Classifier with caches. Definitions are keyed by path, modification date and the launch target as resolved on this scan
/// (so a re-pointed symlink or a relocated script re-evaluates) plus the target's modification date and access status.
/// Thread-safe; one instance per process and purpose.
public final class ProvenanceProvider: @unchecked Sendable {
    /// Definition-based only; never runs launchctl. The default for scans whose caller does not observe launchd itself.
    public static let shared = ProvenanceProvider(inspector: SystemProvenanceInspector())
    /// Also asks launchd about jobs without a standard definition (SMAppService). For the local-only board and the collector.
    public static let live = ProvenanceProvider(inspector: SystemProvenanceInspector(), registrations: LaunchctlRegistrations.shared)
    public let inspector: ProvenanceInspecting
    public let registrations: JobRegistrationReading?
    private struct Entry {
        let definitionModified: Date?; let facts: DefinitionFacts; let target: ServiceProvenanceClassifier.LaunchTarget
        let inspected: String?; let inspectedModified: Date?; let inspectedStatus: FileStatus?; let value: ServiceProvenance
    }
    private var cache: [String: Entry] = [:]
    /// launchd's answer per job, and its classification once finished. `value == nil` means launchctl answered but the bundle
    /// lookup ran out of budget; the next scan finishes it without calling launchctl again.
    private var jobs: [String: (pid: Int?, at: Date, registration: JobRegistration?, value: ServiceProvenance??)] = [:]
    private let lock = NSLock()
    /// Lookups that ran the classifier or launchctl, for tests and measurement.
    public private(set) var evaluations = 0
    public private(set) var registrationLookups = 0
    /// A registration is re-read when its PID changes or after this long.
    public var registrationTTL: TimeInterval = 600
    /// Per scan: at most this many uncached launchctl calls, within the time bound below (well inside the 10 s collection interval).
    public var registrationLookupsPerScan = 6
    /// Upper bound on the whole lookup phase of one scan (launchctl calls and bundle-definition search), plus at most
    /// `registrationMinimumCall` for the step in progress when it runs out.
    public var registrationSeconds: TimeInterval = 2
    /// Per-call cap, and the least remaining budget worth starting a call with.
    public var registrationCallLimit: TimeInterval = 1
    public var registrationMinimumCall: TimeInterval = 0.2
    private let clock: @Sendable () -> TimeInterval

    public init(inspector: ProvenanceInspecting, registrations: JobRegistrationReading? = nil,
                clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.inspector = inspector; self.registrations = registrations; self.clock = clock
    }

    public func provenance(for facts: DefinitionFacts, definitionModified: Date?) -> ServiceProvenance {
        guard facts.status == .parsed, let path = facts.path else { return ServiceProvenanceClassifier.classify(facts, environment: inspector) }
        // /System definitions are decided by their folder alone: no target to resolve, nothing to cache.
        if ServiceProvenanceClassifier.systemRoot(of: path) != nil { return ServiceProvenanceClassifier.classify(facts, environment: inspector) }
        let target = ServiceProvenanceClassifier.launchTarget(facts, environment: inspector)
        lock.lock()
        let cached = cache[path]
        lock.unlock()
        if let cached, cached.definitionModified == definitionModified, cached.facts == facts, cached.target == target,
           cached.inspectedModified == cached.inspected.flatMap(inspector.modificationDate),
           cached.inspectedStatus == cached.inspected.map(inspector.fileStatus) { return cached.value }
        let result = ServiceProvenanceClassifier.evaluate(facts, environment: inspector)
        let entry = Entry(definitionModified: definitionModified, facts: facts, target: target, inspected: result.inspected,
                          inspectedModified: result.inspected.flatMap(inspector.modificationDate), inspectedStatus: result.inspected.map(inspector.fileStatus), value: result.provenance)
        lock.lock(); cache[path] = entry; evaluations += 1; lock.unlock()
        return result.provenance
    }

    /// Labels worth asking launchd about: Apple's own XPC jobs and LaunchServices app instances are never SMAppService registrations of interest.
    public static func asksLaunchd(about label: String) -> Bool { !label.hasPrefix("com.apple.") && !label.hasPrefix("application.") }

    /// Source of a job launchd runs without a definition in the standard folders, from what launchd records about it.
    /// nil without a registration reader, for excluded labels, or when launchd does not report it as an SMAppService job.
    public func registeredProvenance(domain: String, label: String, pid: Int?, now: Date = Date()) -> ServiceProvenance? {
        registeredProvenances(domain: domain, jobs: [(label, pid)], now: now)[label] ?? nil
    }

    /// Lookups for one scan, in label order. Cached answers are free. The whole phase — launchctl calls and the bundle-definition
    /// search for their answers — ends by `registrationSeconds` (plus one step): each call gets the remaining budget as its time
    /// limit, no call starts with less than `registrationMinimumCall` left, and a search that runs past the budget stops.
    /// Jobs not finished get `registrationDeferred` this scan and continue on a later one; launchd's answer is kept, so a job
    /// whose search ran out is not asked again. Result: label → provenance, or nil when launchd reports no SMAppService job.
    public func registeredProvenances(domain: String, jobs requested: [(label: String, pid: Int?)], now: Date = Date()) -> [String: ServiceProvenance?] {
        guard let registrations else { return [:] }
        var result: [String: ServiceProvenance?] = [:]
        let deadline = clock() + registrationSeconds
        var calls = 0
        for (label, pid) in requested.sorted(by: { $0.label < $1.label }) where Self.asksLaunchd(about: label) {
            let key = domain + "/" + label
            lock.lock()
            let cached = jobs[key].flatMap { $0.pid == pid && now.timeIntervalSince($0.at) < registrationTTL ? $0 : nil }
            lock.unlock()
            if let cached, let value = cached.value { result[label] = .some(value); continue }
            let registration: JobRegistration?
            if let cached { registration = cached.registration }
            else {
                let remaining = deadline - clock()
                guard calls < registrationLookupsPerScan, remaining >= registrationMinimumCall else { result[label] = .some(.registrationDeferred); continue }
                calls += 1
                let answer = registrations.registration(domain: domain, label: label, timeout: min(registrationCallLimit, remaining))
                lock.lock(); registrationLookups += 1; lock.unlock()
                switch answer {
                case .timedOut: result[label] = .some(.registrationDeferred); continue
                case let .found(value): registration = value
                case .none: registration = nil
                }
                lock.lock(); jobs[key] = (pid, now, registration, nil); lock.unlock()
            }
            guard let outcome = registration.map({ classifyRegistration($0, domain: domain, label: label, deadline: deadline) }) ?? .some(nil) else {
                result[label] = .some(.registrationDeferred); continue
            }
            lock.lock(); jobs[key] = (pid, now, registration, .some(outcome)); lock.unlock()
            result[label] = .some(outcome)
        }
        return result
    }

    /// An SMAppService job: its definition is looked for only in the parent app's own `Contents/Library/LaunchAgents|LaunchDaemons`.
    /// Found → classified like any definition (in-bundle layout). Not found → still app-installed: `managed_by` and the parent
    /// bundle come from launchd and the system's background-item records, not from the job's own claims.
    /// Outer nil: the budget ran out before the next step (deferred). Inner nil: not an SMAppService job.
    func classifyRegistration(_ registration: JobRegistration, domain: String, label: String, deadline: TimeInterval) -> ServiceProvenance?? {
        guard registration.isServiceManagement, let parent = registration.parentBundleID, !parent.isEmpty else { return .some(nil) }
        func inTime() -> Bool { clock() < deadline }
        guard inTime() else { return nil }
        guard let bundle = ServiceProvenanceClassifier.installedAppBundle(parent, environment: inspector) else {
            return ServiceProvenance(kind: .appInstalled, evidence: "macOS 서비스 관리(SMAppService)가 등록한 서비스입니다. 상위 앱은 설치 위치를 찾지 못했습니다.",
                                     appName: ServiceProvenance.displayName(parent))
        }
        let folder = (bundle as NSString).appendingPathComponent(domain == "system" ? "Contents/Library/LaunchDaemons" : "Contents/Library/LaunchAgents")
        guard inTime() else { return nil }
        if let urls = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil) {
            for url in urls.sorted(by: { $0.path < $1.path }) where url.pathExtension == "plist" {
                guard inTime() else { return nil }
                guard case let .definition(plist, found) = DefinitionReader.read(url), found == label else { continue }
                let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
                guard inTime() else { return nil }
                return provenance(for: DefinitionFacts(label: label, path: url.path, plist: plist), definitionModified: modified)
            }
        }
        guard inTime() else { return nil }
        let name = ServiceProvenanceClassifier.appDisplayName(bundlePath: bundle, environment: inspector)
        return ServiceProvenance(kind: .appInstalled, evidence: "macOS 서비스 관리(SMAppService)가 ‘\(name)’ 앱으로 등록한 서비스입니다.", appName: name)
    }
}

/// A person's own source choices, keyed like groups (`local|domain/label` or `<server ID>|domain/label`) so they apply to
/// remote services too and survive the local collector identity changing. Unknown stored values are kept but ignored.
public struct ProvenanceOverrides: Equatable, Sendable {
    public static let key = "serviceOriginOverrides"
    public private(set) var raw: [String: String]
    public init(raw: [String: String] = [:]) { self.raw = raw }
    public init(defaults: UserDefaults) { self.init(raw: defaults.dictionary(forKey: Self.key)?.compactMapValues { $0 as? String } ?? [:]) }
    public func save(to defaults: UserDefaults) {
        if raw.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(raw, forKey: Self.key) }
    }
    public func kind(for key: String) -> ServiceSourceKind? { raw[key].flatMap(ServiceSourceKind.init(rawValue:)) }
    /// nil returns the service to the automatic classification.
    public mutating func set(_ kind: ServiceSourceKind?, for key: String) { raw[key] = kind?.rawValue }
    public func apply(_ automatic: ServiceProvenance, key: String) -> ServiceProvenance {
        guard let kind = kind(for: key) else { return automatic }
        var value = ServiceProvenance(kind: kind, evidence: "직접 지정 · 자동 판정은 ‘\(automatic.kind.title)’: \(automatic.evidence)",
                                      appName: kind == .appInstalled ? automatic.appName : nil, homebrew: kind == .launched && automatic.homebrew)
        value.manual = true
        value.legacyCollector = automatic.legacyCollector
        return value
    }
}
