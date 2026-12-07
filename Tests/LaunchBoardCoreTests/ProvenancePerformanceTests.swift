import XCTest
@testable import LaunchBoardCore

/// Opt-in measurement (`LAUNCH_BOARD_PERF_TEST=1`): scans this Mac's standard definition folders read-only, as the app and
/// collector do every tick, and prints only counts and durations. No launchctl call, no service control, no labels or paths printed.
final class ProvenancePerformanceTests: XCTestCase {
    /// Stands in for the scan before source classification: no file or signature lookups.
    struct NoLookups: ProvenanceInspecting {
        let home = "/nonexistent"
        func resolvingSymlinks(_ path: String) -> String { path }
        func exists(_ path: String) -> Bool { false }
        func fileStatus(_ path: String) -> FileStatus { .present }
        func appBundlePath(bundleIdentifier: String) -> String? { nil }
        func modificationDate(_ path: String) -> Date? { nil }
        func signature(_ path: String) -> CodeSignature { .unknown }
        func bundle(at path: String) -> AppBundleInfo? { nil }
        func appName(bundleIdentifier: String) -> String? { nil }
    }

    func testScanCostWithProvenance() throws {
        guard ProcessInfo.processInfo.environment["LAUNCH_BOARD_PERF_TEST"] == "1" else { throw XCTSkip("LAUNCH_BOARD_PERF_TEST=1 일 때만 실행") }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let domain = "gui/\(getuid())"
        let roots = ServiceLoader.standardRoots(domain: domain, home: home)
        func median(_ runs: Int, _ provider: () -> ProvenanceProvider) -> (ms: Double, services: [Service]) {
            var times: [Double] = []; var last: [Service] = []
            for _ in 0..<runs {
                let p = provider()
                let start = DispatchTime.now().uptimeNanoseconds
                last = ServiceLoader.scan(runtime: [:], domain: domain, roots: roots, provenance: p).services
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            return (times.sorted()[times.count / 2], last)
        }
        let baseline = median(7) { ProvenanceProvider(inspector: NoLookups()) }
        let cold = median(5) { ProvenanceProvider(inspector: SystemProvenanceInspector(home: home)) }
        let shared = ProvenanceProvider(inspector: SystemProvenanceInspector(home: home))
        _ = ServiceLoader.scan(runtime: [:], domain: domain, roots: roots, provenance: shared)
        let warm = median(7) { shared }
        var counts: [ServiceSourceKind: Int] = [:]
        for service in cold.services { counts[service.provenance.kind, default: 0] += 1 }
        print(String(format: "PERF definitions=%d baseline=%.1fms cold=%.1fms warm=%.1fms", cold.services.count, baseline.ms, cold.ms, warm.ms))
        print("PERF kinds " + ServiceSourceKind.allCases.map { "\($0.rawValue)=\(counts[$0] ?? 0)" }.joined(separator: " "))
        // With runtime from `launchctl list` (read-only) and SMAppService registration lookups, as the collector runs it.
        guard let listed = try? Shell.run("/bin/launchctl", ["list"]), listed.code == 0, let runtime = LaunchParser.parse(listed.output) else { return }
        let live = ProvenanceProvider(inspector: SystemProvenanceInspector(home: home), registrations: LaunchctlRegistrations())
        var start = DispatchTime.now().uptimeNanoseconds
        let first = ServiceLoader.scan(runtime: runtime, domain: domain, roots: roots, provenance: live).services
        let firstMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        start = DispatchTime.now().uptimeNanoseconds
        let second = ServiceLoader.scan(runtime: runtime, domain: domain, roots: roots, provenance: live).services
        let secondMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        var liveCounts: [ServiceSourceKind: Int] = [:]
        for service in first { liveCounts[service.provenance.kind, default: 0] += 1 }
        print(String(format: "PERF live services=%d registrationLookups=%d first=%.1fms second=%.1fms", first.count, live.registrationLookups, firstMs, secondMs))
        print("PERF live kinds " + ServiceSourceKind.allCases.map { "\($0.rawValue)=\(liveCounts[$0] ?? 0)" }.joined(separator: " "))
        var secondCounts: [ServiceSourceKind: Int] = [:]
        for service in second { secondCounts[service.provenance.kind, default: 0] += 1 }
        let deferredFirst = first.filter { $0.provenance.evidence.contains("다음 수집으로 미뤘습니다") }.count
        print("PERF live first-scan deferred=\(deferredFirst); second-scan kinds " + ServiceSourceKind.allCases.map { "\($0.rawValue)=\(secondCounts[$0] ?? 0)" }.joined(separator: " "))
    }
}
