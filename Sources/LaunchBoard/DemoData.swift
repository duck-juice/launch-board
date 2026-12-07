import Foundation
import LaunchBoardCore

/// Synthetic data for the demo mode and UI checks. Every name, host and number here is invented; nothing is read from this Mac,
/// no connection is opened and nothing is written to disk.
enum DemoData {
    static let localServerID = ServerID(UUID(uuidString: "D3E0A000-0000-4000-8000-000000000001")!)
    static let studioID = ServerID(UUID(uuidString: "D3E0A000-0000-4000-8000-000000000002")!)
    static let miniID = ServerID(UUID(uuidString: "D3E0A000-0000-4000-8000-000000000003")!)
    static let labID = ServerID(UUID(uuidString: "D3E0A000-0000-4000-8000-000000000004")!)
    static let sampleInterval: TimeInterval = 10
    /// The data set this launch shows. Set once at launch from `--demo-set` (DEBUG, with `--demo`) before the board model exists; tests that
    /// switch it put it back. The server IDs above are the same in every set, so code that tells the demo servers apart by ID needs no change.
    nonisolated(unsafe) static var scenario: DemoScenario = .sample

    /// Invented definition-file problems for the demo banner ("정의 확인 필요 5개 · 빈 정의 파일 2개"). The folders are the real ones the board scans.
    /// `ops` is filmed, so its home folder is the literal `~` and never this Mac's account (Codex round 1, Medium).
    static var localIssues: [DefinitionIssue] { localIssues(scenario) }
    static func localIssues(_ scenario: DemoScenario) -> [DefinitionIssue] {
        let agents = scenario == .ops ? "~/Library/LaunchAgents" : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents").path
        // The same kinds in both sets; in `ops` the duplicated label is the Slack gateway's.
        let duplicate = scenario == .ops ? "ai.hermes.gateway" : "dev.example.sync"
        return [DefinitionIssue(kind: .invalidPlist, path: agents + "/dev.example.broken.plist"),
                DefinitionIssue(kind: .permissionDenied, path: "/Library/LaunchDaemons/dev.example.locked.plist"),
                DefinitionIssue(kind: .duplicateLabel, path: agents + "/\(duplicate).plist", serviceID: "gui/501/\(duplicate)"),
                DefinitionIssue(kind: .duplicateLabel, path: "/Library/LaunchAgents/\(duplicate).plist", serviceID: "gui/501/\(duplicate)"),
                DefinitionIssue(kind: .unreadableDefinition, path: agents + "/dev.example.halfwritten.plist"),
                DefinitionIssue(kind: .emptyDefinition, path: agents + "/dev.example.empty.plist"),
                DefinitionIssue(kind: .emptyDefinition, path: "/Library/LaunchAgents/dev.example.cleared.plist")]
    }

    static var localServices: [Service] { localServices(scenario) }
    static func localServices(_ scenario: DemoScenario) -> [Service] {
        switch scenario {
        case .sample: sampleServices
        case .ops: opsServices
        }
    }
    static var localProvenance: [String: ServiceProvenance] { localProvenance(scenario) }
    static func localProvenance(_ scenario: DemoScenario) -> [String: ServiceProvenance] {
        switch scenario {
        case .sample: sampleProvenance
        case .ops: opsProvenance
        }
    }

