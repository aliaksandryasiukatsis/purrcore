import Darwin
import XCTest
@testable import PurrCoreCore

final class ProcessExitWatcherTests: XCTestCase {
    /// Controlled child: stays alive until its own pipe closes, no timing assumptions.
    private func child(exit: Int32 = 0) throws -> (Process, FileHandle, ProcessGroupSample) {
        let child = Process()
        let input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "read line; exit \(exit)"]
        child.standardInput = input
        try child.run()
        addTeardownBlock {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        let id = try XCTUnwrap(ProcessIdentity.current(child.processIdentifier))
        let sample = ProcessGroupSample(groupKey: "test", displayName: "Child", explanation: "",
            category: .development, cpuPercent: 0, residentBytes: 0, processCount: 2,
            representativePID: id.pid, representativeStartSeconds: id.seconds,
            representativeStartMicroseconds: id.microseconds, canTerminate: true)
        return (child, input.fileHandleForWriting, sample)
    }

    @MainActor
    private func assertClosed(_ fd: Int32, file: StaticString = #filePath, line: UInt = #line) {
        let result = fcntl(fd, F_GETFD)
        let error = errno
        XCTAssertTrue(result == -1 && error == EBADF, "kqueue descriptor still open", file: file, line: line)
    }

    @MainActor
    func testNonzeroExitFiresOnceAndClosesDescriptor() async throws {
        let (process, input, sample) = try child(exit: 9)
        let watcher = ProcessExitWatcher()
        let done = expectation(description: "exit, not success")
        done.assertForOverFulfill = true
        XCTAssertTrue(watcher.watch(sample) { result in
            XCTAssertEqual(result, .exited)
            done.fulfill()
        })
        let fd = try XCTUnwrap(watcher.descriptor)
        XCTAssertEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
        try input.close()
        await fulfillment(of: [done], timeout: 3)
        assertClosed(fd)
        XCTAssertNil(watcher.descriptor)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 9)
    }

    @MainActor
    func testCancelIsIdempotentAndDoesNotSignalChild() async throws {
        let (process, input, sample) = try child()
        let watcher = ProcessExitWatcher()
        XCTAssertTrue(watcher.watch(sample) { _ in XCTFail("cancelled watch fired") })
        let fd = try XCTUnwrap(watcher.descriptor)
        watcher.cancel()
        watcher.cancel()
        assertClosed(fd)
        XCTAssertTrue(process.isRunning)
        try input.close()
        process.waitUntilExit()
        XCTAssertFalse(watcher.watch(sample) { _ in XCTFail("dead PID") })
        XCTAssertNil(watcher.descriptor)
    }

    @MainActor
    func testReplacementAndDeinitReleaseOldSources() async throws {
        let (_, firstInput, first) = try child()
        let (_, secondInput, second) = try child()
        var watcher: ProcessExitWatcher? = ProcessExitWatcher()
        XCTAssertTrue(watcher!.watch(first) { _ in XCTFail("old watch") })
        let firstFD = try XCTUnwrap(watcher?.descriptor)
        XCTAssertTrue(watcher!.watch(second) { _ in XCTFail("deallocated watch") })
        let secondFD = try XCTUnwrap(watcher?.descriptor)
        try firstInput.close()
        // Synchronous release allows immediate reuse of the old descriptor number.
        if firstFD != secondFD { assertClosed(firstFD) }
        XCTAssertNotEqual(fcntl(secondFD, F_GETFD), -1)
        watcher = nil
        assertClosed(secondFD)
        try secondInput.close()
    }

    @MainActor
    func testReplacedPendingExitCannotNotifyOrDisarmReplacement() async throws {
        let (oldProcess, firstInput, first) = try child()
        let (_, secondInput, second) = try child()
        let watcher = ProcessExitWatcher()
        let done = expectation(description: "only the replacement exits")
        done.assertForOverFulfill = true
        XCTAssertTrue(watcher.watch(first) { _ in XCTFail("stale exit") })
        try firstInput.close()
        // Let the event become pending without spinning the main run loop.
        for _ in 0..<1000 {
            if ProcessIdentity.current(oldProcess.processIdentifier) == nil { break }
            usleep(1_000)
        }
        XCTAssertTrue(watcher.watch(second) { result in
            XCTAssertEqual(result, .exited)
            done.fulfill()
        })
        try secondInput.close()
        await fulfillment(of: [done], timeout: 3)
        XCTAssertNil(watcher.descriptor)
    }

    @MainActor
    func testIdentityChangeEitherSideOfRegistrationFailsClosed() async throws {
        let (process, _, sample) = try child()
        let id = try XCTUnwrap(ProcessIdentity.current(process.processIdentifier))
        let mismatches: [ProcessIdentity?] = [
            nil,
            .init(pid: id.pid + 1, uid: id.uid, seconds: id.seconds, microseconds: id.microseconds),
            .init(pid: id.pid, uid: id.uid &+ 1, seconds: id.seconds, microseconds: id.microseconds),
            .init(pid: id.pid, uid: id.uid, seconds: id.seconds + 1, microseconds: id.microseconds),
            .init(pid: id.pid, uid: id.uid, seconds: id.seconds, microseconds: id.microseconds ^ 1)
        ]
        for wrong in mismatches {
            for failAt in 1...2 {
                var checks = 0
                let watcher = ProcessExitWatcher(identity: { _ in
                    checks += 1
                    return checks == failAt ? wrong : id
                })
                XCTAssertFalse(watcher.watch(sample) { _ in XCTFail("unverified watch fired") })
                XCTAssertEqual(checks, failAt)
                XCTAssertNil(watcher.descriptor)
            }
        }
        let unavailable = ProcessGroupSample(groupKey: "history", displayName: "", explanation: "",
            category: .other, cpuPercent: 0, residentBytes: 0, processCount: 1,
            representativePID: id.pid, representativeStartSeconds: id.seconds, canTerminate: true)
        XCTAssertFalse(ProcessExitWatcher().watch(unavailable) { _ in XCTFail("incomplete birth") })
    }
}
