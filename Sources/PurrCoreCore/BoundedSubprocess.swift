import Darwin
import Foundation

/// Never forward paths, arguments, or helper output from an unpacked archive to the UI.
package enum UpdateHelper {
    package enum Failure: Error, Equatable { case timeout, exited(Int32), unavailable }

    package static func run(_ executable: String, arguments: [String], timeout: TimeInterval = 180) throws {
        let status: Int32
        do {
            status = try BoundedSubprocess().capture(executable, arguments, timeout: timeout).status
        } catch BoundedSubprocess.Failure.timeout {
            throw Failure.timeout
        } catch {
            throw Failure.unavailable
        }
        guard status == 0 else { throw Failure.exited(status) }
    }
}

// A session owns its children. The launch lock closes the gap between checking
// cancellation and registering a new child; no later probe can outlive that gate.
final class BoundedSubprocess: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var child: Process?
    var cancelled: Bool { lock.withLock { stopped } }

    func cancel() {
        lock.withLock {
            stopped = true
            if let child, child.isRunning { child.terminate() }
        }
    }

    enum Failure: Error { case timeout, outputLimit, pipe }

    func capture(_ path: String, _ arguments: [String], timeout: TimeInterval, environment: [String: String]? = nil)
        throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process(), out = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        let handles = [out.fileHandleForReading, err.fileHandleForReading]
        var fds = handles.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        guard fds.allSatisfy({ fcntl($0.fd, F_SETFL, O_NONBLOCK) != -1 }) else { throw Failure.pipe }
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            try process.run()
            child = process
        }
        defer {
            lock.withLock { child = nil }
            if process.isRunning {
                process.terminate()
                // A faulty CLI may ignore SIGTERM. Give our own child a bounded
                // grace period on this worker, never on the main actor.
                let grace = ProcessInfo.processInfo.systemUptime + 0.15
                while process.isRunning && ProcessInfo.processInfo.systemUptime < grace { usleep(5_000) }
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            }
            handles.forEach { try? $0.close() }
        }

        // Drain both streams concurrently without readDataToEndOfFile or waitUntilExit:
        // a slow or malfunctioning CLI must not pin this worker on a full pipe.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while fds.contains(where: { $0.fd >= 0 }) || process.isRunning {
            guard !cancelled else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
            if poll(&fds, nfds_t(fds.count), 20) < 0 {
                if errno == EINTR { continue }
                throw Failure.pipe
            }
            for i in fds.indices where fds[i].revents != 0 {
                let n = read(fds[i].fd, &buffer, buffer.count)
                if n == 0 { fds[i].fd = -1 }
                else if n > 0 {
                    guard data[i].count + n <= (i == 0 ? 8 * 1024 * 1024 : 16 * 1024) else { throw Failure.outputLimit }
                    data[i].append(contentsOf: buffer.prefix(n))
                } else if errno != EAGAIN && errno != EINTR { throw Failure.pipe }
            }
        }
        guard !cancelled else { throw CancellationError() }
        return (process.terminationStatus, data[0], data[1])
    }
}
