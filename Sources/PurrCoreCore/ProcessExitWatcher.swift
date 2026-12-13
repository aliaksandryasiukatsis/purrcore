import Darwin
import Foundation

/// One main-queue owner serializes replacement, cancellation and exit delivery.
/// Use a run-loop descriptor so invalidating a watch closes its kqueue synchronously.
@MainActor
public final class ProcessExitWatcher {
    public enum Outcome: Sendable { case exited, unavailable }

    private final class Callback {
        let fire: @MainActor (CFFileDescriptor) -> Void
        init(_ fire: @escaping @MainActor (CFFileDescriptor) -> Void) { self.fire = fire }
    }

    private var handle: CFFileDescriptor?
    private let identity: (pid_t) -> ProcessIdentity?
    var descriptor: Int32? { handle.map(CFFileDescriptorGetNativeDescriptor) }

    public convenience init() {
        self.init(identity: ProcessIdentity.current)
    }

    init(identity: @escaping (pid_t) -> ProcessIdentity?) {
        self.identity = identity
    }

    deinit { if let handle { CFFileDescriptorInvalidate(handle) } }

    public func cancel() {
        if let handle { CFFileDescriptorInvalidate(handle) }
        handle = nil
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

        let callback = Callback { [weak self] reader in
            guard let self, self.handle === reader else { return }
            var event = kevent()
            var immediate = timespec()
            let count = kevent(fd, nil, 0, &event, 1, &immediate)
            if count == 0 || (count < 0 && errno == EINTR) {
                CFFileDescriptorEnableCallBacks(reader, kCFFileDescriptorReadCallBack)
                return
            }
            let exited = count == 1 && event.ident == UInt(pid) && event.filter == Int16(EVFILT_PROC)
                && event.flags & UInt16(EV_ERROR) == 0 && event.fflags & NOTE_EXIT != 0
            self.cancel()
            completion(exited ? .exited : .unavailable)
        }
        var context = CFFileDescriptorContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { Unmanaged<Callback>.fromOpaque($0!).retain().toOpaque() },
            release: { Unmanaged<Callback>.fromOpaque($0!).release() }, copyDescription: nil)
        let reader = withExtendedLifetime(callback) {
            CFFileDescriptorCreate(nil, fd, true, { reader, _, context in
                guard let reader, let context else { return }
                let callback = Unmanaged<Callback>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { callback.fire(reader) }
            }, &context)
        }
        guard let reader else { close(fd); return false }
        guard let source = CFFileDescriptorCreateRunLoopSource(nil, reader, 0) else {
            CFFileDescriptorInvalidate(reader)
            return false
        }
        handle = reader
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CFFileDescriptorEnableCallBacks(reader, kCFFileDescriptorReadCallBack)
        return true
    }
}
