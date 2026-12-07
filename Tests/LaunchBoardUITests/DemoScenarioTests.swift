import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// The demo's two invented data sets (`DemoScenario`). `sample` is what every other test and the QA scripts read, so its labels and evidence
/// are pinned here as they were before `ops` existed; `ops` is the demo video's set. Synthetic data only.
@MainActor
final class DemoScenarioTests: XCTestCase {
    let byName = [BoardRowComparator<BoardRow>(.name)]

    override func tearDown() {
        DemoData.scenario = .sample
        super.tearDown()
    }

    func makeModel(_ scenario: DemoScenario) throws -> (BoardModel, cleanup: () -> Void) {
        DemoData.scenario = scenario
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "boardGrouping")
        let model = BoardModel(preferences: defaults, demo: true)
        model.pollsRemotes = false
        model.tick()
        model.filter = "전체 서비스"
        return (model, { defaults.removePersistentDomain(forName: suite) })
    }

    // MARK: sample — unchanged

    func testTheSampleSetIsTheDefaultAndKeepsItsLabelsAndEvidence() {
        XCTAssertEqual(DemoData.scenario, .sample)
        XCTAssertEqual(DemoData.localServices.map(\.label), ["dev.example.atlas", "dev.example.sync", "dev.example.sync.helper", "dev.example.sync.updater", "dev.example.render",
                                                             "dev.example.backup", "dev.example.database", "dev.example.preview", "io.exampledock.helper", "io.exampledock.vmnetd",
                                                             "dev.example.index"])
        XCTAssertEqual(Set(DemoData.localProvenance.keys), ["dev.example.atlas", "dev.example.sync", "dev.example.sync.helper", "dev.example.sync.updater", "dev.example.render",
                                                            "io.exampledock.helper", "io.exampledock.vmnetd", "dev.example.backup", "dev.example.database", "dev.example.index"])
        XCTAssertEqual(DemoData.localServices(.sample), DemoData.localServices)
        XCTAssertEqual(DemoData.descriptors().map(\.name), ["Studio (데모)", "Mini (데모)", "Lab (데모)"])
        XCTAssertEqual(DemoData.localIssues.filter { $0.kind == .duplicateLabel }.compactMap(\.serviceID), ["gui/501/dev.example.sync", "gui/501/dev.example.sync"])
        let now = Date()
        let descriptors = DemoData.descriptors()
        XCTAssertEqual(DemoData.remoteState(for: descriptors[0], now: now).snapshot?.services.map(\.label),
                       ["dev.example.encoder", "dev.example.atlas", "dev.example.queue", "dev.example.nightly", "dev.example.cache", "dev.example.sync.agent", "dev.example.sync.relay"])
        XCTAssertEqual(DemoData.remoteState(for: descriptors[1], now: now).snapshot?.services.map(\.label), ["dev.example.atlas", "dev.example.mirror", "dev.example.cleanup"])
        XCTAssertEqual(DemoData.studioGroup.serviceIDs, ["gui/501/dev.example.encoder", "gui/501/dev.example.atlas"])
        if case .needsTrust(let hello, _) = DemoData.remoteState(for: descriptors[2], now: now).health { XCTAssertEqual(hello.server.userName, "demo-admin") } else { XCTFail("Lab awaits trust") }
        XCTAssertTrue(DemoData.localIssues.allSatisfy { !$0.path.hasPrefix("~") }, "the sample keeps the real folders the board scans")
        XCTAssertNil(DemoData.localServices.first { $0.label == "io.exampledock.helper" }?.tcpListeners)
        let seed = ServiceCollections.demoSeed(for: .sample)
        XCTAssertEqual(seed.mine, ["local|gui/501/dev.example.atlas", "local|gui/501/dev.example.database", "local|gui/501/dev.example.backup"])
        XCTAssertEqual(seed.groups.map(\.name), ["개발 환경", "백그라운드 작업"])
    }

    func testTheSampleBoardStartsWithTheSampleSeed() throws {
        let (model, cleanup) = try makeModel(.sample)
        defer { cleanup() }
        XCTAssertEqual(model.demoCollections.groups.map(\.name), ["개발 환경", "백그라운드 작업"])
        XCTAssertEqual(model.remotes.map(\.descriptor.name), ["Studio (데모)", "Mini (데모)", "Lab (데모)"])
    }

    func testDemoSetIsReadOnlyWithDemo() {
        XCTAssertEqual(UITestOptions.demoSet(in: ["LaunchBoard", "--demo", "--demo-set", "ops"]), .ops)
        XCTAssertEqual(UITestOptions.demoSet(in: ["LaunchBoard", "--demo-set", "sample", "--demo"]), .sample)
        XCTAssertNil(UITestOptions.demoSet(in: ["LaunchBoard", "--demo-set", "ops"]), "without --demo the option is ignored")
        XCTAssertNil(UITestOptions.demoSet(in: ["LaunchBoard", "--demo", "--demo-set", "Ops"]), "an unknown value is ignored")
        XCTAssertNil(UITestOptions.demoSet(in: ["LaunchBoard", "--demo", "--demo-set"]), "a missing value is ignored")
        XCTAssertNil(UITestOptions.demoSet(in: ["LaunchBoard", "--demo"]))
        // The test process itself is not launched with `--demo`.
        XCTAssertNil(UITestOptions.demoSet)
    }

    // MARK: ops

    func testTheOpsSetHasTheVideosServices() {
        let services = DemoData.localServices(.ops)
        XCTAssertEqual(services.map(\.label), ["dev.omlx.server", "homebrew.mxcl.iperf3", "ai.hermes.gateway", "ai.hermes.cron", "dev.example.llama-server",
                                               "dev.launchboard.collector", "io.exampledock.helper", "io.exampledock.vmnetd", "dev.example.nightly-backup", "com.apple.example.index"])
        XCTAssertEqual(Set(DemoData.localProvenance(.ops).keys), Set(services.map(\.label)), "every ops row has its evidence")
        let ports = Dictionary(uniqueKeysWithValues: services.compactMap { service in service.tcpListeners.map { (service.label, $0.map(\.port)) } })
        XCTAssertEqual(ports, ["dev.omlx.server": [8000, 8000], "homebrew.mxcl.iperf3": [5201],
                               "ai.hermes.gateway": [], "dev.launchboard.collector": [], "io.exampledock.helper": [], "io.exampledock.vmnetd": []],
                       "only oMLX and iperf3 listen; the other running rows are checked with no port (‘—’), not unknown")
        XCTAssertEqual(services.filter { $0.state == .failed }.map(\.label), ["dev.example.llama-server"])
        let state = Dictionary(uniqueKeysWithValues: services.map { ($0.label, $0.state) })
        XCTAssertEqual(state["ai.hermes.cron"], .scheduled)
        XCTAssertEqual(state["dev.example.nightly-backup"], .scheduled)
        XCTAssertEqual(state["com.apple.example.index"], .unknown)
        let provenance = DemoData.localProvenance(.ops)
        XCTAssertEqual(provenance["dev.launchboard.collector"]?.appName, "Launch Board")
        XCTAssertEqual(provenance["homebrew.mxcl.iperf3"]?.homebrew, true)
        XCTAssertEqual(provenance["ai.hermes.gateway"]?.kind, .launched)
        XCTAssertEqual(DemoData.localIssues(.ops).filter { $0.kind == .duplicateLabel }.compactMap(\.serviceID), ["gui/501/ai.hermes.gateway", "gui/501/ai.hermes.gateway"])
        XCTAssertEqual(DemoData.localIssues(.ops).map(\.kind), DemoData.localIssues(.sample).map(\.kind), "the same kinds of definition problems")
        XCTAssertFalse(DemoData.localIssues(.ops).contains { $0.path.contains("/Users/") || $0.path.contains(NSHomeDirectory()) }, "no real home folder in the filmed set")
        XCTAssertTrue(DemoData.localIssues(.ops).contains { $0.path.hasPrefix("~/Library/LaunchAgents/") })
    }

    func testTheOpsSeedHasFiveOwnServicesAndTwoGroups() {
        let seed = ServiceCollections.demoSeed(for: .ops)
        XCTAssertEqual(seed.mine.count, 5)
        XCTAssertEqual(seed.mine, Set(["dev.omlx.server", "ai.hermes.gateway", "ai.hermes.cron", "homebrew.mxcl.iperf3", "dev.example.llama-server"].map { "local|gui/501/" + $0 }))
        XCTAssertEqual(seed.groups.map(\.name), ["LLM 서빙", "Slack 자동화"])
        XCTAssertEqual(seed.groups[0].members, ["local|gui/501/dev.omlx.server", "local|gui/501/dev.example.llama-server"])
        XCTAssertEqual(seed.groups[1].members, ["local|gui/501/ai.hermes.gateway", "local|gui/501/ai.hermes.cron"])
    }

    func testTheOpsRemotesAreUltraMiniAndLab() throws {
        DemoData.scenario = .ops
        let descriptors = DemoData.descriptors()
        XCTAssertEqual(descriptors.map(\.name), ["Ultra (데모)", "Mini (데모)", "Lab (데모)"])
        XCTAssertEqual(descriptors.map(\.pinnedServerID), [DemoData.studioID, DemoData.miniID, nil], "the same IDs as the sample set")
        for descriptor in descriptors {
            guard case .ssh(let ssh) = descriptor.transport else { return XCTFail("demo remotes use ssh") }
            XCTAssertTrue(ssh.host.hasSuffix(".example.invalid"))
        }
        let now = Date()
        let ultra = try XCTUnwrap(DemoData.remoteState(for: descriptors[0], now: now).snapshot?.services)
        XCTAssertEqual(ultra.map(\.label), ["dev.omlx.server", "dev.example.llama-server", "ai.hermes.gateway", "homebrew.mxcl.postgresql", "com.apple.example.cache",
                                            "dev.example.davinci-server", "dev.example.davinci-helper"])
        XCTAssertEqual(ultra.first { $0.label == "dev.example.llama-server" }?.state, .running, "healthy on Ultra, unlike this Mac")
        XCTAssertEqual(DemoData.remoteState(for: descriptors[1], now: now).snapshot?.services.map(\.label), ["homebrew.mxcl.iperf3", "ai.hermes.gateway", "dev.example.mirror"])
        if case .unreachable = DemoData.remoteState(for: descriptors[1], now: now).health {} else { XCTFail("Mini is the dropped server") }
        if case .needsTrust(let hello, _) = DemoData.remoteState(for: descriptors[2], now: now).health { XCTAssertEqual(hello.server.userName, "demo") } else { XCTFail("Lab awaits trust") }
        XCTAssertEqual(DemoData.remoteState(for: ServerDescriptor(name: "Lab", transport: .ssh(SSHTransportConfig(host: "lab.example.invalid", user: "demo")), pinnedServerID: DemoData.labID), now: now)
                        .hello?.server.userName, "demo", "trusted Lab too")
        XCTAssertEqual(DemoData.studioGroup.serviceIDs, ["gui/501/dev.omlx.server", "gui/501/dev.example.llama-server"])
    }

    /// How the grouped board folds the ops set: the two Hermes rows only through the person's group (they are ‘직접 띄움’ without an app name, so
    /// neither rule 3 nor 3b applies), the Dock pair by prefix (3b), and the two DaVinci rows of Ultra as one app on that server (3).
    func testTheOpsBoardFoldsHermesByGroupDockByPrefixAndDaVinciByApp() throws {
        let (model, cleanup) = try makeModel(.ops)
        defer { cleanup() }
        XCTAssertEqual(model.demoCollections.groups.map(\.name), ["LLM 서빙", "Slack 자동화"])
        let nodes = model.displayedNodes(sortOrder: byName)
        let labels = Dictionary(uniqueKeysWithValues: model.rows.map { ($0.id, $0.service.label) })
        func parent(_ title: String, server: String) throws -> BoardNode.Parent {
            try XCTUnwrap(nodes.compactMap(\.parent).first { $0.title == title && $0.server.name.hasPrefix(server) }, "\(title) on \(server)")
        }
        let slack = try parent("Slack 자동화", server: "이 Mac")
        XCTAssertFalse(slack.isApp)
        XCTAssertEqual(Set(slack.rowIDs.compactMap { labels[$0] }), ["ai.hermes.gateway", "ai.hermes.cron"])
        let llm = try parent("LLM 서빙", server: "이 Mac")
        XCTAssertEqual(Set(llm.rowIDs.compactMap { labels[$0] }), ["dev.omlx.server", "dev.example.llama-server"])
        let dock = try parent("Example Dock", server: "이 Mac")
        XCTAssertEqual(dock.adoptedPrefixes, ["io.exampledock"])
        XCTAssertEqual(dock.rowIDs.count, 2)
        let davinci = try parent("Example Studio", server: "Ultra")
        XCTAssertTrue(davinci.isApp)
        XCTAssertEqual(Set(davinci.rowIDs.compactMap { labels[$0] }), ["dev.example.davinci-server", "dev.example.davinci-helper"])
        // Without the person's group the two Hermes rows stay apart: nothing about their origin ties them.
        let ungrouped = ServiceGrouping.plan(model.localRows.map(\.groupingMember), groups: [])
        XCTAssertFalse(ungrouped.parents.contains { parent in parent.memberIDs.contains { labels[$0]?.hasPrefix("ai.hermes.") == true } })
        XCTAssertNil(nodes.compactMap(\.parent).first { $0.title == "Launch Board" }, "the collector is the app's only row here, so it stays alone")
    }

    func testTheOpsBoardHasOneFailingLocalRow() throws {
        let (model, cleanup) = try makeModel(.ops)
        defer { cleanup() }
        XCTAssertEqual(model.localRows.filter { $0.service.state == .failed }.map(\.service.label), ["dev.example.llama-server"])
        XCTAssertEqual(model.remotes.map(\.descriptor.name), ["Ultra (데모)", "Mini (데모)", "Lab (데모)"])
    }
}
