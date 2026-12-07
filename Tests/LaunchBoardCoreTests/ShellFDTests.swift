import XCTest
import Darwin
@testable import LaunchBoardCore

/// `Shell.run` must hand back every pipe fd on every path. The collector calls it from one long-lived sample-loop Thread whose
/// autorelease pool never drains, so a FileHandle that only its deinit would close stays open for the life of the process:
/// one read-end fd per call, until the 2,560-fd soft limit stops `Pipe()` after about 3.5 hours.
/// The read end is closed by its reader alone (never by the calling thread), so a cancelled call gives it back within a poll interval.
final class ShellFDTests: XCTestCase {
    private struct FDMeasurementError: Error, CustomStringConvertible {
        let description: String
    }
    /// Open pipe fds of this process (`proc_pidinfo`, not `lsof`). The nil-buffer probe only estimates the size, so the byte count of the
    /// second call says how many entries are real; a full buffer is grown and re-read. A failed measurement throws instead of reading as "no pipes".
    private static func pipeFDs() throws -> Set<Int32> {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let estimate = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { throw FDMeasurementError(description: "proc_pidinfo(PROC_PIDLISTFDS) 크기 조회 실패 (반환 \(estimate), errno \(errno))") }
        var capacity = Int(estimate) / stride + 32
        while true {
            var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            let bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &entries, Int32(capacity * stride))
            guard bytes > 0 else { throw FDMeasurementError(description: "proc_pidinfo(PROC_PIDLISTFDS) 조회 실패 (반환 \(bytes), errno \(errno))") }
            if Int(bytes) >= capacity * stride { capacity *= 2; continue }
            return Set(entries.prefix(Int(bytes) / stride).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_PIPE) }.map(\.proc_fd))
        }
    }
    private static func ends(of fds: Set<Int32>) -> String {
        var read = 0, write = 0, other = 0
        for fd in fds {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0 else { continue }
            switch flags & O_ACCMODE { case O_RDONLY: read += 1; case O_WRONLY: write += 1; default: other += 1 }
        }
        return "읽기 끝 \(read) · 쓰기 끝 \(write) · 기타 \(other)"
    }
    /// Runs `body` `calls` times and asserts the process holds no more pipe fds afterwards. A reader still unwinding gets a few seconds to let go.
    private func assertNoFDGrowth(_ label: String, calls: Int, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) throws {
        let before = try Self.pipeFDs()
        for _ in 0..<calls { try body() }
        var after = try Self.pipeFDs()
        let deadline = Date().addingTimeInterval(5)
        while after.count > before.count, Date() < deadline { Thread.sleep(forTimeInterval: 0.1); after = try Self.pipeFDs() }
        let grown = after.count - before.count
        FileHandle.standardError.write(Data(("ShellFD \(label): 호출 \(calls)회 · 파이프 fd \(before.count) → \(after.count) (\(grown >= 0 ? "+" : "")\(grown)) · 남은 fd: \(Self.ends(of: after.subtracting(before)))\n").utf8))
        XCTAssertLessThanOrEqual(after.count, before.count, "\(label): \(calls)회 호출 뒤 파이프 fd가 \(grown)개 늘었습니다 (\(Self.ends(of: after.subtracting(before))))", file: file, line: line)
    }
    private func message(_ error: Error) -> String? { (error as? BoardError)?.errorDescription }
    private static func seconds(since start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }

    /// `sh` exits at once but a background `sleep` keeps the write end open far longer than any cap below, and its pid is appended to a file so the
    /// test can end every one of them instead of leaving them behind. Pass the file as `$0`.
    private static let grandchild = "sleep 8 & echo $! >> \"$0\"; echo hi"
    private func makeGrandchildPIDFile() throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ShellFDTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("pid").path
        addTeardownBlock {
            for line in ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n") { if let pid = Int32(line) { kill(pid, SIGKILL) } }
            try? FileManager.default.removeItem(at: directory)
        }
        return path
    }

    func testSuccessfulRunsReturnEveryPipeFD() throws {
        try assertNoFDGrowth("run(timeout:) 성공", calls: 200) { XCTAssertEqual((try? Shell.run("/bin/echo", ["x"]))?.output, "x\n") }
        try assertNoFDGrowth("run(within:) 성공", calls: 200) { XCTAssertEqual((try? Shell.run("/bin/echo", ["x"], within: 5))?.output, "x\n") }
    }
    func testTimedOutRunsReturnEveryPipeFD() throws {
        try assertNoFDGrowth("run(timeout:) 타임아웃", calls: 20) {
            XCTAssertThrowsError(try Shell.run("/bin/sleep", ["3"], timeout: 0.05)) { XCTAssertEqual(self.message($0), "명령 실행 시간 초과") }
        }
        try assertNoFDGrowth("run(within:) 타임아웃", calls: 20) {
            XCTAssertThrowsError(try Shell.run("/bin/sleep", ["3"], within: 0.05)) { XCTAssertEqual(self.message($0), "명령 실행 시간 초과") }
        }
    }
    func testFailedLaunchesReturnEveryPipeFD() throws {
        try assertNoFDGrowth("run(timeout:) 실행 실패", calls: 20) { XCTAssertThrowsError(try Shell.run("/nonexistent/launchboard-fd-test", [], timeout: 1)) }
        try assertNoFDGrowth("run(within:) 실행 실패", calls: 20) { XCTAssertThrowsError(try Shell.run("/nonexistent/launchboard-fd-test", [], within: 1)) }
    }
    /// 2 MB is far beyond the 64 KB pipe buffer, so a reader that is not draining concurrently would deadlock. The 20 s per call is only a
    /// watchdog for such a deadlock; what is asserted is that the output arrives complete.
    func testLargeOutputArrivesCompleteWithoutDeadlock() throws {
        let command = "head -c 2000000 /dev/zero | tr '\\0' x"
        let expected = String(repeating: "x", count: 2_000_000)
        let viaTimeout = try Shell.run("/bin/sh", ["-c", command], timeout: 20)
        let viaWithin = try Shell.run("/bin/sh", ["-c", command], within: 20)
        XCTAssertEqual(viaTimeout.code, 0); XCTAssertEqual(viaWithin.code, 0)
        XCTAssertTrue(viaTimeout.output == expected, "run(timeout:) 출력 \(viaTimeout.output.utf8.count) 바이트")
        XCTAssertTrue(viaWithin.output == expected, "run(within:) 출력 \(viaWithin.output.utf8.count) 바이트")
    }
    /// The grandchild lives 8 s, so a caller that waited for it would take at least 8 s; each cap below (2 s output wait for `timeout:`, the single
    /// deadline for `within:`) must end the call long before that. The 6 s bound leaves room for a loaded machine without being able to pass by waiting.
    func testGrandchildHoldingThePipeDoesNotBlockTheCaller() throws {
        let pidFile = try makeGrandchildPIDFile()
        var start = DispatchTime.now().uptimeNanoseconds
        XCTAssertThrowsError(try Shell.run("/bin/sh", ["-c", Self.grandchild, pidFile], timeout: 10)) { XCTAssertEqual(self.message($0), "명령 출력 읽기 시간 초과") }
        XCTAssertLessThan(Self.seconds(since: start), 6.0, "run(timeout:)이 손자 프로세스를 기다렸습니다")
        start = DispatchTime.now().uptimeNanoseconds
        XCTAssertThrowsError(try Shell.run("/bin/sh", ["-c", Self.grandchild, pidFile], within: 1)) { XCTAssertEqual(self.message($0), "명령 출력 읽기 시간 초과") }
        XCTAssertLessThan(Self.seconds(since: start), 6.0, "run(within:)이 손자 프로세스를 기다렸습니다")
        try assertNoFDGrowth("손자 프로세스", calls: 2) { _ = try? Shell.run("/bin/sh", ["-c", Self.grandchild, pidFile], within: 0.5) }
    }
    /// A cancelled call must give its read end back soon after it throws, with the grandchild still holding the write end: the reader notices
    /// the cancel at its next poll (50 ms) and closes the fd itself. One second is twenty poll intervals of slack.
    func testCancelledReaderClosesItsReadEndPromptly() throws {
        let pidFile = try makeGrandchildPIDFile()
        let calls: [(String, () throws -> CommandResult)] = [
            ("run(timeout:)", { try Shell.run("/bin/sh", ["-c", Self.grandchild, pidFile], timeout: 10) }),
            ("run(within:)", { try Shell.run("/bin/sh", ["-c", Self.grandchild, pidFile], within: 1) }),
        ]
        for (label, call) in calls {
            let before = try Self.pipeFDs()
            XCTAssertThrowsError(try call()) { XCTAssertEqual(self.message($0), "명령 출력 읽기 시간 초과", label) }
            let thrown = DispatchTime.now().uptimeNanoseconds
            var after = try Self.pipeFDs()
            while after.count > before.count, Self.seconds(since: thrown) < 1.0 { Thread.sleep(forTimeInterval: 0.01); after = try Self.pipeFDs() }
            let waited = Self.seconds(since: thrown)
            FileHandle.standardError.write(Data("ShellFD \(label) 취소 뒤 읽기 끝 반환: \(String(format: "%.0f", waited * 1000)) ms · 파이프 fd \(before.count) → \(after.count) · 남은 fd: \(Self.ends(of: after.subtracting(before)))\n".utf8))
            XCTAssertLessThanOrEqual(after.count, before.count, "\(label): 취소 뒤 1초 안에 읽기 끝이 닫히지 않았습니다 (\(Self.ends(of: after.subtracting(before))))")
        }
    }
    /// A chatty background subshell keeps the write end busy, so the cancelled reader of the timed-out call is still reading when the next call
    /// creates its Pipe. The cancelled reader must neither read from nor steal bytes of the next call's pipe (its fd stays open until the
    /// reader itself closes it, so the next Pipe cannot be given the same number in between).
    func testNextCallKeepsItsOutputAfterAnEarlierReaderWasCancelledMidRead() throws {
        let chatty = "(i=0; while [ $i -lt 60 ]; do echo old-$i; i=$((i+1)); sleep 0.005; done) & echo hi"
        let expected = String(repeating: "x", count: 100_000)
        for i in 0..<25 {
            XCTAssertThrowsError(try Shell.run("/bin/sh", ["-c", chatty], within: [0.01, 0.03, 0.06, 0.1, 0.2][i % 5]))
            let next = try Shell.run("/bin/sh", ["-c", "head -c 100000 /dev/zero | tr '\\0' x"], within: 10)
            XCTAssertTrue(next.output == expected && next.code == 0, "반복 \(i): 다음 호출 출력 \(next.output.utf8.count) / 100000 바이트")
        }
    }
    func testExitCodeAndMergedOutputAreUnchanged() throws {
        let command = "echo out; echo err 1>&2; exit 3"
        for result in [try Shell.run("/bin/sh", ["-c", command], timeout: 5), try Shell.run("/bin/sh", ["-c", command], within: 5)] {
            XCTAssertEqual(result.code, 3)
            XCTAssertTrue(result.output.contains("out") && result.output.contains("err"), result.output)
        }
    }
}
