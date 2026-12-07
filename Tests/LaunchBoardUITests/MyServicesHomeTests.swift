import XCTest
import SwiftUI
@testable import LaunchBoard
import LaunchBoardCore

/// D-0024 on the board's side: it opens on "내 서비스", an empty list offers the other categories, rows can be marked one by one or many at
/// once, the sidebar and inspector have shortcuts, a selected server has an inspector, and the conversation is a tab of the inspector.
/// Synthetic data only: the demo board, a per-test defaults suite and a scripted chat model. Nothing reads or writes this Mac's settings.
@MainActor
final class MyServicesHomeTests: XCTestCase {
    func makeModel(emptyMine: Bool = false) throws -> (BoardModel, cleanup: () -> Void) {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        if emptyMine { model.demoCollections = ServiceCollections() }
        return (model, { defaults.removePersistentDomain(forName: suite) })
    }

    func makeUI(chat: ChatController? = nil) throws -> (BoardUIState, defaults: UserDefaults, cleanup: () -> Void) {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ui = BoardUIState(defaults: defaults, chat: chat ?? ChatController(model: ScriptedChatModel()))
        return (ui, defaults, { defaults.removePersistentDomain(forName: suite) })
    }

    // MARK: Default filter and the empty state

    func testTheBoardOpensOnMyServicesAndAServerSelectionKeepsTheList() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        XCTAssertEqual(BoardModel.defaultFilter, "내 서비스")
        XCTAssertEqual(model.filter, "내 서비스")
        let remote = try XCTUnwrap(model.remotes.first)
        model.selectServer(.server(remote.id))
        XCTAssertEqual(model.filter, "내 서비스")
        // Persona round 1 (item 1): a category chosen for one server is the category for the next, so two Macs can be compared.
        model.filter = "미분류"
        model.selectServer(.server(remote.id))
        XCTAssertEqual(model.filter, "미분류")
        model.filter = "macOS 기본"
        model.selectServer(.all)
        XCTAssertEqual(model.filter, "macOS 기본")
    }

    func testTheLastFilterIsNotRememberedAcrossBoards() throws {
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = BoardModel(preferences: defaults, demo: true)
        first.filter = "주의 필요"
        XCTAssertEqual(BoardModel(preferences: defaults, demo: true).filter, "내 서비스", "like Docker's Containers: it always opens on the same list")
    }

    func testTheEmptyStateShowsOnlyForAnEmptyMyServicesWithoutASearch() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        XCTAssertFalse(model.visible.isEmpty, "the demo marks three services as the person's own")
        XCTAssertFalse(model.showsMyServicesEmptyState)
        model.demoCollections = ServiceCollections()
        XCTAssertTrue(model.visible.isEmpty)
        XCTAssertTrue(model.showsMyServicesEmptyState)
        model.query = "atlas"
        XCTAssertFalse(model.showsMyServicesEmptyState, "a search with no match is the search's empty state")
        model.query = ""
        model.filter = "직접 띄움"
        XCTAssertFalse(model.showsMyServicesEmptyState, "other lists keep their own empty states")
    }

    func testTheEmptyStateCountsAreTheSidebarCountsOfTheCurrentServerScope() throws {
        let (model, cleanup) = try makeModel(emptyMine: true)
        defer { cleanup() }
        for scope in [ServerScope.all, .server(BoardModel.localDescriptorID)] + model.remotes.map({ ServerScope.server($0.id) }) {
            model.selectServer(scope)
            for kind in ServiceSourceKind.allCases {
                XCTAssertEqual(model.categoryCounts[kind, default: 0], model.scopedRows.filter { $0.provenance.kind == kind }.count, "\(kind.title) in \(scope)")
            }
            XCTAssertEqual(model.categoryCounts.values.reduce(0, +), model.scopedRows.count, "every row of the scope is in some category (\(scope))")
        }
    }

    func testTheRemoteScopeFollowsTheSameRule() throws {
        let (model, cleanup) = try makeModel(emptyMine: true)
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        model.selectServer(.server(studio.id))
        XCTAssertTrue(model.showsMyServicesEmptyState)
        XCTAssertFalse(MyServicesEmptyState.choices(model.categoryCounts).isEmpty)
        XCTAssertEqual(model.categoryCounts.values.reduce(0, +), model.remoteRows(studio).count)
    }

    func testChoosingACategoryButtonMovesToThatFilter() throws {
        let (model, cleanup) = try makeModel(emptyMine: true)
        defer { cleanup() }
        for kind in ServiceSourceKind.allCases {
            model.showCategory(kind)
            XCTAssertEqual(model.filter, kind.title)
            XCTAssertFalse(model.showsMyServicesEmptyState)
        }
    }

    func testTheEmptyStateTakesAnAssistantButtonAtTheEndOfItsButtonRowAndWorksWithoutOne() throws {
        let plain = MyServicesEmptyView(scopeName: "이 Mac", counts: [.launched: 3], choose: { _ in })
        let withAssistant = MyServicesEmptyView(scopeName: "이 Mac", counts: [.launched: 3], choose: { _ in }) { Button("도우미로 찾기…") {} }
        XCTAssertEqual(MyServicesEmptyView<EmptyView>.title, "아직 내 서비스로 표시한 것이 없습니다")
        _ = plain.body
        _ = withAssistant.body
    }

    // MARK: Marking services

    func testMarkingSeveralRowsAddsThemAllAndRemovingClearsThem() throws {
        let (model, cleanup) = try makeModel(emptyMine: true)
        defer { cleanup() }
        let rows = Array(model.localRows.prefix(3))
        XCTAssertEqual(rows.count, 3)
        XCTAssertFalse(model.allMine(rows))
        model.setMine(rows, true)
        XCTAssertTrue(rows.allSatisfy(model.isMine))
        XCTAssertEqual(model.collections.mine.count, 3)
        XCTAssertTrue(model.allMine(rows))
        model.setMine(rows, false)
        XCTAssertTrue(model.collections.mine.isEmpty)
    }

    func testMarkingKeepsWhatWasMarkedBeforeAndRemovingTouchesOnlyTheGivenRows() throws {
        let (model, cleanup) = try makeModel(emptyMine: true)
        defer { cleanup() }
        let rows = Array(model.localRows.prefix(4))
        model.setMine([rows[0]], true)
        model.setMine(Array(rows[0...2]), true)
        XCTAssertEqual(model.collections.mine.count, 3, "a row that was already marked is not counted twice")
        model.setMine([rows[1]], false)
        XCTAssertTrue(model.isMine(rows[0]))
        XCTAssertFalse(model.isMine(rows[1]))
        XCTAssertTrue(model.isMine(rows[2]))
        XCTAssertFalse(model.isMine(rows[3]))
    }

    func testTheMenuTitleSaysWhatItWillDoAndToHowMany() throws {
        let (model, cleanup) = try makeModel(emptyMine: true)
        defer { cleanup() }
        let rows = Array(model.localRows.prefix(3))
        XCTAssertEqual(model.mineMenuTitle(for: [rows[0]]), "내 서비스에 추가")
        XCTAssertEqual(model.mineMenuTitle(for: rows), "내 서비스에 추가 (3개)")
        model.setMine([rows[0]], true)
        XCTAssertEqual(model.mineMenuTitle(for: [rows[0]]), "내 서비스에서 제거")
        XCTAssertEqual(model.mineMenuTitle(for: rows), "내 서비스에 추가 (3개)", "a mixed selection adds; it does not remove the one that is marked")
        model.setMine(rows, true)
        XCTAssertEqual(model.mineMenuTitle(for: rows), "내 서비스에서 제거 (3개)")
    }

    /// Counts the writes the board's collections store makes (the store's `didSave` hook), so "one save for many rows" is observed, not assumed.
    final class SaveLog: @unchecked Sendable {
        private let lock = NSLock()
        private var revisions: [String] = []
        func record(_ revision: String) { lock.lock(); revisions.append(revision); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return revisions }
    }

    func testTheMarkingOfManyRowsIsSavedWithTheBoardsOwnStoreInExactlyOneSave() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launchboard-mine-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = SaveLog()
        let store = ServiceCollectionStore(url: directory.appendingPathComponent("groups.json"), didSave: { log.record($0) })
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // A live board with its own collector root and collections file: it reads and writes nothing of this Mac's.
        let live = BoardModel(preferences: defaults, demo: false, testCollectorRoot: directory.appendingPathComponent("collector", isDirectory: true), collectionStore: store)
        let rows = (0..<3).map { index in
            BoardRow(id: "local|gui/501/dev.example.row\(index)", server: live.localRef, service: Service(label: "dev.example.row\(index)", domain: "gui/501"), metrics: nil, observedAt: nil, current: true)
        }
        XCTAssertTrue(log.all.isEmpty, "opening the board saves nothing")
        let before = live.storedCollectionsRevision

        live.setMine(rows, true)
        XCTAssertNil(live.collectionError)
        XCTAssertEqual(log.all.count, 1, "three rows are one save, not three: \(log.all)")
        XCTAssertEqual(log.all.last, live.storedCollectionsRevision, "the one save is the revision the board now holds")
        XCTAssertNotEqual(live.storedCollectionsRevision, before)
        XCTAssertEqual(try store.load().mine, Set(rows.map(ServiceCollections.key)), "all three are in the file")

        live.setMine([rows[1]], false)
        XCTAssertEqual(log.all.count, 2, "removing is one save as well")
        XCTAssertEqual(try store.load().mine, Set([rows[0], rows[2]].map(ServiceCollections.key)))

        live.setMine(rows, true)
        XCTAssertEqual(log.all.count, 3, "adding all three again (two were already marked) is still exactly one save")
        XCTAssertEqual(try store.load().mine, Set(rows.map(ServiceCollections.key)), "the file ends up with the same three rows")
        XCTAssertNotEqual(log.all[1], log.all[0])

        live.setMine([], true)
        XCTAssertEqual(log.all.count, 3, "no rows, no save")
    }

    // MARK: Selection

    func testTheSelectionIsASingleRowOnlyWhenOneRowIsSelected() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let ids = model.localRows.prefix(3).map(\.id)
        model.selectedIDs = [ids[0]]
        XCTAssertEqual(model.selection, ids[0])
        XCTAssertEqual(model.selectedRow?.id, ids[0])
        model.selectedIDs = [ids[0], ids[1]]
        XCTAssertNil(model.selection)
        XCTAssertNil(model.selectedRow, "the inspector has no single service to show")
        XCTAssertEqual(Set(model.selectedRows.map(\.id)), [ids[0], ids[1]])
        model.selectedIDs = []
        XCTAssertNil(model.selection)
        model.selection = ids[2]
        XCTAssertEqual(model.selectedIDs, [ids[2]], "setting one row selects exactly that row")
        model.selection = nil
        XCTAssertTrue(model.selectedIDs.isEmpty)
    }

    func testAnAutomaticSelectionNeverCollapsesAMultipleSelection() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let ids = Set(model.localRows.prefix(3).map(\.id))
        model.selectedIDs = ids
        model.tick()
        model.refreshAll()
        XCTAssertEqual(model.selectedIDs, ids, "the 10-second refresh must not replace what the person selected")
    }

    func testRowsThatLeftTheListAreDroppedFromTheSelectionAndAnEmptyOneFallsToTheFirstVisibleRow() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let ghost = "local|gui/501/dev.example.gone"
        model.selectedIDs = [ghost]
        model.keepSelection()
        XCTAssertFalse(model.selectedIDs.contains(ghost))
        XCTAssertEqual(model.selectedIDs.count, 1, "an empty selection falls to the first visible row, as before")
        let two = Array(model.visible.prefix(2).map(\.id))
        model.selectedIDs = Set(two + [ghost])
        model.keepSelection()
        XCTAssertEqual(model.selectedIDs, Set(two), "the rows still there stay selected")
    }

    // MARK: Server inspector

    func testSelectingAServerShowsItsInfoAndSelectingAServiceBringsTheServiceBack() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        model.selectServer(.server(studio.id))
        model.inspectServer(studio.id)
        XCTAssertEqual(model.inspectedServer, studio.id)
        model.userSelect([try XCTUnwrap(model.remoteRows(studio).first).id])
        XCTAssertNil(model.inspectedServer, "choosing a service puts the service in the inspector")
    }

    func testChoosingAllServersOrTheScopeButtonDoesNotLeaveAServerInTheInspector() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first)
        model.inspectServer(studio.id)
        model.selectServer(.all)
        XCTAssertNil(model.inspectedServer)
        model.inspectServer(studio.id)
        model.selectServer(.server(BoardModel.localDescriptorID))
        XCTAssertNil(model.inspectedServer, "selectServer is also the toolbar's scope button; only the sidebar row and ⌘I show server info")
    }

    func testAServerThatNoLongerExistsIsNotInspected() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        model.inspectServer(UUID())
        XCTAssertNil(model.inspectedServerRef, "an ID that is not a server of the board does not claim the inspector")
        model.inspectServer(BoardModel.localDescriptorID)
        XCTAssertEqual(model.inspectedServerRef?.isLocal, true)
    }

    func testARemoteServerShowsWhatItsHelloAndSnapshotGiveAndNothingOnlyThisMacKnows() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        let facts = model.serverInfoFacts(for: studio.id, system: nil)
        XCTAssertFalse(facts.isLocal)
        XCTAssertEqual(facts.collectorVersion, studio.hello?.collector.version)
        XCTAssertEqual(facts.collectorStartedAt, studio.hello?.collector.startedAt)
        XCTAssertNotNil(facts.lastObservedAt)
        XCTAssertTrue(facts.observationCurrent)
        XCTAssertEqual(facts.serviceCount, model.remoteRows(studio).count)
        XCTAssertEqual(facts.originCounts?.values.reduce(0, +), facts.serviceCount)
        XCTAssertNil(facts.registration, "a remote Mac's login-item registration is not something its collector reports")
        XCTAssertNil(facts.autoLogin)
        XCTAssertNil(facts.bootTime)
        let lines = ServerInfo.lines(facts)
        XCTAssertEqual(lines.first { $0.label == "자동 로그인" }?.value, "—")
        XCTAssertEqual(lines.first { $0.label == "마지막 재부팅" }?.value, "—")
    }

    func testADroppedServerIsLabelledAsAnOldObservation() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let mini = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.miniID })
        let facts = model.serverInfoFacts(for: mini.id, system: nil)
        XCTAssertFalse(facts.observationCurrent)
        let lines = ServerInfo.lines(facts)
        XCTAssertTrue(lines.first { $0.label == "마지막 관측" }?.value.hasSuffix("지난 관측") == true)
        XCTAssertTrue(lines.first { $0.label == "서비스" }?.value.hasSuffix("지난 관측") == true)
    }

    func testAServerThatNeverAnsweredHasNoCountsRatherThanZero() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let lab = try XCTUnwrap(model.remotes.first { $0.descriptor.name.hasPrefix("Lab") })
        let facts = model.serverInfoFacts(for: lab.id, system: nil)
        XCTAssertNil(facts.serviceCount)
        XCTAssertNil(facts.originCounts)
        XCTAssertEqual(ServerInfo.lines(facts).first { $0.label == "서비스" }?.value, "—")
    }

    func testThisMacUsesTheSystemFactsItIsGivenAndTheLocalCollector() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let boot = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let system = LocalSystemSnapshot(registration: "등록됨 · 허용됨", autoLogin: .enabled(user: "demo"), bootTime: boot)
        let facts = model.serverInfoFacts(for: BoardModel.localDescriptorID, system: system)
        XCTAssertTrue(facts.isLocal)
        XCTAssertEqual(facts.registration, "등록됨 · 허용됨")
        XCTAssertEqual(facts.autoLogin, .enabled(user: "demo"))
        XCTAssertEqual(facts.bootTime, boot)
        XCTAssertEqual(facts.serviceCount, model.localRows.count)
        XCTAssertEqual(facts.originCounts?.values.reduce(0, +), model.localRows.count)
        let unread = model.serverInfoFacts(for: BoardModel.localDescriptorID, system: nil)
        XCTAssertNil(unread.autoLogin, "before the system facts are read nothing is guessed")
        XCTAssertNil(unread.bootTime)
    }

    /// A first local observation that failed is not "0 services": the board has seen nothing, and `localLoading` is false then (the
    /// request is over), which used to let the count through as 0.
    func testAFirstLocalObservationThatFailedShowsNoCountsRatherThanZero() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        model.services = []
        model.lastRefresh = nil
        model.error = "서비스 상태를 읽지 못했습니다."
        XCTAssertFalse(model.localLoading, "the failure ended the loading: this is the state that used to show 0")
        let facts = model.serverInfoFacts(for: BoardModel.localDescriptorID, system: nil)
        XCTAssertNil(facts.serviceCount)
        XCTAssertNil(facts.originCounts)
        let lines = ServerInfo.lines(facts)
        XCTAssertEqual(lines.first { $0.label == "서비스" }?.value, "—")
        XCTAssertEqual(lines.first { $0.label == "출처" }?.value, "—")
        XCTAssertEqual(lines.first { $0.label == "마지막 관측" }?.value, "—")
    }

    func testOnceThisMacHasBeenObservedTheCountsComeBack() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        XCTAssertNotNil(model.lastRefresh)
        XCTAssertEqual(model.serverInfoFacts(for: BoardModel.localDescriptorID, system: nil).serviceCount, model.localRows.count)
        model.error = "서비스 상태를 읽지 못했습니다."
        XCTAssertEqual(model.serverInfoFacts(for: BoardModel.localDescriptorID, system: nil).serviceCount, model.localRows.count,
                       "a later failure keeps the last observation's count (the board labels it)")
    }

    func testADroppedServersUptimeIsMeasuredAtItsLastSuccessfulObservationAndDoesNotKeepCounting() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let mini = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.miniID })
        let facts = model.serverInfoFacts(for: mini.id, system: nil)
        XCTAssertFalse(facts.observationCurrent)
        XCTAssertEqual(facts.uptimeAsOf, mini.snapshot?.observedAt, "the collector's start time is on the server's clock, so is the time of the last successful observation")
        let soon = ServerInfo.lines(facts, now: Date())
        let muchLater = ServerInfo.lines(facts, now: Date().addingTimeInterval(30 * 86_400))
        XCTAssertEqual(soon.first { $0.label == "연속 가동" }?.value, muchLater.first { $0.label == "연속 가동" }?.value)
        for line in ["연속 가동", "마지막 관측", "서비스", "출처"] {
            XCTAssertTrue(soon.first { $0.label == line }?.value.hasSuffix("지난 관측") == true, "\(line) says it is the last observation")
        }
    }

    /// While the collector's collection fails it still generates snapshots: `generatedAt` moves on, `observedAt` (the last observation that
    /// worked) does not. The uptime under "지난 관측" is measured at the second.
    func testAServerWhoseCollectionFailsKeepsItsUptimeWhileNewSnapshotsKeepArriving() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        let base = try XCTUnwrap(studio.snapshot)
        let observed = try XCTUnwrap(base.observedAt)
        func failing(after seconds: TimeInterval) -> RemoteServer {
            var remote = studio
            remote.feedHealth = .stale("수집이 실패하고 있습니다")
            remote.snapshot = MonitorSnapshot(serverID: base.serverID, collectorSessionID: base.collectorSessionID, sequence: base.sequence + UInt64(seconds), observedAt: observed,
                                              generatedAt: base.generatedAt.addingTimeInterval(seconds),
                                              collection: CollectionStatus(state: .failed, lastAttemptAt: base.generatedAt.addingTimeInterval(seconds), lastSuccessAt: observed, consecutiveFailures: 5, lastError: "launchctl 실패"),
                                              store: base.store, services: base.services, definitionWarnings: base.definitionWarnings, emptyDefinitions: base.emptyDefinitions)
            return remote
        }
        let early = model.remoteServerInfoFacts(failing(after: 10)), late = model.remoteServerInfoFacts(failing(after: 3_600))
        XCTAssertFalse(early.observationCurrent)
        XCTAssertEqual(early.uptimeAsOf, observed, "measured at the last observation that worked")
        XCTAssertEqual(late.uptimeAsOf, observed, "an hour of new snapshots later it is still there, not at the new snapshot's time")
        XCTAssertNotEqual(late.uptimeAsOf, failing(after: 3_600).snapshot?.generatedAt)
        let now = Date()
        XCTAssertEqual(ServerInfo.lines(early, now: now).first { $0.label == "연속 가동" }?.value, ServerInfo.lines(late, now: now).first { $0.label == "연속 가동" }?.value,
                       "the uptime shown does not grow with the snapshots")
        XCTAssertTrue(ServerInfo.lines(late, now: now).first { $0.label == "연속 가동" }?.value.hasSuffix("지난 관측") == true)
    }

    func testAServerThatNeverObservedAnythingHasNoUptimeToShowWhenItIsNotCurrent() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        let base = try XCTUnwrap(studio.snapshot)
        var remote = studio
        remote.feedHealth = .stale("수집이 실패하고 있습니다")
        remote.snapshot = MonitorSnapshot(serverID: base.serverID, collectorSessionID: base.collectorSessionID, sequence: 1, observedAt: nil, generatedAt: base.generatedAt,
                                          collection: CollectionStatus(state: .failed, lastAttemptAt: base.generatedAt, lastSuccessAt: nil, consecutiveFailures: 1, lastError: "launchctl 실패"),
                                          store: base.store, services: [], definitionWarnings: 0, emptyDefinitions: 0)
        let facts = model.remoteServerInfoFacts(remote)
        XCTAssertNil(facts.uptimeAsOf)
        XCTAssertEqual(ServerInfo.lines(facts).first { $0.label == "연속 가동" }?.value, "—", "no successful observation, no uptime: it is not measured at the snapshot's time")
    }

    func testAConnectedServersUptimeKeepsCountingOnItsOwnClock() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        let facts = model.serverInfoFacts(for: studio.id, system: nil)
        XCTAssertTrue(facts.observationCurrent)
        let now = model.serverInfoNow(for: studio.id)
        let first = ServerInfo.lines(facts, now: now).first { $0.label == "연속 가동" }?.value
        let later = ServerInfo.lines(facts, now: now.addingTimeInterval(3 * 3_600)).first { $0.label == "연속 가동" }?.value
        XCTAssertNotEqual(first, later)
        XCTAssertFalse(try XCTUnwrap(first).hasSuffix("지난 관측"))
    }

    func testTheOriginSummaryOfAServerIncludesThePersonsManualOverrides() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let before = model.serverInfoFacts(for: BoardModel.localDescriptorID, system: nil).originCounts ?? [:]
        let row = try XCTUnwrap(model.localRows.first { $0.provenance.kind == .launched })
        model.setOrigin(row, .macOS)
        let after = model.serverInfoFacts(for: BoardModel.localDescriptorID, system: nil).originCounts ?? [:]
        XCTAssertEqual(after[.launched, default: 0], before[.launched, default: 0] - 1)
        XCTAssertEqual(after[.macOS, default: 0], before[.macOS, default: 0] + 1)
    }

    // MARK: Inspector panel

    func testTheConversationOpensInTheInspectorAndOnlyTheTabChangesWhenItIsAlreadyOpen() throws {
        let (ui, _, cleanup) = try makeUI()
        defer { cleanup() }
        XCTAssertFalse(ui.inspectorShown)
        ui.showChat()
        XCTAssertTrue(ui.inspectorShown, "the sparkle button, ⇧⌘A and the menu bar item open the panel")
        XCTAssertEqual(ui.inspectorPane, .chat)
        ui.inspectorPane = .info
        ui.showChat()
        XCTAssertTrue(ui.inspectorShown, "already open: it stays open")
        XCTAssertEqual(ui.inspectorPane, .chat)
        ui.showChat()
        XCTAssertTrue(ui.inspectorShown, "asking for the conversation again never closes it")
    }

    func testTogglingThePanelKeepsTheTab() throws {
        let (ui, _, cleanup) = try makeUI()
        defer { cleanup() }
        ui.showChat()
        ui.toggleInspector()
        XCTAssertFalse(ui.inspectorShown)
        XCTAssertEqual(ui.inspectorPane, .chat, "⌘L and ⌥⌘I fold the panel, not the tab")
        ui.toggleInspector()
        XCTAssertTrue(ui.inspectorShown)
        XCTAssertEqual(ui.inspectorPane, .chat)
        ui.inspectorPane = .info
        ui.toggleInspector(); ui.toggleInspector()
        XCTAssertEqual(ui.inspectorPane, .info)
    }

    func testTheTabIsRememberedLikeTheOpenPanelIs() throws {
        let (ui, defaults, cleanup) = try makeUI()
        defer { cleanup() }
        XCTAssertEqual(ui.inspectorPane, .info, "a first run starts on the information tab")
        ui.inspectorPane = .chat
        XCTAssertEqual(BoardUIState(defaults: defaults, chat: ChatController(model: ScriptedChatModel())).inspectorPane, .chat)
        defaults.set("nonsense", forKey: "inspectorPane")
        XCTAssertEqual(BoardUIState(defaults: defaults, chat: ChatController(model: ScriptedChatModel())).inspectorPane, .info, "an unknown stored value falls back to the information tab")
    }

    func testTheTabsAreNamedInfoAndConversation() {
        XCTAssertEqual(InspectorPane.allCases.map(\.rawValue), ["정보", "대화"])
    }

    func testTheConversationOutlivesTheTabItIsShownIn() async throws {
        let model = ScriptedChatModel()
        let chat = ChatController(model: model)
        let (ui, _, cleanup) = try makeUI(chat: chat)
        defer { cleanup() }
        ui.showChat()
        chat.draft = "이거 뭐야?"
        XCTAssertTrue(chat.send { ChatContext(board: ChatBoardSnapshot(scopeName: "이 Mac", serviceCount: 1, sourceCounts: [:], attention: AttentionSelector.select([])), selected: nil, entries: []) })
        for _ in 0..<200 where model.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.requests.count, 1)
        model.yield("선택한 서비스는 사용자가 직접 띄운 작업으로 보이며 현재 실행 중입니다.")
        model.finish()
        for _ in 0..<200 where chat.isResponding { try await Task.sleep(for: .milliseconds(10)) }
        ui.inspectorPane = .info
        ui.toggleInspector(); ui.toggleInspector()
        ui.showChat()
        XCTAssertEqual(ui.chat.messages.count, 2, "going to the information tab and back, or folding the panel, does not forget the conversation")
        XCTAssertEqual(ui.chat.messages.last?.text, "선택한 서비스는 사용자가 직접 띄운 작업으로 보이며 현재 실행 중입니다.")
    }

    func testTheSidebarToggleFlipsBetweenShownAndHidden() throws {
        let (ui, _, cleanup) = try makeUI()
        defer { cleanup() }
        XCTAssertEqual(ui.sidebarVisibility, .all)
        ui.toggleSidebar()
        XCTAssertEqual(ui.sidebarVisibility, .detailOnly)
        XCTAssertTrue(ui.sidebarHidden)
        ui.toggleSidebar()
        XCTAssertEqual(ui.sidebarVisibility, .all)
        XCTAssertFalse(ui.sidebarHidden)
    }

    func testServerInfoShortcutTargetsTheScopeServiceRowServerOrThisMac() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let (ui, _, uiCleanup) = try makeUI()
        defer { uiCleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        model.selectServer(.server(studio.id))
        ui.showServerInfo(model: model)
        XCTAssertEqual(model.inspectedServer, studio.id, "with one server in the scope, that server")
        XCTAssertTrue(ui.inspectorShown)
        XCTAssertEqual(ui.inspectorPane, .info)

        model.selectServer(.all)
        model.selection = model.localRows.first?.id
        ui.showServerInfo(model: model)
        XCTAssertEqual(model.inspectedServer, BoardModel.localDescriptorID, "with every server in the scope, the server of the selected service")

        model.selection = nil
        model.selectedIDs = []
        ui.showServerInfo(model: model)
        XCTAssertEqual(model.inspectedServer, BoardModel.localDescriptorID, "with nothing to go by, this Mac")
    }

    func testServerInfoFromTheSidebarRowSelectsTheServerAndOpensTheInspector() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let (ui, _, uiCleanup) = try makeUI()
        defer { uiCleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        ui.showServerInfo(studio.id, model: model)
        XCTAssertEqual(model.scope, .server(studio.id))
        XCTAssertEqual(model.inspectedServer, studio.id)
        XCTAssertTrue(ui.inspectorShown)
        ui.inspectorPane = .chat
        ui.showServerInfo(studio.id, model: model)
        XCTAssertEqual(ui.inspectorPane, .info, "server info is on the information tab")
    }

    // MARK: Conversation context

    func testTheChatKnowsTheOneSelectedServiceAndItsChip() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let atlas = try XCTUnwrap(model.localRows.first { $0.service.label == "dev.example.atlas" })
        model.selection = atlas.id
        let context = ChatContext.make(model: model)
        XCTAssertEqual(context.board.selection.total, 1)
        XCTAssertEqual(context.board.selection.items.first?.label, "dev.example.atlas")
        XCTAssertEqual(context.board.selection.chipText, "선택: Atlas API")
        XCTAssertEqual(context.board.selection.items.first?.server, "이 Mac", "this Mac is named ‘이 Mac’, not the demo's longer name")
        XCTAssertEqual(context.board.selection.items.first?.domain, "gui/501")
        XCTAssertNotNil(context.selected, "the detailed facts stay for exactly one service")
    }

    func testTheSameLabelOnThreeServersIsThreeDifferentSelectedServicesToTheModel() async throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        model.filter = "전체 서비스"
        let same = model.rows.filter { $0.service.label == "dev.example.atlas" }
        XCTAssertEqual(same.count, 3, "the demo has the label on this Mac, on Studio and on Mini")
        model.selectedIDs = Set(same.map(\.id))
        let context = ChatContext.make(model: model)
        XCTAssertEqual(Set(context.board.selection.items.map(\.server)), ["이 Mac", "Studio (데모)", "Mini (데모)"])
        XCTAssertEqual(context.board.selection.chipText, "선택: 3개")
        let scripted = ScriptedChatModel()
        let chat = ChatController(model: scripted)
        chat.draft = "이것들 뭐야?"
        XCTAssertTrue(chat.send { ChatContext.make(model: model) })
        for _ in 0..<200 where scripted.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        defer { chat.cancel() }
        let request = try XCTUnwrap(scripted.requests.first)
        for server in ["서버 이 Mac", "서버 Studio (데모)", "서버 Mini (데모)"] { XCTAssertTrue(request.instructions.contains(server), "\(server) is in the selection clause") }
        let lookupText = request.lookup.render(request.lookup.search("dev.example.atlas"), query: "dev.example.atlas")
        for server in ["서버 이 Mac", "서버 Studio (데모)", "서버 Mini (데모)"] { XCTAssertTrue(lookupText.contains(server), "\(server) is in the lookup result") }
        XCTAssertTrue(lookupText.contains("도메인 gui/501"))
    }

    // MARK: Two servers of one name

    func server(_ name: String, host: String) -> ServerRef {
        ServerRef(descriptorID: UUID(), name: name, isLocal: false, serverID: ServerID(UUID()), host: host)
    }

    func row(_ label: String, on server: ServerRef, domain: String = "gui/501") -> BoardRow {
        BoardRow(id: "\(server.serverID?.description ?? "local")|\(domain)/\(label)", server: server, service: Service(label: label, domain: domain), metrics: nil, observedAt: nil, current: true)
    }

    /// The settings do not refuse two servers of one name, so a name alone does not say which server a service is on.
    func testTwoServersOfTheSameNameAreToldApartByTheirIDInTheSelectionAndInTheLookup() throws {
        let first = server("Studio", host: "a.example.invalid"), second = server("Studio", host: "b.example.invalid")
        let local = ServerRef(descriptorID: BoardModel.localDescriptorID, name: "이 Mac", isLocal: true, serverID: nil, host: nil)
        let rows = [row("dev.example.atlas", on: first), row("dev.example.atlas", on: second), row("dev.example.atlas", on: local)]
        let labels = ChatContext.serverLabels([first, second, local])
        let firstID = String(try XCTUnwrap(first.serverID).description.prefix(8)).lowercased()
        let secondID = String(try XCTUnwrap(second.serverID).description.prefix(8)).lowercased()
        XCTAssertEqual(labels[first.descriptorID], "Studio (ID \(firstID))")
        XCTAssertEqual(labels[second.descriptorID], "Studio (ID \(secondID))")
        XCTAssertEqual(labels[local.descriptorID], "이 Mac", "a name only one server has stays as it is, which saves tokens")
        let selection = ChatSelection(items: rows.map { ChatContext.item($0, labels: labels) }, total: 3)
        let context = ChatContext.make(rows: rows, scopeName: "전체 서버", selected: nil, selection: selection, servers: [first, second, local])

        let instructions = ChatInstructionsBuilder.instructions(board: context.board, selected: nil)
        XCTAssertTrue(instructions.contains("서버 Studio (ID \(firstID))"), "the first Studio")
        XCTAssertTrue(instructions.contains("서버 Studio (ID \(secondID))"), "the second Studio, which is not the first")
        XCTAssertTrue(instructions.contains("서버 이 Mac"))
        let lookup = ChatServiceLookup(context.entries)
        let text = lookup.render(lookup.search("dev.example.atlas"), query: "dev.example.atlas")
        XCTAssertTrue(text.contains("서버 Studio (ID \(firstID))") && text.contains("서버 Studio (ID \(secondID))"), "the lookup tells them apart with the same labels: \(text)")
        XCTAssertEqual(Set(text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }).count, 3, "three different lines")
    }

    /// Selecting a server (not a service) tells the model which server "이것" is: of two servers of one name, the one selected.
    func testSelectingOneOfTwoServersOfTheSameNameTellsTheModelWhichOne() throws {
        let first = server("Studio", host: "a.example.invalid"), second = server("Studio", host: "b.example.invalid")
        let local = ServerRef(descriptorID: BoardModel.localDescriptorID, name: "이 Mac", isLocal: true, serverID: nil, host: nil)
        let all = [local, first, second]
        let firstID = String(try XCTUnwrap(first.serverID).description.prefix(8)).lowercased()
        let secondID = String(try XCTUnwrap(second.serverID).description.prefix(8)).lowercased()

        let one = ChatContext.serverSelection(first, among: all)
        XCTAssertEqual(one.chipText, "선택: Studio (서버)", "the chip keeps the plain name")
        XCTAssertEqual(one.serverLabel, "Studio (ID \(firstID))")
        let text = ChatInstructionsBuilder.instructions(board: ChatBoardSnapshot(scopeName: "전체 서버", serviceCount: 0, sourceCounts: [:], attention: AttentionSelector.select([]), selection: one), selected: nil)
        XCTAssertTrue(text.contains("서버 ‘Studio (ID \(firstID))’"), "the selected one: \(text.suffix(160))")
        XCTAssertFalse(text.contains(secondID), "and not the other")

        let other = ChatContext.serverSelection(second, among: all)
        XCTAssertEqual(other.serverLabel, "Studio (ID \(secondID))")
        XCTAssertNotEqual(one.serverLabel, other.serverLabel, "the two servers are two different selections to the model")
        // The label is the one the services of that server carry, so the model can connect the selected server to its lookup lines.
        let labels = ChatContext.serverLabels(all)
        XCTAssertEqual(one.serverLabel, labels[first.descriptorID])
    }

    func testASelectedServerWhoseNameIsUniqueKeepsItsPlainNameAndThisMacIsNamedAsInTheLookup() throws {
        let studio = server("Studio", host: "a.example.invalid")
        let local = ServerRef(descriptorID: BoardModel.localDescriptorID, name: "이 Mac (데모)", isLocal: true, serverID: nil, host: nil)
        XCTAssertEqual(ChatContext.serverSelection(studio, among: [local, studio]).serverLabel, "Studio", "a name only one server has needs no ID: that saves tokens")
        let thisMac = ChatContext.serverSelection(local, among: [local, studio])
        XCTAssertEqual(thisMac.serverLabel, "이 Mac", "this Mac is ‘이 Mac’ to the model whatever the board calls it")
        XCTAssertEqual(thisMac.chipText, "선택: 이 Mac (데모) (서버)", "the chip shows the board's name")
        XCTAssertEqual(ChatSelection(serverName: "Studio").serverLabel, nil)
    }

    func testTheBoardsServerSelectionCarriesTheLabelToTheContext() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        model.inspectServer(studio.id)
        let context = ChatContext.make(model: model)
        XCTAssertEqual(context.board.selection.serverName, studio.descriptor.name)
        XCTAssertEqual(context.board.selection.serverLabel, studio.descriptor.name, "the demo's server names are unique, so no ID")
        model.inspectServer(BoardModel.localDescriptorID)
        XCTAssertEqual(ChatContext.make(model: model).board.selection.serverLabel, "이 Mac")
    }

    func testALongServerNameIsCutShortSoTheIDThatTellsServersApartIsNeverTheCutPart() throws {
        let name = "아주 긴 이름의 서버 이름입니다 아주 긴 이름의 서버 이름입니다"
        let first = server(name, host: "a.example.invalid"), second = server(name, host: "b.example.invalid")
        let labels = ChatContext.serverLabels([first, second])
        let selection = ChatSelection(items: [ChatContext.item(row("dev.example.atlas", on: first), labels: labels), ChatContext.item(row("dev.example.atlas", on: second), labels: labels)], total: 2)
        let context = ChatContext.make(rows: [], scopeName: "전체 서버", selected: nil, selection: selection, servers: [first, second])
        let instructions = ChatInstructionsBuilder.instructions(board: context.board, selected: nil)
        for server in [first, second] {
            XCTAssertTrue(instructions.contains("(ID \(String(try XCTUnwrap(server.serverID).description.prefix(8)).lowercased()))"), "the ID of each survives: \(instructions.suffix(260))")
        }
    }

    func testAServerNamedLikeThisMacGetsAnIDAndSoDoesThisMac() throws {
        let imposter = server("이 Mac", host: "a.example.invalid")
        let local = ServerRef(descriptorID: BoardModel.localDescriptorID, name: "이 Mac", isLocal: true, serverID: nil, host: nil)
        let labels = ChatContext.serverLabels([imposter, local])
        XCTAssertNotEqual(labels[imposter.descriptorID], labels[local.descriptorID])
        XCTAssertTrue(try XCTUnwrap(labels[local.descriptorID]).contains("(ID "), "this Mac is named by an ID as well when another server is called the same")
    }

    func testTheSameServerListedTwiceIsOneServerAndKeepsItsName() throws {
        let one = server("Studio", host: "a.example.invalid")
        XCTAssertEqual(ChatContext.serverLabels([one, one])[one.descriptorID], "Studio", "the same server twice is not two servers of one name")
    }

    func testTheChatKnowsSeveralSelectedServicesButOnlyFiveOfThem() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        model.selectedIDs = Set(model.localRows.prefix(3).map(\.id))
        var context = ChatContext.make(model: model)
        XCTAssertEqual(context.board.selection.total, 3)
        XCTAssertEqual(context.board.selection.items.count, 3)
        XCTAssertEqual(context.board.selection.chipText, "선택: 3개")
        XCTAssertNil(context.selected)
        model.selectedIDs = Set(model.rows.prefix(7).map(\.id))
        context = ChatContext.make(model: model)
        XCTAssertEqual(context.board.selection.total, 7)
        XCTAssertEqual(context.board.selection.items.count, ChatSelection.maxItems)
        XCTAssertEqual(context.board.selection.chipText, "선택: 7개")
    }

    func testTheChatKnowsAServerSelectedInTheSidebarAndTheSelectionOfServicesRests() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let studio = try XCTUnwrap(model.remotes.first { $0.descriptor.pinnedServerID == DemoData.studioID })
        model.selection = model.localRows.first?.id
        model.inspectServer(studio.id)
        let context = ChatContext.make(model: model)
        XCTAssertEqual(context.board.selection.serverName, studio.descriptor.name)
        XCTAssertEqual(context.board.selection.chipText, "선택: \(studio.descriptor.name) (서버)")
        XCTAssertTrue(context.board.selection.items.isEmpty, "the inspector shows the server, so the server is what ‘이것’ means")
        XCTAssertNil(context.selected)
    }

    func testTheChatKnowsWhenNothingIsSelected() throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        model.selectedIDs = []
        let context = ChatContext.make(model: model)
        XCTAssertTrue(context.board.selection.isEmpty)
        XCTAssertEqual(context.board.selection.chipText, "선택한 항목 없음")
    }

    func testTheQuestionCarriesTheSelectionToTheModel() async throws {
        let (model, cleanup) = try makeModel()
        defer { cleanup() }
        let scripted = ScriptedChatModel()
        let chat = ChatController(model: scripted)
        let atlas = try XCTUnwrap(model.localRows.first { $0.service.label == "dev.example.atlas" })
        model.selection = atlas.id
        chat.draft = "이거 뭐야?"
        XCTAssertTrue(chat.send { ChatContext.make(model: model) })
        for _ in 0..<200 where scripted.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        defer { chat.cancel() }
        let request = try XCTUnwrap(scripted.requests.first)
        XCTAssertTrue(request.instructions.contains("dev.example.atlas"))
        XCTAssertTrue(request.instructions.contains("‘이것’"))
        XCTAssertLessThanOrEqual(request.instructions.count, ChatInstructionsBuilder.maxCharacters)
    }

    // MARK: Shortcuts

    func testTheSidebarAndInspectorShortcutsAreBoundAsAsked() {
        XCTAssertEqual(AppShortcut.sidebar.display, "⌘B")
        XCTAssertEqual(AppShortcut.inspector.display, "⌘L")
        XCTAssertEqual(AppShortcut.inspectorAlternate.display, "⌥⌘I", "the long-standing macOS shortcut stays")
        XCTAssertEqual(AppShortcut.serverInfo.display, "⌘I")
        XCTAssertEqual(AppShortcut.chat.display, "⇧⌘A")
    }

    func testNoTwoShortcutsShareAKeyAndTheTakenOnesAreStillThere() {
        let all = AppShortcut.allCases.map(\.display)
        XCTAssertEqual(Set(all).count, all.count, "a shortcut is bound to one command only: \(all)")
        for taken in ["⌘F", "⌘R", "⌥⌘I", "⌘,", "⇧⌘A", "⌃⌘S"] { XCTAssertTrue(all.contains(taken), "\(taken) is still in use") }
        // macOS-wide keys the app must leave alone (HIG): Save As/Duplicate, Use Selection for Find, Full Screen, Quit, Close, Hide, Minimize, Preferences/Settings variants.
        for reserved in ["⇧⌘S", "⌘S", "⌘E", "⌃⌘F", "⌘Q", "⌘W", "⌘H", "⌘M", "⌘Z", "⌘X", "⌘C", "⌘V", "⌘A", "⌘P", "⌘N", "⌘O", "⌘T", "⌘?"] {
            XCTAssertFalse(all.contains(reserved), "\(reserved) is a system-wide shortcut")
        }
    }

    /// Persona round 1, item 3 (D-0028): the server scope can be opened from the keyboard, and the popover is walked with ↑↓ and chosen with Return.
    func testTheServerScopeHasAShortcutAndTheMenuOpensTheToolbarPopover() throws {
        XCTAssertEqual(AppShortcut.serverScope.display, "⌃⌘S")
        XCTAssertTrue(AppShortcut.serverScope.title.contains("서버 범위"))
        let (ui, _, cleanup) = try makeUI()
        defer { cleanup() }
        XCTAssertFalse(ui.scopePickerShown)
        ui.toggleScopePicker()
        XCTAssertTrue(ui.scopePickerShown)
        ui.toggleScopePicker()
        XCTAssertFalse(ui.scopePickerShown)
    }

    func testTheScopePopoverMovesWithArrowsAndStopsAtTheEnds() {
        XCTAssertEqual(ScopePickerKeys.moved(0, by: .down, count: 4), 1)
        XCTAssertEqual(ScopePickerKeys.moved(3, by: .down, count: 4), 3, "no wrap: ↓ at the last choice stays")
        XCTAssertEqual(ScopePickerKeys.moved(0, by: .up, count: 4), 0)
        XCTAssertEqual(ScopePickerKeys.moved(2, by: .up, count: 4), 1)
        XCTAssertEqual(ScopePickerKeys.moved(9, by: .up, count: 4), 2, "a stale index is clamped to the last choice before moving")
        XCTAssertEqual(ScopePickerKeys.moved(0, by: .left, count: 4), 0, "← → do nothing in a vertical list")
        XCTAssertEqual(ScopePickerKeys.moved(0, by: .down, count: 0), 0)
        XCTAssertEqual(ScopePickerKeys.action(forKeyCode: 125), .move(.down))
        XCTAssertEqual(ScopePickerKeys.action(forKeyCode: 126), .move(.up))
        for code in [UInt16(36), 76, 49, 53] { XCTAssertEqual(ScopePickerKeys.action(forKeyCode: code), .close, "Return, Enter, Space and Esc close") }
        XCTAssertNil(ScopePickerKeys.action(forKeyCode: 123), "← is left to the app")
        // Review fix 5: a key with a modifier is some other command (⌘↑ is the top of the list, ⌥↓ a word), never the popover's.
        XCTAssertNil(ScopePickerKeys.action(forKeyCode: 125, modifiers: [.command]))
        XCTAssertNil(ScopePickerKeys.action(forKeyCode: 36, modifiers: [.control]))
        XCTAssertEqual(ScopePickerKeys.action(forKeyCode: 125, modifiers: [.numericPad, .function]), .move(.down), "arrow keys carry these flags themselves")
        XCTAssertEqual(ScopePickerKeys.action(forKeyCode: 49, modifiers: [], textIsFirstResponder: false), .close)
        XCTAssertNil(ScopePickerKeys.action(forKeyCode: 49, modifiers: [], textIsFirstResponder: true), "Space in the search field is a space")
        XCTAssertEqual(ScopePickerKeys.action(forKeyCode: 36, modifiers: [], textIsFirstResponder: true), .close, "Return still closes")
        XCTAssertNil(ScopePickerKeys.action(forKeyCode: 1), "a letter is left to the app")
        // Codex round 1, Low 4: while an input method is composing (marked text), Return and the arrows belong to the composition.
        XCTAssertNil(ScopePickerKeys.action(forKeyCode: 36, modifiers: [], textIsFirstResponder: true, composing: true))
        XCTAssertNil(ScopePickerKeys.action(forKeyCode: 125, modifiers: [], textIsFirstResponder: true, composing: true))
        XCTAssertEqual(ScopePickerKeys.action(forKeyCode: 53, modifiers: [], textIsFirstResponder: true, composing: true), .close, "Esc still closes the popover")
    }

    /// Codex round 2, Low: a monitor that is released without `stop()` (the view is gone) removes its notification observers in `deinit` too.
    func testTheScopeKeyMonitorRemovesItsObserversWhenItIsReleasedWithoutStop() {
        final class CountingCenter: NotificationCenter {
            var added = 0, removed = 0
            override func addObserver(forName name: NSNotification.Name?, object obj: Any?, queue: OperationQueue?, using block: @escaping @Sendable (Notification) -> Void) -> any NSObjectProtocol {
                added += 1
                return super.addObserver(forName: name, object: obj, queue: queue, using: block)
            }
            override func removeObserver(_ observer: Any) { removed += 1; super.removeObserver(observer) }
        }
        let center = CountingCenter()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        var monitor: ScopePickerKeyMonitor? = ScopePickerKeyMonitor(isShown: { true }, choices: { [] }, current: { .all }, choose: { _ in }, close: {}, board: window, center: center)
        XCTAssertEqual(center.added, 2, "app-resign and window-close observers")
        XCTAssertEqual(center.removed, 0)
        monitor = nil
        XCTAssertEqual(center.removed, 2, "deinit removes what init registered")
        monitor = ScopePickerKeyMonitor(isShown: { true }, choices: { [] }, current: { .all }, choose: { _ in }, close: {}, board: window, center: center)
        monitor?.stop()
        XCTAssertEqual(center.removed, 4, "stop removes them")
        monitor = nil
        XCTAssertEqual(center.removed, 4, "…and deinit after stop removes nothing twice")
    }

    /// Codex round 1, Low 4: the key monitor is installed once, handles only the board window's events, and is released by `stop()`, by the
    /// popover closing, by the app resigning active and by the board window closing — never twice.
    func testTheScopeKeyMonitorIsInstalledOnceAndReleasedOnEveryExitPath() throws {
        func key(_ code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        var chosen: [ServerScope] = []
        var closed = 0
        let scopes: [ServerScope] = [.all, .server(BoardModel.localDescriptorID)]
        var current = ServerScope.all
        let monitor = ScopePickerKeyMonitor(isShown: { true }, choices: { scopes }, current: { current }, choose: { chosen.append($0); current = $0 }, close: { closed += 1 },
                                            accepts: { _ in true }, board: nil)
        XCTAssertTrue(monitor.isInstalled)
        XCTAssertNil(monitor.handle(try key(125)), "↓ is consumed")
        XCTAssertEqual(chosen, [.server(BoardModel.localDescriptorID)])
        XCTAssertNil(monitor.handle(try key(36)))
        XCTAssertEqual(closed, 1)
        XCTAssertNotNil(monitor.handle(try key(0)), "a letter passes")
        monitor.stop()
        XCTAssertFalse(monitor.isInstalled)
        XCTAssertNotNil(monitor.handle(try key(125)), "after stop every key passes")
        XCTAssertEqual(chosen.count, 1)
        monitor.stop()
        XCTAssertFalse(monitor.isInstalled, "stopping twice is harmless")

        let other = ScopePickerKeyMonitor(isShown: { true }, choices: { scopes }, current: { current }, choose: { chosen.append($0) }, close: { closed += 1 },
                                          accepts: { _ in false }, board: nil)
        XCTAssertNotNil(other.handle(try key(125)), "an event of another window passes")
        XCTAssertEqual(chosen.count, 1)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertFalse(other.isInstalled, "the app resigning active releases the monitor")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        let bound = ScopePickerKeyMonitor(isShown: { true }, choices: { scopes }, current: { current }, choose: { _ in }, close: {}, board: window)
        XCTAssertTrue(bound.isInstalled)
        XCTAssertTrue(bound.accepts(window), "the board window's own events")
        XCTAssertFalse(bound.accepts(nil), "an event without a window")
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertFalse(bound.isInstalled, "the board window closing releases the monitor")
        let hidden = ScopePickerKeyMonitor(isShown: { false }, choices: { scopes }, current: { current }, choose: { chosen.append($0) }, close: { closed += 1 }, accepts: { _ in true }, board: nil)
        XCTAssertNotNil(hidden.handle(try key(125)), "with the popover closed nothing is taken")
        hidden.stop()
    }

    func testTheShortcutHelpListsEveryShortcutTheMenusHave() {
        let listed = ShortcutsHelpView.items.map(\.1)
        for shortcut in AppShortcut.allCases { XCTAssertTrue(listed.contains(shortcut.display), "\(shortcut.display) missing from the help list") }
        XCTAssertEqual(ShortcutsHelpView.items.count, listed.count)
    }
}
