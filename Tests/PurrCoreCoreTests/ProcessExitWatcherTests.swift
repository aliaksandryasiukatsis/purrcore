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

    // Check at the actual close boundary. After an await, XCTest or another
    // thread may already have allocated an unrelated file with the same number.
    private func assertClosed(_ fd: Int32, status: Int32, file: StaticString = #filePath, line: UInt = #line) {
        let result = fcntl(fd, F_GETFD)
        let error = errno
        XCTAssertEqual(status, 0, "close(\(fd)) failed", file: file, line: line)
        XCTAssertTrue(result == -1 && error == EBADF, "kqueue fd \(fd) still open", file: file, line: line)
    }

    @MainActor
    func testNonzeroExitFiresOnceAndClosesDescriptor() async throws {
        let (process, input, sample) = try child(exit: 9)
        var closed: [Int32] = []
        let watcher = ProcessExitWatcher(identity: ProcessIdentity.current) { fd, status in
            self.assertClosed(fd, status: status)
            closed.append(fd)
        }
        let done = expectation(description: "exit, not success")
        done.assertForOverFulfill = true
        XCTAssertTrue(watcher.watch(sample) { result in
            XCTAssertEqual(closed.count, 1, "completion must follow physical close")
            XCTAssertEqual(result, .exited)
            done.fulfill()
        })
        let fd = try XCTUnwrap(watcher.descriptor)
        let flags = fcntl(fd, F_GETFD)
        XCTAssertNotEqual(flags, -1)
        XCTAssertEqual(flags & FD_CLOEXEC, FD_CLOEXEC)
        try input.close()
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(closed, [fd])
        XCTAssertNil(watcher.descriptor)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 9)
    }

    @MainActor
    func testCancelIsIdempotentAndDoesNotSignalChild() async throws {
        let (process, input, sample) = try child()
        let closed = expectation(description: "cancel closes once")
        closed.assertForOverFulfill = true
        var closedFD: Int32?
        let watcher = ProcessExitWatcher(identity: ProcessIdentity.current) { fd, status in
            self.assertClosed(fd, status: status)
            closedFD = fd
            closed.fulfill()
        }
        XCTAssertTrue(watcher.watch(sample) { _ in XCTFail("cancelled watch fired") })
        let fd = try XCTUnwrap(watcher.descriptor)
        watcher.cancel()
        watcher.cancel()
        XCTAssertNil(watcher.descriptor)
        await fulfillment(of: [closed], timeout: 3)
        XCTAssertEqual(closedFD, fd)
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
        let replaced = expectation(description: "replacement closes first kqueue")
        let released = expectation(description: "deinit closes second kqueue")
        var closed: [Int32] = []
        var watcher: ProcessExitWatcher? = ProcessExitWatcher(identity: ProcessIdentity.current) { fd, status in
            self.assertClosed(fd, status: status)
            closed.append(fd)
            (closed.count == 1 ? replaced : released).fulfill()
        }
        XCTAssertTrue(watcher!.watch(first) { _ in XCTFail("old watch") })
        let firstFD = try XCTUnwrap(watcher?.descriptor)
        XCTAssertTrue(watcher!.watch(second) { _ in XCTFail("deallocated watch") })
        let secondFD = try XCTUnwrap(watcher?.descriptor)
        try firstInput.close()
        await fulfillment(of: [replaced], timeout: 3)
        XCTAssertEqual(closed, [firstFD])
        XCTAssertNotEqual(fcntl(secondFD, F_GETFD), -1)
        watcher = nil
        await fulfillment(of: [released], timeout: 3)
        XCTAssertEqual(closed, [firstFD, secondFD])
        try secondInput.close()
    }

    @MainActor
    func testRapidReplacementClosesEveryKqueueEvenAfterDeinit() async throws {
        let (_, _, sample) = try child()
        let drained = expectation(description: "all cancellation handlers ran")
        drained.expectedFulfillmentCount = 12
        drained.assertForOverFulfill = true
        var closed: [Int32] = []
        var watcher: ProcessExitWatcher? = ProcessExitWatcher(identity: ProcessIdentity.current) { fd, status in
            self.assertClosed(fd, status: status)
            closed.append(fd)
            drained.fulfill()
        }
        // Do not yield the main queue between registrations. Every old source
        // must close its own fd even though the watcher is already gone.
        var armed: [Int32] = []
        for _ in 0..<drained.expectedFulfillmentCount {
            XCTAssertTrue(watcher!.watch(sample) { _ in XCTFail("cancelled watch fired") })
            armed.append(try XCTUnwrap(watcher?.descriptor))
        }
        watcher = nil
        await fulfillment(of: [drained], timeout: 3)
        XCTAssertEqual(closed.sorted(), armed.sorted())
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
