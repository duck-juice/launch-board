import Foundation
import Darwin
import LaunchBoardCore

// launchboard-collector: the per-user LaunchAgent. One sample loop, one SQLite writer, one private socket.
// Usage: launchboard-collector [--root DIR] [--interval SECONDS] [--fixture]
//   --root      data root (default ~/Library/Application Support/LaunchBoard); socket at ROOT/run/collector.sock when it fits
//   --fixture   synthetic services only (no launchctl, no process inspection); for tests and UI development
//   --interval  sample interval, default 10 s (fixture allows >= 0.1, real collection >= 1)
// SIGTERM/SIGINT: stop sampling, close the socket (removing only the socket it bound), close the store, exit 0.

signal(SIGPIPE, SIG_IGN)
setvbuf(stderr, nil, _IONBF, 0)

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("launchboard-collector: " + message + "\n").utf8))
    exit(code)
}

var root: URL?
var interval: TimeInterval = 10
var fixture = false
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--root":
        guard let value = arguments.popFirst(), value.hasPrefix("/") else { fail("--root에는 절대 경로가 필요합니다.", code: 64) }
        root = URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
    case "--interval":
        guard let value = arguments.popFirst(), let seconds = TimeInterval(value), seconds.isFinite else { fail("--interval 값이 올바르지 않습니다.", code: 64) }
        interval = seconds
    case "--fixture": fixture = true
    case "--help", "-h":
        print("usage: launchboard-collector [--root DIR] [--interval SECONDS] [--fixture]"); exit(0)
    default: fail("알 수 없는 인자: \(argument)", code: 64)
    }
}
guard interval <= 3_600, interval >= (fixture ? 0.1 : 1) else { fail("--interval 범위를 벗어났습니다.", code: 64) }

let paths: CollectorPaths
do { paths = try root.map { CollectorPaths(root: $0) } ?? CollectorPaths.standard() } catch { fail(error.localizedDescription) }

let runtime: CollectorRuntime
do {
    if fixture {
        runtime = try CollectorRuntime(paths: paths, interval: interval, observer: FixtureObserver(), sampler: FixtureSampler(), launchdSession: "Fixture", displayIdentity: .fixture)
    } else {
        runtime = try CollectorRuntime(paths: paths, interval: interval)
    }
} catch {
    fail((error as? LocalizedError)?.errorDescription ?? "수집기를 시작하지 못했습니다.", code: (error as? CollectorSetupError) == .alreadyRunning ? 75 : 1)
}

/// Outside top-level code so the handlers are not main-actor isolated; they run on their own queue.
enum Shutdown {
    static func install(_ runtime: CollectorRuntime) -> [DispatchSourceSignal] {
        let queue = DispatchQueue(label: "launchboard.collector.signals")
        return [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { @Sendable in
                runtime.stop()
                exit(0)
            }
            source.resume()
            return source
        }
    }
}
let sources = Shutdown.install(runtime)
runtime.startSampling()
FileHandle.standardError.write(Data("launchboard-collector: 시작 · socket \(paths.socket.path)\(fixture ? " · fixture" : "")\n".utf8))
withExtendedLifetime(sources) { dispatchMain() }
