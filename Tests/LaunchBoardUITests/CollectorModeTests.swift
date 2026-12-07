import XCTest
import Darwin
@testable import LaunchBoard
@testable import LaunchBoardCore

/// BoardModel against an in-process synthetic collector over the real Unix-socket IPC, in a private temp root.
/// No registration, no launchctl, no real definition folders, no network.
final class CollectorModeTests: XCTestCase {
    @MainActor
    func testCollectorIsTheOnlyLocalSourceAndStaysFreshAcrossTicks() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("lbui-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        XCTAssertEqual(mkdir(root.path, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "dev.launchboard.uitests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["\(MonitorFixture.domain)/dev.launchboard.fixture.busy"], forKey: FavoriteStore.legacyKey)

        let runtime = try CollectorRuntime(paths: CollectorPaths(root: root), interval: 0.2, observer: FixtureObserver(restartEvery: 1_000), sampler: FixtureSampler(), launchdSession: "Fixture")
        runtime.startSampling()
        defer { runtime.stop() }

        let model = BoardModel(preferences: defaults, demo: false, testCollectorRoot: root)
        XCTAssertNil(model.mode, "mode is decided by the first probe, not assumed")
        for _ in 0..<40 where model.localRows.first(where: { $0.metrics?.cpuPercent != nil }) == nil {
            model.tick()
            try await Task.sleep(for: .milliseconds(150))
        }
        XCTAssertEqual(model.mode, .collector)
        XCTAssertNil(model.error)
        let busy = try XCTUnwrap(model.localRows.first { $0.service.label == "dev.launchboard.fixture.busy" })
        XCTAssertTrue(busy.current)
        XCTAssertEqual(busy.metrics?.cpuPercent ?? 0, 50, accuracy: 10)
        XCTAssertNil(busy.service.path, "synthetic collector mode reads no real definition folders")
        XCTAssertNotNil(model.controlBlockReason(busy), "control is disabled in test collector mode")
        // Legacy favorite migrated to the collector's real server ID, legacy key untouched.
        let serverID = try XCTUnwrap(model.localHello?.server.serverID)
        XCTAssertTrue(busy.id.hasPrefix(serverID.description + "|"))
        XCTAssertTrue(model.isFavorite(busy))
        XCTAssertEqual(defaults.stringArray(forKey: FavoriteStore.legacyKey), ["\(MonitorFixture.domain)/dev.launchboard.fixture.busy"])

        // Collector goes away: no fallback to this app's own launchctl read; rows become last observation.
        runtime.stop()
        for _ in 0..<40 where model.localHealth == .ok {
            model.retry(BoardModel.localDescriptorID)
            model.tick()
            try await Task.sleep(for: .milliseconds(150))
        }
        XCTAssertEqual(model.mode, .collector)
        XCTAssertTrue(model.localHealth.needsAttention)
        XCTAssertFalse(model.localRows.contains { $0.current })
        XCTAssertTrue(model.localRows.allSatisfy { $0.metrics == nil }, "stale collector metrics are not shown as current")
    }
}
