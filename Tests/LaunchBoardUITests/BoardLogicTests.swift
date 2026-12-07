import XCTest
@testable import LaunchBoard
import LaunchBoardCore
import ServiceManagement

private final class BlockingProbeClient: MonitorClient, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var closes = 0
    var closeCount: Int { lock.lock(); defer { lock.unlock() }; return closes }
    func hello() throws -> MonitorHello {
        entered.signal()
        guard released.wait(timeout: .now() + 3) == .success else { throw MonitorClientError.timeout }
        throw MonitorClientError.transport("synthetic closed client")
    }
    func snapshot() throws -> MonitorSnapshot { throw MonitorClientError.transport("unexpected snapshot") }
    func history(_ query: HistoryQuery) throws -> MetricHistory { throw MonitorClientError.transport("unexpected history") }
    func close() { lock.lock(); closes += 1; lock.unlock(); released.signal() }
}

private final class ProbeResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ result: String) { lock.lock(); value = result; lock.unlock() }
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
}

/// UI logic extracted from views: sorting, chart gaps, favorites migration, trust checks, per-server health and copy.
/// Synthetic data only; no defaults domain other than a per-test suite, no network, no launchctl.
final class BoardLogicTests: XCTestCase {
    /// Persona round 1, item 1: changing the server scope keeps the category and the search so the same list can be compared across Macs.
    @MainActor
    func testServerSelectionKeepsTheFilterAndTheSearchAndDropsTheSelection() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let remote = try XCTUnwrap(model.remotes.first)
        model.filter = "앱이 설치함"
        model.query = "docker"
        model.selection = model.rows.first?.id
        model.selectServer(.server(BoardModel.localDescriptorID))
        XCTAssertEqual(model.scope, .server(BoardModel.localDescriptorID))
        XCTAssertEqual(model.filter, "앱이 설치함")
        XCTAssertEqual(model.query, "docker")
        XCTAssertNil(model.selection)
        XCTAssertNil(model.scopeReturnNotice, "nothing was reset, so nothing is announced")
        model.selection = model.rows.first?.id
        model.selectServer(.server(remote.id))
        XCTAssertEqual(model.filter, "앱이 설치함")
        XCTAssertEqual(model.query, "docker")
        XCTAssertNil(model.selection)
        model.selectServer(.all)
        XCTAssertEqual(model.filter, "앱이 설치함")
        XCTAssertEqual(model.query, "docker")
        for kept in ["group:previous", "전체 서비스", "주의 필요", "예약 작업", "즐겨찾기", "내 LaunchAgents", "시스템 도메인", "직접 띄움"] {
            model.filter = kept
            model.selectServer(.server(remote.id))
            XCTAssertEqual(model.filter, kept, "\(kept) means the same thing on every server")
            model.selectServer(.all)
            XCTAssertEqual(model.filter, kept)
        }
    }
    /// Review fix 2: whether a server-group filter still applies is read from the filter itself, not from the group feed, so a feed that is
    /// reloading (collector restart) does not send the person back to ‘내 서비스’ when they re-choose the group's own server.
    @MainActor
    func testReChoosingTheGroupsOwnServerKeepsTheFilterEvenWhileItsFeedIsReloading() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        guard case let .loaded(snapshot)? = model.remoteGroupFeeds[studio.id], let group = snapshot.groups.first else { return XCTFail("missing synthetic group") }
        model.selectServer(.server(studio.id))
        let filter = model.remoteGroupFilter(studio.id, group.id)
        model.filter = filter
        model.remoteGroupFeeds[studio.id] = .failed("수집기가 다시 시작되어 서버 그룹을 다시 확인합니다.")
        model.selectServer(.server(studio.id))
        XCTAssertEqual(model.filter, filter, "the group's own server keeps the filter while the feed is away")
        XCTAssertNil(model.scopeReturnNotice)
        model.selectServer(.server(BoardModel.localDescriptorID))
        XCTAssertEqual(model.filter, "내 서비스", "another server still returns it")
        XCTAssertNotNil(model.scopeReturnNotice)
    }

    /// Review fix 3: a remote that disappears from the list takes the scope to ‘전체 서버’ by the same rule as a chosen scope, so its server-group
    /// filter does not linger as "서버 그룹 미확인".
    @MainActor
    func testARemovedServersGroupFilterReturnsToMyServicesWithTheNotice() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        guard case let .loaded(snapshot)? = model.remoteGroupFeeds[studio.id], let group = snapshot.groups.first else { return XCTFail("missing synthetic group") }
        model.selectServer(.server(studio.id))
        model.filter = model.remoteGroupFilter(studio.id, group.id)
        model.selection = model.remoteRows(studio).first?.id
        XCTAssertTrue(model.removeServer(studio.descriptor))
        XCTAssertEqual(model.scope, .all)
        XCTAssertEqual(model.filter, "내 서비스")
        XCTAssertEqual(model.scopeReturnNotice, BoardModel.scopeReturnMessage)
        XCTAssertNil(model.selection, "the removed server's row cannot stay selected")
    }

    /// A server group belongs to one server: on any other scope it is replaced by ‘내 서비스’ and the board says so.
    @MainActor
    func testAServerGroupFilterReturnsToMyServicesOnAnotherScopeAndSaysSo() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        guard case let .loaded(snapshot)? = model.remoteGroupFeeds[studio.id], let group = snapshot.groups.first else { return XCTFail("missing synthetic group") }
        model.selectServer(.server(studio.id))
        model.filter = model.remoteGroupFilter(studio.id, group.id)
        model.query = "atlas"
        model.selectServer(.server(studio.id))
        XCTAssertTrue(model.filter.hasPrefix("server-group:"), "the group's own server keeps it")
        XCTAssertNil(model.scopeReturnNotice)
        model.selectServer(.server(BoardModel.localDescriptorID))
        XCTAssertEqual(model.filter, "내 서비스")
        XCTAssertEqual(model.query, "atlas", "only the filter had no meaning here; the search is kept")
        XCTAssertEqual(model.scopeReturnNotice, BoardModel.scopeReturnMessage)
        XCTAssertTrue(BoardModel.scopeReturnMessage.contains("‘내 서비스’로 돌아왔습니다"))
        model.filter = "전체 서비스"
        XCTAssertNil(model.scopeReturnNotice, "choosing a list clears the notice")
        model.selectServer(.server(studio.id))
        model.filter = model.remoteGroupFilter(studio.id, group.id)
        model.selectServer(.all)
        XCTAssertEqual(model.filter, "내 서비스", "‘전체 서버’ has no server group section either")
        XCTAssertNotNil(model.scopeReturnNotice)
        model.selectServer(.all)
        XCTAssertNil(model.scopeReturnNotice, "the next scope change that resets nothing clears it")
    }
    @MainActor
    func testRemoteGroupFilterAndStaleEditorDoNotChangeClientGroups() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let remote = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        guard case let .loaded(snapshot)? = model.remoteGroupFeeds[remote.id] else { return XCTFail("missing synthetic group") }
        let group = try XCTUnwrap(snapshot.groups.first)
        let clientGroups = model.collections
        model.selectServer(.server(remote.id))
        model.filter = model.remoteGroupFilter(remote.id, group.id)
        XCTAssertEqual(Set(model.visible.map(\.service.id)), Set(group.serviceIDs))
        model.editRemoteGroup(remote.id, .rename(id: group.id, name: "New"), expectedRevision: snapshot.revision)
        guard case let .loaded(updated)? = model.remoteGroupFeeds[remote.id] else { return XCTFail("missing edited group") }
        XCTAssertEqual(updated.groups.first?.name, "New")
        model.editRemoteGroup(remote.id, .delete(id: group.id), expectedRevision: snapshot.revision)
        XCTAssertEqual(model.collectionError?.contains("변경됐습니다"), true)
        XCTAssertEqual(model.collections, clientGroups)
    }
    struct Row: SortableBoardRow {
        var id: String
        var sortName = "", sortServer = "", sortOrigin = "", sortDomain = ""
        var sortStateRank = 0
        var sortPID: Double?
        var sortCPUInterval: Double?
        var sortCPUMean: Double?
        var sortRSS: Double?
    }

    func testNumericSortKeepsUnknownLastInBothDirectionsWithStableTies() {
        let rows = [Row(id: "a"), Row(id: "b", sortCPUMean: 5), Row(id: "c", sortCPUMean: 1), Row(id: "d", sortCPUMean: 5), Row(id: "e")]
        XCTAssertEqual(rows.sorted(using: BoardRowComparator<Row>(.cpuMean, order: .forward)).map(\.id), ["c", "b", "d", "a", "e"])
        XCTAssertEqual(rows.sorted(using: BoardRowComparator<Row>(.cpuMean, order: .reverse)).map(\.id), ["b", "d", "c", "a", "e"])
        // RSS and interval CPU columns follow the same rule.
        let rss = [Row(id: "x"), Row(id: "y", sortRSS: 10), Row(id: "z", sortRSS: 0)]
        XCTAssertEqual(rss.sorted(using: BoardRowComparator<Row>(.rss, order: .reverse)).map(\.id), ["y", "z", "x"])
        XCTAssertEqual(rss.sorted(using: BoardRowComparator<Row>(.rss, order: .forward)).map(\.id), ["z", "y", "x"])
    }

    func testTextSortReversesButTiesStayByID() {
        let rows = [Row(id: "2", sortName: "Beta"), Row(id: "1", sortName: "alpha"), Row(id: "3", sortName: "Beta")]
        XCTAssertEqual(rows.sorted(using: BoardRowComparator<Row>(.name)).map(\.id), ["1", "2", "3"])
        XCTAssertEqual(rows.sorted(using: BoardRowComparator<Row>(.name, order: .reverse)).map(\.id), ["2", "3", "1"])
    }

    func testChartSegmentsNeverJoinAcrossMissingValuesOrLongGaps() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let points = [0, 10, 20, 30, 40, 90, 100].map { ChartPoint(date: t0.addingTimeInterval(Double($0)), value: $0 == 30 ? nil : Double($0)) }
        let segments = ChartSegmenter.segments(points, maxGap: 25)
        XCTAssertEqual(segments.map { $0.points.map(\.value) }, [[0, 10, 20], [40], [90, 100]])
        XCTAssertEqual(ChartSegmenter.gaps(points, maxGap: 25), [t0.addingTimeInterval(20)...t0.addingTimeInterval(40), t0.addingTimeInterval(40)...t0.addingTimeInterval(90)])
        XCTAssertTrue(ChartSegmenter.segments([ChartPoint(date: t0, value: nil)], maxGap: 25).isEmpty)
    }

    func testHistorySeriesMarksLeadingTrailingAndInnerGapsWithoutZeroFill() {
        let since = Date(timeIntervalSince1970: 0), until = since.addingTimeInterval(600)
        func point(_ end: Double, _ cpu: Double?) -> MetricPoint {
            MetricPoint(start: since.addingTimeInterval(end - 10), end: since.addingTimeInterval(end), cpuPercent: cpu, cpuMaxPercent: cpu, rssBytes: 1_048_576, rssMaxBytes: 1_048_576,
                        samples: 1, validCPUSamples: cpu == nil ? 0 : 1, pid: 1, quality: cpu == nil ? .reset : .valid)
        }
        let history = MetricHistory(serverID: DemoData.studioID, domain: "gui/501", label: "x", resolution: .raw, since: since, until: until,
                                    points: [point(100, 10), point(110, 30), point(120, nil), point(130, 20), point(300, 40)], truncated: false,
                                    rawRetentionSeconds: 86_400, aggregateRetentionSeconds: 604_800)
        let series = HistorySeries(history, sampleInterval: 10)
        XCTAssertEqual(series.cpu.map { $0.points.count }, [2, 1, 1])
        XCTAssertEqual(series.gaps.first?.lowerBound, since)
        XCTAssertEqual(series.gaps.last?.upperBound, until)
        XCTAssertEqual(series.cpuAverage ?? -1, 25, accuracy: 0.001)   // (10+30+20+40)/4, the reset sample is skipped, not 0
        XCTAssertEqual(series.cpuMax, 40)
    }

    func testFavoritesMigrateOnceAndKeepLegacyBackup() {
        let local = ServerID(UUID())
        var store = FavoriteStore(legacy: ["gui/501/dev.example.a", "system/dev.example.b", "not-a-service-id"])
        XCTAssertTrue(store.contains(serviceID: "gui/501/dev.example.a", serverID: nil))
        XCTAssertEqual(store.migrate(localServerID: local), 2)
        XCTAssertEqual(store.migrate(localServerID: ServerID(UUID())), 0, "migration runs once")
        XCTAssertTrue(store.contains(serviceID: "gui/501/dev.example.a", serverID: local))
        XCTAssertTrue(store.contains(serviceID: "system/dev.example.b", serverID: local))
        XCTAssertFalse(store.contains(serviceID: "gui/501/dev.example.a", serverID: ServerID(UUID())), "another server's same label is a different service")
        XCTAssertEqual(store.legacy.count, 3, "legacy set is kept as a backup")
        store.toggle(serviceID: "gui/501/dev.example.a", serverID: local)
        XCTAssertFalse(store.contains(serviceID: "gui/501/dev.example.a", serverID: local))
    }

    func testFavoritesPersistWithoutRewritingLegacyAfterMigration() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }   // only this test's own suite
        defaults.set(["gui/501/dev.example.a"], forKey: FavoriteStore.legacyKey)
        var store = FavoriteStore(defaults: defaults)
        store.migrate(localServerID: DemoData.localServerID)
        store.toggle(serviceID: "gui/501/dev.example.z", serverID: DemoData.localServerID)
        store.save(to: defaults)
        XCTAssertEqual(defaults.stringArray(forKey: FavoriteStore.legacyKey), ["gui/501/dev.example.a"])
        let reloaded = FavoriteStore(defaults: defaults)
        XCTAssertEqual(reloaded.migratedTo, DemoData.localServerID)
        XCTAssertTrue(reloaded.contains(serviceID: "gui/501/dev.example.z", serverID: DemoData.localServerID))
        XCTAssertFalse(reloaded.contains(serviceID: "gui/501/dev.example.a", serverID: nil), "after migration legacy no longer answers for local rows")
    }

    func testTrustConcernsFlagMismatchesInsteadOfAccepting() {
        let descriptor = ServerDescriptor(name: "Lab", transport: .ssh(SSHTransportConfig(host: "lab.example.invalid", user: "demo")))
        let other = ServerDescriptor(name: "Old", transport: .ssh(SSHTransportConfig(host: "old.example.invalid")), pinnedServerID: DemoData.labID)
        let hello = DemoData.hello(DemoData.labID, host: "lab", user: "admin", startedMinutesAgo: 1)
        let concerns = TrustCheck.concerns(hello, descriptor: descriptor, localServerID: DemoData.labID, others: [descriptor, other])
        XCTAssertTrue(concerns.contains(.userMismatch(expected: "demo", actual: "admin")))
        XCTAssertTrue(concerns.contains(.sameAsLocal))
        XCTAssertTrue(concerns.contains(.duplicate("Old")))
        let clean = TrustCheck.concerns(DemoData.hello(DemoData.studioID, host: "s", startedMinutesAgo: 1), descriptor: descriptor, localServerID: nil, others: [])
        XCTAssertEqual(clean, [])
    }

    func testHealthIsPerServerAndUsesCollectorInterval() throws {
        let now = Date()
        let hello = DemoData.hello(DemoData.studioID, host: "s", startedMinutesAgo: 5, now: now)
        let fresh = try XCTUnwrap(DemoData.remoteState(for: DemoData.descriptors()[0], now: now).snapshot)
        let received = ContinuousClock.now
        let clock = FeedClock(snapshot: fresh, received: received, receivedAt: now)
        XCTAssertEqual(ServerHealth(snapshot: fresh, hello: hello, clock: clock, now: received), .ok)
        // No new response for 30 s: the same snapshot ages on this Mac's clock and becomes stale (3 s server age + 30 s > 3 × 10 s).
        if case .stale = ServerHealth(snapshot: fresh, hello: hello, clock: clock, now: received.advanced(by: .seconds(30))) {} else { XCTFail("frozen feed must go stale") }
        XCTAssertEqual(ServerHealth(error: MonitorClientError.identityMismatch(expected: DemoData.studioID, actual: DemoData.miniID)), .identityMismatch(expected: DemoData.studioID, actual: DemoData.miniID))
        XCTAssertFalse(ServerHealth.needsTrust(hello, []).showsRows, "an unconfirmed server never shows rows")
        XCTAssertTrue(ServerHealth.unreachable("x").showsRows, "a disconnected server keeps its last observation")
    }

    func testFreshnessIgnoresClockOffsetBetweenMacs() {
        // Server clock one hour ahead of this Mac; observation 2 s old by the server's own clock.
        let local = Date(timeIntervalSince1970: 1_000_000)
        let serverNow = local.addingTimeInterval(3600)
        let snapshot = MonitorSnapshot(serverID: DemoData.studioID, collectorSessionID: CollectorSessionID(), sequence: 1, observedAt: serverNow.addingTimeInterval(-2), generatedAt: serverNow,
                                       collection: CollectionStatus(state: .ok, lastAttemptAt: nil, lastSuccessAt: nil, consecutiveFailures: 0, lastError: nil),
                                       store: StoreStatus(available: true, lastError: nil, lastWriteAt: nil, rawRetentionSeconds: 1, aggregateRetentionSeconds: 1, maxRawRows: 1, maxAggregateRows: 1),
                                       services: [], definitionWarnings: 0, emptyDefinitions: 0)
        let received = ContinuousClock.now
        let clock = FeedClock(snapshot: snapshot, received: received, receivedAt: local)
        XCTAssertEqual(clock.age(received.advanced(by: .seconds(5))) ?? -1, 7, accuracy: 0.01)
        XCTAssertTrue(clock.isFresh(snapshot, sampleInterval: 10, now: received.advanced(by: .seconds(5))))
        XCTAssertEqual(clock.clockOffset, 3600, accuracy: 0.01)
        XCTAssertEqual(clock.serverNow(received.advanced(by: .seconds(10))), serverNow.addingTimeInterval(10), "history windows use the server's clock")
        XCTAssertEqual(clock.observedLocal(received, wallNow: local)?.timeIntervalSince(local) ?? 0, -2, accuracy: 0.01, "shown on this Mac's clock")
        // Crafted extremes stay bounded instead of trapping later conversions.
        XCTAssertEqual(FeedClock.clampSeconds(.infinity), 0)
        XCTAssertEqual(FeedClock.clampSeconds(1e300), 315_360_000)
        XCTAssertNil(MetricFormat.wholeSeconds(.nan))
        XCTAssertEqual(MetricFormat.wholeSeconds(1e300), 315_360_000)
        XCTAssertEqual(MetricFormat.percent(.infinity), 0)
        XCTAssertEqual(MetricFormat.memory(bytes: 1e300), "—")
        XCTAssertEqual(MetricFormat.cpu(.nan), "—")
    }

    func testDuplicateAndLocalIdentitiesCannotBeTrusted() {
        XCTAssertTrue(TrustConcern.sameAsLocal.blocksTrust)
        XCTAssertTrue(TrustConcern.duplicate("Old").blocksTrust)
        XCTAssertFalse(TrustConcern.userMismatch(expected: "a", actual: "b").blocksTrust)
        XCTAssertFalse(TrustConcern.notGUISession(nil).blocksTrust)
    }

    @MainActor
    func testPersistedDuplicatePinsAreNotPolledOrShownTwice() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        var descriptors = model.remotes.map(\.descriptor)
        // A second entry pinned to Studio's ID and a third pinned to this Mac's own ID, as if written to the file elsewhere.
        descriptors.append(ServerDescriptor(name: "Studio copy", transport: .ssh(SSHTransportConfig(host: "copy.example.invalid")), pinnedServerID: DemoData.studioID))
        descriptors.append(ServerDescriptor(name: "Self", transport: .ssh(SSHTransportConfig(host: "self.example.invalid")), pinnedServerID: DemoData.localServerID))
        model.saveServers(descriptors)
        let copy = try XCTUnwrap(model.remotes.first { $0.descriptor.name == "Studio copy" })
        let me = try XCTUnwrap(model.remotes.first { $0.descriptor.name == "Self" })
        XCTAssertNotNil(copy.conflict); XCTAssertNotNil(me.conflict)
        XCTAssertNil(model.remotes.first { $0.descriptor.name == "Studio (데모)" }?.conflict, "the first entry keeps working")
        let ids = model.rows.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "row IDs stay unique")
        // Trusting Lab with Studio's identity is refused.
        let lab = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == nil })
        XCTAssertFalse(model.trust(lab.id, hello: DemoData.hello(DemoData.studioID, host: "lab", startedMinutesAgo: 1)))
        XCTAssertNil(model.remote(lab.id)?.descriptor.pinnedServerID)
    }

    func testLocalFavoritesFollowANewLocalServerID() {
        let old = ServerID(UUID()), new = ServerID(UUID()), other = ServerID(UUID())
        var store = FavoriteStore(legacy: ["gui/501/a"])
        store.migrate(localServerID: old)
        store.toggle(serviceID: "gui/501/b", serverID: other)
        XCTAssertEqual(store.remap(from: old, to: new), 1)
        XCTAssertTrue(store.contains(serviceID: "gui/501/a", serverID: new))
        XCTAssertTrue(store.contains(serviceID: "gui/501/b", serverID: other), "other servers are untouched")
        XCTAssertEqual(store.migratedTo, new)
    }

    func testSyntheticCollectorHydrationReadsNoDefinitionFolders() {
        let snapshot = DemoData.localSnapshot()
        let hydrated = BoardModel.hydrate(snapshot, home: nil, uid: 501)
        XCTAssertEqual(hydrated.services.count, snapshot.services.count)
        XCTAssertTrue(hydrated.services.allSatisfy { $0.path == nil && $0.logs.isEmpty })
        XCTAssertTrue(hydrated.issues.isEmpty)
    }

    func testServerDraftValidatesAndDropsPinWhenTargetChanges() {
        var draft = ServerDraft()
        draft.name = "Studio"; draft.host = "-oProxyCommand=x"
        if case .success = draft.descriptor(updating: nil) { XCTFail("option-like host must be rejected") }
        draft.host = "studio.example.invalid"; draft.port = "70000"
        if case .success = draft.descriptor(updating: nil) { XCTFail("port out of range") }
        draft.port = "2222"; draft.automaticTool = false; draft.remoteCLIPath = "relative/launchboard"
        if case .success = draft.descriptor(updating: nil) { XCTFail("relative CLI path") }
        draft.remoteCLIPath = "/opt/launchboard"
        guard case let .success(created) = draft.descriptor(updating: nil), case let .ssh(config) = created.transport else { return XCTFail("valid draft") }
        XCTAssertEqual(config.remoteCommand, ["/opt/launchboard", "bridge"])
        XCTAssertNil(config.identityFile, "the UI never stores credential paths")
        let pinned = created.pinned(to: DemoData.hello(DemoData.studioID, host: "s", startedMinutesAgo: 1))
        draft.name = "Studio 2"
        guard case let .success(renamed) = draft.descriptor(updating: pinned) else { return XCTFail() }
        XCTAssertEqual(renamed.pinnedServerID, DemoData.studioID, "renaming keeps the pin")
        draft.host = "other.example.invalid"
        guard case let .success(moved) = draft.descriptor(updating: pinned) else { return XCTFail() }
        XCTAssertNil(moved.pinnedServerID, "a new target must be trusted again")
        XCTAssertNil(moved.pinnedUserName)
    }

    func testServerDraftKeepsLegacyDefaultAndCustomArgumentsAndCredentialReference() {
        let legacy = ServerDescriptor(name: "Legacy", transport: .ssh(SSHTransportConfig(host: "legacy.invalid")), pinnedServerID: DemoData.studioID)
        var defaultDraft = ServerDraft(legacy)
        XCTAssertTrue(defaultDraft.automaticTool)
        XCTAssertEqual(defaultDraft.remoteCLIPath, "")
        defaultDraft.name = "Renamed"
        guard case let .success(renamed) = defaultDraft.descriptor(updating: legacy), case let .ssh(defaultConfig) = renamed.transport else { return XCTFail() }
        XCTAssertEqual(defaultConfig.remoteCommand, CollectorPaths.defaultRemoteCommand)
        XCTAssertEqual(renamed.pinnedServerID, legacy.pinnedServerID)

        let command = ["/opt/custom launchboard ", "bridge", "--fixture", "literal ' arg"]
        let custom = ServerDescriptor(name: "Custom", transport: .ssh(SSHTransportConfig(host: "custom.invalid", user: "test", identityFile: "/tmp/synthetic-key", remoteCommand: command)), pinnedServerID: DemoData.miniID)
        var customDraft = ServerDraft(custom)
        XCTAssertFalse(customDraft.automaticTool)
        XCTAssertEqual(customDraft.remoteCLIPath, command[0])
        customDraft.name = "Custom renamed"
        guard case let .success(edited) = customDraft.descriptor(updating: custom), case let .ssh(config) = edited.transport else { return XCTFail() }
        XCTAssertEqual(config.remoteCommand, command)
        XCTAssertEqual(config.identityFile, "/tmp/synthetic-key")
        XCTAssertEqual(edited.pinnedServerID, custom.pinnedServerID)
        XCTAssertEqual(config, try? JSONDecoder().decode(SSHTransportConfig.self, from: JSONEncoder().encode(config)))
        XCTAssertTrue((try? config.sshArguments().last)?.contains(SSHTransportConfig.shellQuote(command[3])) == true)
    }

    func testCancelledConnectionCheckDoesNotOpenTransport() {
        let probe = ConnectionProbe(clientFactory: { _ in XCTFail("cancelled probe opened transport"); throw MonitorClientError.timeout })
        probe.cancel()
        let descriptor = ServerDescriptor(name: "Synthetic", transport: .ssh(SSHTransportConfig(host: "never-connect.invalid")))
        XCTAssertEqual(probe.run(descriptor), "취소됨")
    }

    func testFirstLoginItemRegistrationAllowsNotFoundOnlyWithBundledService() throws {
        XCTAssertTrue(LoginItemStatus(.notFound).canRegister)
        XCTAssertTrue(LoginItemStatus(.notRegistered).canRegister)
        XCTAssertFalse(LoginItemStatus(.enabled).canRegister)
        XCTAssertFalse(LoginItemStatus(.requiresApproval).canRegister)
        XCTAssertTrue(LoginItemStatus(.notFound).explanation.contains("처음 등록하기 전"))

        let app = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-login-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        let contents = app.appendingPathComponent("Contents")
        let executable = contents.appendingPathComponent("MacOS/LaunchBoard")
        let agent = contents.appendingPathComponent("Library/LaunchAgents/" + CollectorAgent.plistName)
        let helper = contents.appendingPathComponent("Helpers/launchboard-collector")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        func writePlist(_ values: [String: Any], to url: URL) throws {
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: url)
        }
        try writePlist(["CFBundleIdentifier": "dev.launchboard.app", "CFBundleExecutable": "LaunchBoard", "CFBundlePackageType": "APPL"], to: contents.appendingPathComponent("Info.plist"))
        try Data("synthetic".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        XCTAssertNil(LoginItemKind.app.registrationIssue(in: app))
        XCTAssertNotNil(LoginItemKind.collector.registrationIssue(in: app), "missing collector must not offer registration")
        try writePlist(["Label": CollectorAgent.label, "BundleProgram": "Contents/Helpers/launchboard-collector"], to: agent)
        try Data("synthetic".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        XCTAssertNil(LoginItemKind.collector.registrationIssue(in: app))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: helper.path)
        XCTAssertNotNil(LoginItemKind.collector.registrationIssue(in: app), "non-executable helper must not offer registration")
    }

    func testInFlightConnectionCheckClosesBlockedHelloAndDropsEditedResult() {
        let client = BlockingProbeClient()
        let probe = ConnectionProbe(clientFactory: { _ in client })
        let descriptor = ServerDescriptor(name: "Synthetic", transport: .ssh(SSHTransportConfig(host: "never-connect.invalid")))
        var gate = ConnectionCheckGate()
        let oldRevision = gate.revision
        let result = ProbeResultBox()
        let finished = expectation(description: "blocked hello unwinds after close")
        DispatchQueue.global().async { result.set(probe.run(descriptor)); finished.fulfill() }
        XCTAssertEqual(client.entered.wait(timeout: .now() + 2), .success)
        gate.invalidate() // form edit invalidates the already-running check
        probe.cancel()
        wait(for: [finished], timeout: 3)
        XCTAssertGreaterThanOrEqual(client.closeCount, 1)
        XCTAssertEqual(result.get(), "취소됨")
        XCTAssertFalse(gate.accepts(oldRevision, cancelled: false), "the edited form must not publish the old completion")
        XCTAssertFalse(gate.accepts(gate.revision, cancelled: true), "a cancelled task must not publish")
    }

    func testConnectionCheckCancellationWhileFactoryOpensClosesReturnedClient() {
        let client = BlockingProbeClient()
        let enteredFactory = DispatchSemaphore(value: 0)
        let finishFactory = DispatchSemaphore(value: 0)
        let probe = ConnectionProbe(clientFactory: { _ in
            enteredFactory.signal()
            guard finishFactory.wait(timeout: .now() + 3) == .success else { throw MonitorClientError.timeout }
            return client
        })
        let descriptor = ServerDescriptor(name: "Synthetic", transport: .ssh(SSHTransportConfig(host: "never-connect.invalid")))
        let result = ProbeResultBox()
        let finished = expectation(description: "factory return is closed after cancellation")
        DispatchQueue.global().async { result.set(probe.run(descriptor)); finished.fulfill() }
        XCTAssertEqual(enteredFactory.wait(timeout: .now() + 2), .success)
        probe.cancel()
        finishFactory.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(result.get(), "취소됨")
        XCTAssertGreaterThanOrEqual(client.closeCount, 1)
    }

    func testConnectionCheckRejectsResultsAfterDraftOrSelectionChanges() {
        var gate = ConnectionCheckGate()
        let first = gate.revision
        XCTAssertTrue(gate.accepts(first, cancelled: false))
        gate.invalidate() // draft edit
        XCTAssertFalse(gate.accepts(first, cancelled: false))
        let second = gate.revision
        gate.invalidate() // different selected server
        XCTAssertFalse(gate.accepts(second, cancelled: false))
        XCTAssertFalse(gate.accepts(gate.revision, cancelled: true))
    }

    func testQuitAndModeCopyStayTruthful() {
        XCTAssertTrue(LifecycleText(mode: .collector).quitTitle.contains("수집기는 계속"))
        XCTAssertTrue(LifecycleText(mode: .localOnly).quitTitle.contains("관측도 중지"))
        XCTAssertTrue(LifecycleText(mode: nil).quitTitle.contains("관측도 중지"), "while unknown, do not promise that collection continues")
        XCTAssertTrue(LifecycleText(mode: .localOnly).modeExplanation.contains("구간 CPU로 표시하지 않습니다"))
    }

    func testMemoryFormatUsesBinaryUnitsAndNeverZeroForLargeValues() {
        XCTAssertEqual(MetricFormat.memory(bytes: 353_370_112), "337.0 MB")
        XCTAssertEqual(MetricFormat.memory(bytes: 3 * 1_073_741_824), "3.00 GB")
        XCTAssertEqual(MetricFormat.memory(bytes: nil), "—")
        XCTAssertEqual(MetricFormat.cpu(nil), "—")
    }

    func testBackoffIsBoundedAndGrows() {
        XCTAssertEqual(Backoff.delay(failures: 0), 0)
        XCTAssertEqual(Backoff.delay(failures: 1), 10)
        XCTAssertEqual(Backoff.delay(failures: 3), 40)
        XCTAssertEqual(Backoff.delay(failures: 50), 120)
    }

    func testDemoHasTwoRemoteMacsAndHistoryWithHoles() {
        let now = Date()
        let remotes = DemoData.descriptors()
        XCTAssertGreaterThanOrEqual(remotes.filter { $0.pinnedServerID != nil }.count, 2)
        let history = DemoData.history(serverID: DemoData.studioID, domain: "gui/501", label: "dev.example.encoder", since: now.addingTimeInterval(-3600), until: now, now: now)
        XCTAssertTrue(history.points.contains { $0.cpuPercent == nil }, "restart sample has no CPU")
        let ends = history.points.map(\.end)
        XCTAssertTrue(zip(ends, ends.dropFirst()).contains { $1.timeIntervalSince($0) > 60 }, "sleep gap is absent, not zero")
        XCTAssertFalse(history.points.contains { $0.cpuPercent == 0 })
        let mini = DemoData.history(serverID: DemoData.miniID, domain: "gui/501", label: "dev.example.atlas", since: now.addingTimeInterval(-900), until: now, now: now)
        XCTAssertLessThan(mini.points.last?.end ?? now, now.addingTimeInterval(-200), "a disconnected Mac has no data after it dropped")
    }

    @MainActor
    func testRemoteRowsAreReadOnlyBeforeAnyPolicyRead() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        let remote = try XCTUnwrap(model.rows.first { !$0.server.isLocal })
        XCTAssertTrue(model.controlBlockReason(remote)?.contains("읽기 전용") == true)
        XCTAssertFalse(ServiceCommand.enabled(.restart, remote, model: model))
        XCTAssertNil(remote.service.path)
        // Regression: Optional<UInt64>.map(Double.init) picks Double(bitPattern:) and turned 337 MB into ~0.
        let measured = try XCTUnwrap(model.rows.first { $0.metrics?.rssBytes != nil })
        XCTAssertEqual(measured.sortRSS, Double(try XCTUnwrap(measured.metrics?.rssBytes)))
        XCTAssertGreaterThan(measured.sortRSS ?? 0, 1_000_000)
        // Same domain/label on two Macs are different rows.
        let ids = model.rows.filter { $0.service.label == "dev.example.atlas" }.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertGreaterThanOrEqual(ids.count, 2)
        // Unconfirmed servers contribute no rows.
        XCTAssertFalse(model.rows.contains { $0.server.serverID == DemoData.labID })
    }
}
