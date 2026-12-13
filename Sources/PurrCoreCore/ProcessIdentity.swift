import Darwin
import Foundation

/// A PID alone is not stable, even during a single inspection.
struct ProcessIdentity: Equatable, Sendable {
    let pid: pid_t
    let uid: uid_t
    let seconds: UInt64
    let microseconds: UInt64

    init(pid: pid_t, uid: uid_t, seconds: UInt64, microseconds: UInt64) {
        self.pid = pid
        self.uid = uid
        self.seconds = seconds
        self.microseconds = microseconds
    }

    init?(_ info: proc_bsdinfo) {
        guard let pid = pid_t(exactly: info.pbi_pid), pid > 0,
              info.pbi_start_tvsec > 0, info.pbi_start_tvusec < 1_000_000 else { return nil }
        self.init(pid: pid, uid: info.pbi_uid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid) else { return nil }
        return info
    }

    static func current(_ pid: pid_t) -> Self? {
        bsdInfo(pid).flatMap(Self.init)
    }

    /// Resolve an owner without retaining its path, or attributing the observation to a newer PID.
    static func displayName(pid: pid_t, uid: uid_t?, observedAt: Date) -> String? {
        guard var info = bsdInfo(pid), let identity = Self(info),
              uid == nil || identity.uid == uid,
              Double(identity.seconds) + Double(identity.microseconds) / 1_000_000 <= observedAt.timeIntervalSince1970
        else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
        guard current(pid) == identity else { return nil }
        let name = withUnsafeBytes(of: &info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let comm = withUnsafeBytes(of: &info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let executable = name.isEmpty ? comm : name
        guard !executable.isEmpty, !executable.contains("/") else { return nil }
        let label = ProcessHumanizer().describe(executableName: executable, path: path).displayName
        guard !label.isEmpty, !label.contains("/"), label.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return label
    }
}
