import Darwin
import Dispatch

/// One main-queue owner serializes replacement, cancellation and exit delivery.
@MainActor
public final class ProcessExitWatcher {
    public enum Outcome: Sendable { case exited, unavailable }

    private var source: DispatchSourceRead?
    private let identity: (pid_t) -> ProcessIdentity?
    private let didClose: ((Int32, Int32) -> Void)?
    var descriptor: Int32? { source.map { Int32($0.handle) } }

    public convenience init() {
        self.init(identity: ProcessIdentity.current)
    }

    init(identity: @escaping (pid_t) -> ProcessIdentity?, didClose: ((Int32, Int32) -> Void)? = nil) {
        self.identity = identity
        self.didClose = didClose
    }

    deinit { source?.cancel() }

    public func cancel() {
        source?.cancel()
        source = nil
    }

    @discardableResult
    public func watch(_ sample: ProcessGroupSample, completion: @escaping (Outcome) -> Void) -> Bool {
        cancel()
        // SystemSampler only supplies live representatives owned by getuid().
        guard sample.canTerminate, let pid = sample.representativePID, pid > 1, pid != getpid(),
              let seconds = sample.representativeStartSeconds, seconds > 0,
              let micros = sample.representativeStartMicroseconds, micros < 1_000_000 else { return false }
        let expected = ProcessIdentity(pid: pid, uid: getuid(), seconds: seconds, microseconds: micros)
        guard identity(pid) == expected else { return false }

        let fd = kqueue()
        guard fd >= 0 else { return false }
        var registration = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC),
                                  flags: UInt16(EV_ADD | EV_ONESHOT), fflags: NOTE_EXIT, data: 0, udata: nil)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1,
              kevent(fd, &registration, 1, nil, 0, nil) == 0,
              identity(pid) == expected else {
            close(fd)
            return false
        }

        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        var outcome: Outcome?
        reader.setEventHandler { [weak self, weak reader] in
            guard let self, let reader, self.source === reader else { return }
            var event = kevent()
            var immediate = timespec()
            var count: Int32
            repeat {
                count = kevent(fd, nil, 0, &event, 1, &immediate)
            } while count < 0 && errno == EINTR
            guard count != 0 else { return }
            let exited = count == 1 && event.ident == UInt(pid) && event.filter == Int16(EVFILT_PROC)
                && event.flags & UInt16(EV_ERROR) == 0 && event.fflags & NOTE_EXIT != 0
            outcome = exited ? .exited : .unavailable
            reader.cancel()
        }
        // Only this handler owns the armed fd. Dispatch has stopped monitoring it
        // and the event handler has returned, even on replacement or deinit.
        reader.setCancelHandler { [weak self, weak reader, didClose] in
            let status = close(fd)
            didClose?(fd, status)
            guard let self, let reader, self.source === reader, let outcome else { return }
            self.source = nil
            completion(outcome)
        }
        source = reader
        reader.activate()
        return true
    }
}
