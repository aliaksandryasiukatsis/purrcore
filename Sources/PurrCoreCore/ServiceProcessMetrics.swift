import Darwin
import Foundation

enum ServiceProcessMetrics {
    static func matchesIdentity(_ expected: ServiceProcess) -> Bool {
        NetworkServicesInspector.matchesIdentity(expected)
    }

    struct Sample: Sendable {
        var memoryBytes: UInt64?
        var cpuTimeSeconds: Double?
        var establishedConnections: Int?
        var bound: Set<ServiceSocketKey> = []
    }

    /// Measures the whole process, not the selected listener. No external commands.
    static func fast(_ expected: ServiceProcess, cancelled: () -> Bool) -> Sample {
        guard !cancelled(), let pid = expected.pid, matchesIdentity(expected) else { return Sample() }
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        var bound = Set<ServiceSocketKey>()
        let connections = established(pid, verifyBindings: expected.cwdSuffix != nil, bound: &bound, cancelled: cancelled)
        guard !cancelled(), matchesIdentity(expected) else { return Sample() }
        let cpuSeconds: Double?
        if status == 0 {
            let (ticks, overflow) = usage.ri_user_time.addingReportingOverflow(usage.ri_system_time)
            cpuSeconds = overflow ? nil : machTicksToSeconds(ticks)
        } else {
            cpuSeconds = nil
        }
        return Sample(memoryBytes: status == 0 ? usage.ri_phys_footprint : nil, cpuTimeSeconds: cpuSeconds,
                      establishedConnections: connections, bound: bound)
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func machTicksToSeconds(_ ticks: UInt64) -> Double? {
        guard timebase.denom != 0 else { return nil }
        return Double(ticks) * (Double(timebase.numer) / Double(timebase.denom)) / 1_000_000_000.0
    }

    private static func established(_ pid: Int32, verifyBindings: Bool, bound: inout Set<ServiceSocketKey>,
                                    cancelled: () -> Bool) -> Int? {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: .init(), count: Int(needed) / stride + 32)
        let bytes = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard bytes > 0, Int(bytes) < fds.count * stride else { return nil }
        var sockets: Set<UInt64> = []
        for fd in fds.prefix(Int(bytes) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            guard !cancelled() else { return nil }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else {
                if errno == EBADF || errno == ENOENT { continue } // closed since the list was read
                return nil
            }
            // Reuse the existing FD pass; netstat's last-accessor PID alone cannot prove ownership.
            if verifyBindings, let row = NetworkServicesInspector.nativeSocket(info.psi, tcp: true, udp: true) {
                bound.insert(row.socketKey)
            }
            guard info.psi.soi_kind == SOCKINFO_TCP, info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_ESTABLISHED else { continue }
            let key = info.psi.soi_so != 0 ? info.psi.soi_so : info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_gencnt
            guard key != 0 else { return nil }
            sockets.insert(key)
        }
        return sockets.count
    }

    /// nettop -P -L 1 -x -J bytes_in,bytes_out; preserve only PID and integer counters.
    /// A valid header without process observations yields an empty dictionary; no header yields nil.
    static func parseNettop(_ output: String) -> [Int32: ServiceTraffic]? {
        var lines = output.split(whereSeparator: \.isNewline).makeIterator()
        guard let header = lines.next() else { return nil }
        var columns = header.split(separator: ",", omittingEmptySubsequences: false)
        if columns.last == "" { columns.removeLast() }
        guard columns.count == 3, columns[0].isEmpty,
              let inbound = columns.firstIndex(of: "bytes_in"), let outbound = columns.firstIndex(of: "bytes_out") else { return nil }
        var result: [Int32: ServiceTraffic] = [:]
        while let line = lines.next() {
            var tail = line[...]
            if tail.last == "," { tail = tail.dropLast() }
            // Read counters from the end: Darwin process names can include commas or dots.
            guard let last = tail.lastIndex(of: ","), let previous = tail[..<last].lastIndex(of: ",") else { continue }
            let label = tail[..<previous]
            guard let dot = label.lastIndex(of: "."), dot != label.startIndex else { continue }
            let pidField = label[label.index(after: dot)...]
            let a = tail[tail.index(after: previous)..<last], b = tail[tail.index(after: last)...]
            guard [pidField, a, b].allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let pid = Int32(pidField), pid > 0, let first = UInt64(a), let second = UInt64(b) else { continue }
            result[pid] = .init(bytesIn: inbound == 1 ? first : second, bytesOut: outbound == 2 ? second : first)
        }
        return result
    }
}
