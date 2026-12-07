import XCTest
@testable import LaunchBoardCore

final class CollectorMemoryTests: XCTestCase {
    /// An explicit autoreleased object makes lifetime observable without a flaky RSS threshold.
    private final class ReleaseProbe: NSObject {
        let released: DispatchSemaphore
        init(released: DispatchSemaphore) { self.released = released }
        deinit { released.signal() }
    }

    private final class Observer: ServiceObserving, @unchecked Sendable {
        let released = DispatchSemaphore(value: 0)
        let fails: Bool
        init(fails: Bool) { self.fails = fails }
        func observe() throws -> ObservedServices {
            // Transfer one retain to the current thread's autorelease pool.
            _ = Unmanaged.passRetained(ReleaseProbe(released: released)).autorelease()
            if fails { throw ObservationError.launchctl }
            return ObservedServices(services: [runningService("memory-fixture", pid: 3)])
        }
    }

    private func checkReleaseBeforeNextTick(fails: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let observer = Observer(fails: fails)
        // The next tick is a minute away. Cleanup must happen before that wait or thread shutdown.
        let engine = CollectorEngine(identity: testIdentity(), session: testSession(interval: 60),
                                     observer: observer, sampler: ScriptedSampler(), storeOpener: nil)
        engine.start()
        defer { engine.stop() }
        XCTAssertEqual(observer.released.wait(timeout: .now() + 2), .success,
                       "A completed tick must release temporary objects before the idle wait", file: file, line: line)
        let snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.sequence, 1, file: file, line: line)
        XCTAssertEqual(snapshot.collection.state, fails ? .failed : .ok, file: file, line: line)
        XCTAssertEqual(snapshot.services.map(\.label), fails ? [] : ["memory-fixture"], file: file, line: line)
    }

    func testSuccessfulTickReleasesTemporaryObjectsBeforeWaiting() {
        checkReleaseBeforeNextTick(fails: false)
    }

    func testFailedTickReleasesTemporaryObjectsBeforeWaiting() {
        checkReleaseBeforeNextTick(fails: true)
    }
}