    private static let sampleServices: [Service] = [
        Service(label: "dev.example.atlas", domain: "gui/501", runtime: RuntimeEntry(pid: 1201, exit: 0), demoName: "Atlas API"),
        Service(label: "dev.example.sync", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 78), demoName: "Sync Worker"),
        // The same invented app registers three services, so the grouped board has an app to fold (D-0026).
        Service(label: "dev.example.sync.helper", domain: "gui/501", runtime: RuntimeEntry(pid: 1410, exit: 0), demoName: "Sync Helper"),
        Service(label: "dev.example.sync.updater", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 0), scheduled: true, demoName: "Sync Updater"),
        Service(label: "dev.example.render", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: -9), demoName: "Render Queue"),
        Service(label: "dev.example.backup", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 0), scheduled: true, demoName: "Daily Backup"),
        Service(label: "dev.example.database", domain: "gui/501", runtime: RuntimeEntry(pid: 1300, exit: 0), demoName: "Local Database"),
        Service(label: "dev.example.preview", domain: "gui/501", demoName: "Preview Server"),
        // Like Docker on a real Mac: the helper carries the app's name, the privileged network helper does not, and only the label prefix ties
        // them together (persona round 1, item 4 — rule 3b of D-0026/D-0028).
        Service(label: "io.exampledock.helper", domain: "gui/501", runtime: RuntimeEntry(pid: 1510, exit: 0), demoName: "Dock Helper"),
        Service(label: "io.exampledock.vmnetd", domain: "system", runtime: RuntimeEntry(pid: 1511, exit: 0), demoName: "Dock Network Helper"),
        Service(label: "dev.example.index", domain: "system", observed: false, demoName: "Index Agent")].map { service in
            var value = service
            value.origin = service.label == "dev.example.index" ? .macOS : service.label == "dev.example.preview" ? .unknown : .added
            value.provenance = sampleProvenance[service.label] ?? ServiceProvenance(kind: .unclassified, evidence: "정의 파일을 찾지 못했습니다. 실행 등록만 관측됐습니다.")
            if service.label == "dev.example.atlas" { value.tcpListeners = [TCPListener(address: "127.0.0.1", port: 8080), TCPListener(address: "[::1]", port: 8080)] }
            if service.label == "dev.example.database" { value.tcpListeners = [TCPListener(address: "127.0.0.1", port: 5432)] }
            return value
        }

    /// One of every source category, with invented apps, vendors and team IDs.
    private static let sampleProvenance: [String: ServiceProvenance] = [
        "dev.example.atlas": ServiceProvenance(kind: .launched, evidence: "실행 대상이 node 스크립트입니다."),
        "dev.example.sync": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio"),
        "dev.example.sync.helper": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio"),
        "dev.example.sync.updater": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio"),
        "dev.example.render": ServiceProvenance(kind: .launched, evidence: "실행 파일이 앱 번들 밖 사용자 경로(홈 폴더)에 있습니다."),
        "io.exampledock.helper": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Example Dock’ 앱 번들 안에 있습니다.", appName: "Example Dock"),
        "io.exampledock.vmnetd": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 /Library/PrivilegedHelperTools에 있고 서드파티 개발자 서명(팀 ID EXAMPLE003)입니다."),
        "dev.example.backup": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 Application Support의 ‘Example Backup’ 폴더에 있고 서드파티 개발자 서명(팀 ID EXAMPLE002)입니다.", appName: "Example Backup"),
        "dev.example.database": ServiceProvenance(kind: .launched, evidence: "실행 파일이 Homebrew 경로에 있습니다.", homebrew: true),
        "dev.example.index": ServiceProvenance(kind: .macOS, evidence: "정의 파일이 /System/Library/LaunchDaemons에 있습니다."),
    ]

    /// The demo video's Mac mini: model servers, a network test server, a Slack bot and its schedule, one failing service, and this app's
    /// own collector. Every name, number and host is invented; the labels are the kind real tools use.
    private static let opsServices: [Service] = [
        Service(label: "dev.omlx.server", domain: "gui/501", runtime: RuntimeEntry(pid: 1201, exit: 0), demoName: "oMLX Server"),
        Service(label: "homebrew.mxcl.iperf3", domain: "gui/501", runtime: RuntimeEntry(pid: 1250, exit: 0), demoName: "iperf3"),
        // One bot under one label prefix: both are ‘직접 띄움’ with no app name, so only the person's group folds them (rule 2), not 3 or 3b.
        Service(label: "ai.hermes.gateway", domain: "gui/501", runtime: RuntimeEntry(pid: 1320, exit: 0), demoName: "Hermes Gateway"),
        Service(label: "ai.hermes.cron", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 0), scheduled: true, demoName: "Hermes Cron"),
        Service(label: "dev.example.llama-server", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 1), demoName: "llama.cpp Server"),
        Service(label: "dev.launchboard.collector", domain: "gui/501", runtime: RuntimeEntry(pid: 1180, exit: 0), demoName: "Launch Board Collector"),
        Service(label: "io.exampledock.helper", domain: "gui/501", runtime: RuntimeEntry(pid: 1510, exit: 0), demoName: "Dock Helper"),
        Service(label: "io.exampledock.vmnetd", domain: "system", runtime: RuntimeEntry(pid: 1511, exit: 0), demoName: "Dock Network Helper"),
        Service(label: "dev.example.nightly-backup", domain: "gui/501", runtime: RuntimeEntry(pid: nil, exit: 0), scheduled: true, demoName: "Nightly Backup"),
        Service(label: "com.apple.example.index", domain: "system", observed: false, demoName: "Index Agent")].map { service in
            var value = service
            value.origin = service.label == "com.apple.example.index" ? .macOS : .added
            value.provenance = opsProvenance[service.label] ?? ServiceProvenance(kind: .unclassified, evidence: "정의 파일을 찾지 못했습니다. 실행 등록만 관측됐습니다.")
            if service.label == "dev.omlx.server" { value.tcpListeners = [TCPListener(address: "127.0.0.1", port: 8000), TCPListener(address: "[::1]", port: 8000)] }
            if service.label == "homebrew.mxcl.iperf3" { value.tcpListeners = [TCPListener(address: "0.0.0.0", port: 5201)] }
            // Running and checked, with no port open: ‘—’ rather than ‘미확인’ in the video.
            if ["ai.hermes.gateway", "dev.launchboard.collector", "io.exampledock.helper", "io.exampledock.vmnetd"].contains(service.label) { value.tcpListeners = [] }
            return value
        }

    private static let opsProvenance: [String: ServiceProvenance] = [
        "dev.omlx.server": ServiceProvenance(kind: .launched, evidence: "실행 대상이 python 스크립트입니다."),
        "homebrew.mxcl.iperf3": ServiceProvenance(kind: .launched, evidence: "Homebrew 서비스입니다(homebrew.mxcl. Label).", homebrew: true),
        "ai.hermes.gateway": ServiceProvenance(kind: .launched, evidence: "실행 파일이 앱 번들 밖 사용자 경로(홈 폴더)에 있습니다."),
        "ai.hermes.cron": ServiceProvenance(kind: .launched, evidence: "실행 파일이 앱 번들 밖 사용자 경로(홈 폴더)에 있습니다."),
        // The classifier marks a Homebrew-path executable as Homebrew too (`ServiceProvenance`), as the sample's database row does.
        "dev.example.llama-server": ServiceProvenance(kind: .launched, evidence: "실행 파일이 Homebrew 경로에 있습니다.", homebrew: true),
        "dev.launchboard.collector": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Launch Board’ 앱 번들 안에 있습니다.", appName: "Launch Board"),
        "io.exampledock.helper": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Example Dock’ 앱 번들 안에 있습니다.", appName: "Example Dock"),
        "io.exampledock.vmnetd": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 /Library/PrivilegedHelperTools에 있고 서드파티 개발자 서명(팀 ID EXAMPLE003)입니다."),
        "dev.example.nightly-backup": ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 Application Support의 ‘Example Backup’ 폴더에 있고 서드파티 개발자 서명(팀 ID EXAMPLE002)입니다.", appName: "Example Backup"),
        "com.apple.example.index": ServiceProvenance(kind: .macOS, evidence: "정의 파일이 /System/Library/LaunchDaemons에 있습니다."),
    ]

    /// The connected remote's name and host per data set: the Studio of `sample`, the Ultra of `ops`. The same pinned ID either way.
    private static var studioName: String { scenario == .ops ? "Ultra (데모)" : "Studio (데모)" }
    private static var studioHost: String { scenario == .ops ? "ultra.example.invalid" : "studio.example.invalid" }

    static func descriptors() -> [ServerDescriptor] {
        [ServerDescriptor(id: UUID(uuidString: "D3E0A000-0000-4000-8000-0000000000A2")!, name: studioName,
                          transport: .ssh(SSHTransportConfig(host: studioHost, user: "demo")), pinnedServerID: studioID),
         ServerDescriptor(id: UUID(uuidString: "D3E0A000-0000-4000-8000-0000000000A3")!, name: "Mini (데모)",
                          transport: .ssh(SSHTransportConfig(host: "mini.example.invalid", user: "demo", port: 2222)), pinnedServerID: miniID),
         ServerDescriptor(id: UUID(uuidString: "D3E0A000-0000-4000-8000-0000000000A4")!, name: "Lab (데모)",
                          transport: .ssh(SSHTransportConfig(host: "lab.example.invalid", user: "demo", remoteCommand: ["/opt/example/Launch Board.app/Contents/Helpers/launchboard", "bridge", "--example"])), pinnedServerID: nil)]
    }

    static func hello(_ id: ServerID, host: String, user: String = "demo", startedMinutesAgo: Double, now: Date = Date()) -> MonitorHello {
        MonitorHello(server: ServerIdentity(serverID: id, hostName: host, userName: user, uid: 501, domain: "gui/501", launchdSession: "Aqua", osVersion: "macOS 27.0 (데모)"),
                     collector: CollectorSessionInfo(sessionID: CollectorSessionID(UUID(uuidString: "D3E0A000-0000-4000-8000-0000000000C\(id == studioID ? "2" : id == miniID ? "3" : id == labID ? "4" : "1")")!),
                                                     startedAt: now.addingTimeInterval(-startedMinutesAgo * 60), version: CollectorAgent.version, pid: 4242, sampleIntervalSeconds: sampleInterval))
    }

    /// This Mac's collector as the demo describes it (up for about three days), so the server information has something to show.
    static func localHello(now: Date = Date()) -> MonitorHello {
        hello(localServerID, host: "this-mac.example.invalid", startedMinutesAgo: 3 * 24 * 60 + 190, now: now)
    }

    /// The system facts of the demo Mac: invented, so a demo never reads the real login window preferences or boot time.
    static func localSystem(now: Date = Date()) -> LocalSystemSnapshot {
        LocalSystemSnapshot(registration: "등록됨 · 허용됨", autoLogin: .enabled(user: "demo"), bootTime: now.addingTimeInterval(-9 * 86_400 - 5_400))
    }

    /// The user Lab's collector reports: `demo` in `ops` like every other demo account; the sample keeps `demo-admin`, which its trust sheet
    /// shows as a user mismatch.
    private static var labUser: String { scenario == .ops ? "demo" : "demo-admin" }

    /// Demo feed state per remote descriptor: Studio (Ultra in `ops`) is connected, Mini dropped four minutes ago, Lab awaits trust
    /// (and behaves like Studio once trusted in the demo).
    static func remoteState(for descriptor: ServerDescriptor, now: Date = Date()) -> (health: ServerHealth, hello: MonitorHello?, snapshot: MonitorSnapshot?, clock: FeedClock?) {
        switch descriptor.pinnedServerID {
        case studioID?:
            let hello = hello(studioID, host: studioHost, startedMinutesAgo: 95, now: now)
            let snapshot = snapshot(studioID, services: studioServices, observedAt: now.addingTimeInterval(-3), now: now)
            return (.ok, hello, snapshot, FeedClock(snapshot: snapshot, receivedAt: now))
        case miniID?:
            let hello = hello(miniID, host: "mini.example.invalid", startedMinutesAgo: 600, now: now)
            let snapshot = snapshot(miniID, services: miniServices, observedAt: now.addingTimeInterval(-240), now: now.addingTimeInterval(-240))
            // Received four minutes ago on this Mac's continuous clock, so its age keeps growing like a real dropped feed.
            let clock = FeedClock(snapshot: snapshot, received: ContinuousClock.now.advanced(by: .seconds(-240)), receivedAt: now.addingTimeInterval(-240))
            return (.unreachable("SSH 연결이 끊겼습니다. 마지막 관측을 표시합니다."), hello, snapshot, clock)
        case labID?:
            let hello = hello(labID, host: "lab.example.invalid", user: labUser, startedMinutesAgo: 30, now: now)
            let snapshot = snapshot(labID, services: Array(studioServices.prefix(2)), observedAt: now.addingTimeInterval(-1), now: now)
            return (.ok, hello, snapshot, FeedClock(snapshot: snapshot, receivedAt: now))
        default:
            let hello = hello(labID, host: "lab.example.invalid", user: labUser, startedMinutesAgo: 30, now: now)
            return (.needsTrust(hello, TrustCheck.concerns(hello, descriptor: descriptor, localServerID: localServerID, others: descriptors())), hello, nil, nil)
        }
    }

    /// Collector-style metrics for local demo rows.
    static func localSnapshot(now: Date = Date()) -> MonitorSnapshot {
        snapshot(localServerID, services: localServices.map { ServiceSnapshot(service: $0, metrics: nil) }, observedAt: now.addingTimeInterval(-2), now: now)
    }

    /// The group the connected remote's own collector reports (a server group), per data set.
    static var studioGroup: GroupRecord {
        GroupRecord(id: UUID(uuidString: "D3E0A000-0000-4000-8000-0000000000B1")!, name: scenario == .ops ? "모델 서빙" : "서비스 운영",
                    serviceIDs: scenario == .ops ? ["gui/501/dev.omlx.server", "gui/501/dev.example.llama-server"] : ["gui/501/dev.example.encoder", "gui/501/dev.example.atlas"])
    }

    private static var studioServices: [ServiceSnapshot] { scenario == .ops ? ultraServices : sampleStudioServices }
    private static var miniServices: [ServiceSnapshot] { scenario == .ops ? opsMiniServices : sampleMiniServices }

    private static let sampleStudioServices: [ServiceSnapshot] = [
        row("dev.example.encoder", .running, pid: 2201, provenance: ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 서드파티 개발자 서명(팀 ID EXAMPLE001)입니다.")),
        row("dev.example.atlas", .running, pid: 2240, provenance: ServiceProvenance(kind: .launched, evidence: "실행 대상이 python 스크립트입니다.")),
        row("dev.example.queue", .failed, exit: 1, provenance: ServiceProvenance(kind: .launched, evidence: "Homebrew 서비스입니다(homebrew.mxcl. Label).", homebrew: true)),
        row("dev.example.nightly", .scheduled, scheduled: true, provenance: ServiceProvenance(kind: .appInstalled, evidence: "앱이 등록한 정의입니다(SMAppService · BundleProgram).", appName: "Nightly Tools")),
        row("dev.example.cache", .running, pid: 2290, firstSample: true, origin: .macOS, provenance: ServiceProvenance(kind: .macOS, evidence: "Label이 com.apple.로 시작하고 실행 파일이 Apple 서명입니다.")),
        // The same invented app name as on this Mac: with "전체 서버" it is a parent per server, never one across servers (D-0026).
        row("dev.example.sync.agent", .running, pid: 2310, provenance: ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio")),
        row("dev.example.sync.relay", .running, pid: 2320, provenance: ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio"))]
    /// Mini runs an older collector: rows carry only the path-based origin, so they show as unclassified.
    private static let sampleMiniServices: [ServiceSnapshot] = [
        row("dev.example.atlas", .running, pid: 3101),
        row("dev.example.mirror", .running, pid: 3150),
        row("dev.example.cleanup", .waiting, origin: .unknown)]

    /// The `ops` Ultra: the same model servers as this Mac (llama.cpp healthy here), a database, a macOS service on its first sample, and two
    /// services of one invented app so the grouped board folds an app on a remote server.
    private static let ultraServices: [ServiceSnapshot] = [
        row("dev.omlx.server", .running, pid: 2201, listeners: [TCPListener(address: "*", port: 8000)], provenance: ServiceProvenance(kind: .launched, evidence: "실행 대상이 python 스크립트입니다.")),
        row("dev.example.llama-server", .running, pid: 2240, provenance: ServiceProvenance(kind: .launched, evidence: "실행 파일이 Homebrew 경로에 있습니다.", homebrew: true)),
        row("ai.hermes.gateway", .running, pid: 2260, provenance: ServiceProvenance(kind: .launched, evidence: "실행 파일이 앱 번들 밖 사용자 경로(홈 폴더)에 있습니다.")),
        row("homebrew.mxcl.postgresql", .running, pid: 2280, provenance: ServiceProvenance(kind: .launched, evidence: "Homebrew 서비스입니다(homebrew.mxcl. Label).", homebrew: true)),
        row("com.apple.example.cache", .running, pid: 2290, firstSample: true, origin: .macOS, provenance: ServiceProvenance(kind: .macOS, evidence: "Label이 com.apple.로 시작하고 실행 파일이 Apple 서명입니다.")),
        row("dev.example.davinci-server", .running, pid: 2310, provenance: ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Example Studio’ 앱 번들 안에 있습니다.", appName: "Example Studio")),
        row("dev.example.davinci-helper", .running, pid: 2320, provenance: ServiceProvenance(kind: .appInstalled, evidence: "실행 파일이 ‘Example Studio’ 앱 번들 안에 있습니다.", appName: "Example Studio"))]
    /// The `ops` Mini runs an older collector too (no provenance), like the sample's.
    private static let opsMiniServices: [ServiceSnapshot] = [
        row("homebrew.mxcl.iperf3", .running, pid: 3101, listeners: [TCPListener(address: "*", port: 5201)]),
        row("ai.hermes.gateway", .running, pid: 3150),
        row("dev.example.mirror", .waiting, origin: .unknown)]

    /// `listeners`: the row's open ports; nil keeps the sample's rule (an atlas row listens on 8080, nothing else does).
    private static func row(_ label: String, _ state: MonitorRunState, pid: Int? = nil, exit: Int = 0, scheduled: Bool = false, firstSample: Bool = false, origin: ServiceOrigin = .added,
                            listeners: [TCPListener]? = nil, provenance: ServiceProvenance? = nil) -> ServiceSnapshot {
        ServiceSnapshot(domain: "gui/501", label: label, state: state, observed: true, pid: pid, lastExitStatus: exit, scheduled: scheduled, hasDefinition: true,
                        metrics: pid.map { metrics(label: label, pid: Int32($0), firstSample: firstSample) },
                        tcpListeners: pid.map { _ in listeners ?? (label.contains("atlas") ? [TCPListener(address: "*", port: 8080)] : []) }, origin: origin, provenance: provenance)
    }

    static func metrics(label: String, pid: Int32, firstSample: Bool = false, at date: Date = Date()) -> ServiceMetrics {
        let seed = Double(abs(label.hashValueStable % 1000))
        let base = 1 + (seed.truncatingRemainder(dividingBy: 47))
        return ServiceMetrics(pid: pid, processStart: ProcessStartID(seconds: 1_700_000_000 + Int64(seed), microseconds: 0), sampledAt: date,
                              cpuPercent: firstSample ? nil : base * 1.3, cpuQuality: firstSample ? .first : .valid, intervalSeconds: firstSample ? nil : sampleInterval,
                              rssBytes: UInt64(40 + seed.truncatingRemainder(dividingBy: 400)) * 1_048_576,
                              cpuAverage1m: firstSample ? nil : base, cpuMax1m: firstSample ? nil : base * 2.1, cpuCoverage1mSeconds: firstSample ? 0 : 60)
    }

    private static func snapshot(_ id: ServerID, services: [ServiceSnapshot], observedAt: Date, now: Date) -> MonitorSnapshot {
        let filled = services.map { item -> ServiceSnapshot in
            guard id == localServerID, let pid = item.pid else { return item }
            return ServiceSnapshot(domain: item.domain, label: item.label, state: item.state, observed: item.observed, pid: pid, lastExitStatus: item.lastExitStatus,
                                   scheduled: item.scheduled, hasDefinition: item.hasDefinition, metrics: metrics(label: item.label, pid: Int32(pid)), tcpListeners: item.tcpListeners, origin: item.origin,
                                   provenance: item.provenance)
        }
        return MonitorSnapshot(serverID: id, collectorSessionID: CollectorSessionID(), sequence: 120, observedAt: observedAt, generatedAt: now,
                               collection: CollectionStatus(state: .ok, lastAttemptAt: observedAt, lastSuccessAt: observedAt, consecutiveFailures: 0, lastError: nil),
                               store: StoreStatus(available: true, lastError: nil, lastWriteAt: observedAt, rawRetentionSeconds: 86_400, aggregateRetentionSeconds: 604_800, maxRawRows: 2_000_000, maxAggregateRows: 500_000),
                               services: filled, definitionWarnings: 0, emptyDefinitions: 0)
    }

    /// History with deliberate holes: a sleep gap, a process restart (first sample after reset has no CPU) and, for the
    /// disconnected Mac, nothing after it dropped. Missing samples are absent or nil, never 0.
    static func history(serverID: ServerID, domain: String, label: String, since: Date, until: Date, now: Date = Date()) -> MetricHistory {
        let span = until.timeIntervalSince(since)
        let minute = span > 2 * 3600
        let step: TimeInterval = minute ? 60 : sampleInterval
        let seed = Double(abs(label.hashValueStable % 1000))
        let endOfData = serverID == miniID ? now.addingTimeInterval(-240) : until
        let sleepGap = (now.addingTimeInterval(-span * 0.55))...(now.addingTimeInterval(-span * 0.42))
        let restart = now.addingTimeInterval(-span * 0.2)
        var points: [MetricPoint] = []
        var time = since.addingTimeInterval(step)
        var index = 0
        while time <= endOfData {
            defer { time = time.addingTimeInterval(step); index += 1 }
            if sleepGap.contains(time) { continue }
            let afterRestart = abs(time.timeIntervalSince(restart)) < step / 2
            let wave = sin(Double(index) / (minute ? 30 : 18) + seed) * 0.5 + 0.5
            let cpu = afterRestart ? nil : (2 + (seed.truncatingRemainder(dividingBy: 30)) * wave + (index % 37 == 0 ? 25 : 0))
            let rss = UInt64((60 + seed.truncatingRemainder(dividingBy: 300)) * 1_048_576 + Double(index % 120) * 65_536)
            points.append(MetricPoint(start: time.addingTimeInterval(-step), end: time, cpuPercent: cpu, cpuMaxPercent: cpu.map { $0 * 1.4 },
                                      rssBytes: rss, rssMaxBytes: rss, samples: minute ? 6 : 1, validCPUSamples: cpu == nil ? 0 : (minute ? 6 : 1),
                                      pid: minute ? nil : (time < restart ? 900 : 901), quality: minute ? nil : (afterRestart ? .reset : .valid)))
        }
        return MetricHistory(serverID: serverID, domain: domain, label: label, resolution: minute ? .minute : .raw, since: since, until: until, points: points,
                             truncated: false, rawRetentionSeconds: 86_400, aggregateRetentionSeconds: 604_800)
    }
}

private extension String {
    /// Deterministic across launches, unlike `hashValue`, so demo charts look the same every run.
    var hashValueStable: Int { unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) } }
}
