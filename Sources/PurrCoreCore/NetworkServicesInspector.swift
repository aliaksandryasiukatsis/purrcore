import Darwin
import Foundation

public enum ServiceSocketKind: String, Sendable { case tcpListener, udpBound }
public enum ServiceFamily: String, Sendable { case ipv4, ipv6, dual }
public enum ServiceBinding: Hashable, Sendable { case loopback, all(ServiceFamily), tailscale, interface(String), address }
public enum ServiceProbeState: Sendable {
    case available, userOnly, denied, failed, notRequested
    public var isUsable: Bool { self == .available || self == .userOnly }
}
public enum ServiceFirewall: Sendable { case enabled, disabled, unavailable }
public enum ServiceTailscaleState: Sendable { case running, stopped, notInstalled, unsupported, failed }
public enum ServiceRouteState: Sendable { case available, noRoutes, notRequested, unsupported, failed }
public enum ServiceRouteKind: String, Sendable { case funnel, serve, cloudflare, sshRemote, sshLocal, sshDynamic, agent }

public struct ServiceEndpoint: Hashable, Sendable {
    public let host: String
    public let port: Int
    public var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

public struct ServiceRoute: Hashable, Sendable, CustomReflectable {
    public let kind: ServiceRouteKind
    public var frontendPort: Int? = nil
    public var target: ServiceEndpoint? = nil
    /// Matched listening socket for this route's localhost target, when resolved from the snapshot.
    public internal(set) var matchedLocalEndpoint: ServiceEndpoint? = nil
    public internal(set) var ambiguousLocalTarget = false
    public internal(set) var sharedLocalEndpoint = false
    public var browserURL: URL? = nil
    /// Frontend only, retained in memory for an explicitly requested HTTPS check.
    /// Never display, log, or copy this address as part of normal route inspection.
    public var probeURL: URL? = nil

    public var customMirror: Mirror {
        Mirror(self, children: ["kind": kind, "frontendPort": frontendPort as Any,
                                "target": target as Any, "browserURL": browserURL as Any], displayStyle: .struct)
    }

    /// Build a root-only HTTPS origin from the configured DNS name. Reject literals
    /// and legacy numeric address forms rather than letting a URL parser reinterpret them.
    public static func httpsProbeURL(host: String, port: Int = 443) -> URL? {
        guard (1...65535).contains(port), (1...253).contains(host.utf8.count) else { return nil }
        let labels = host.utf8.split(separator: 46, omittingEmptySubsequences: false)
        func alpha(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
        func digit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
        guard labels.count > 1, let last = labels.last, last.contains(where: alpha),
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != 45 && label.last != 45 &&
                  label.allSatisfy { alpha($0) || digit($0) || $0 == 45 }
              }) else { return nil }
        var ipv4 = in_addr()
        guard inet_aton(host, &ipv4) == 0 else { return nil }
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host.lowercased()
        if port != 443 { origin.port = port }
        return origin.url
    }
}

public struct ServiceTraffic: Hashable, Sendable {
    public let bytesIn: UInt64
    public let bytesOut: UInt64
    public init(bytesIn: UInt64, bytesOut: UInt64) {
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
    }
    public var total: UInt64 {
        let (sum, overflow) = bytesIn.addingReportingOverflow(bytesOut)
        return overflow ? .max : sum
    }
    public func delta(since previous: ServiceTraffic) -> ServiceTraffic? {
        guard bytesIn >= previous.bytesIn, bytesOut >= previous.bytesOut else { return nil }
        return ServiceTraffic(bytesIn: bytesIn - previous.bytesIn, bytesOut: bytesOut - previous.bytesOut)
    }
}

public enum ServiceTrafficState: Sendable { case loading, available, unavailable, notRequested }

public struct ServiceProcess: Hashable, Sendable {
    public var pid: Int32? = nil
    public var reportedName: String? = nil
    public var executableName: String? = nil
    public var binaryPath: String? = nil
    public var uid: UInt32? = nil
    /// Kernel process birth timestamp in microseconds, not elapsed time.
    public var startTime: UInt64? = nil
    /// Redacted, short current-working-directory suffix; never a path.
    public var cwdSuffix: String? = nil
    public var memoryBytes: UInt64? = nil
    public var cpuTimeSeconds: Double? = nil
    public var establishedConnections: Int? = nil
    public var traffic: ServiceTraffic? = nil

    public var canTerminate: Bool {
        guard let pid, pid > 1, pid != getpid(), let uid, uid != 0, uid == getuid(),
              let startTime, startTime > 0 else { return false }
        return true
    }

    fileprivate var identity: String {
        "\(pid ?? -1):\(startTime ?? 0):\(reportedName ?? executableName ?? "")"
    }
}

enum ServiceWorkingDirectory {
    private static let home = NSHomeDirectory()
    private static let physicalHome = URL(fileURLWithPath: home, isDirectory: true).resolvingSymlinksInPath().path
    private static let sensitiveNames = [
        "token", "secret", "password", "passwd", "credential", "apikey", "api_key", "api-key", "private_key",
        "bearer", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat", "sk-", "sk_", "xox", "akia",
        "asia", "eyj", "glpat-", "vault", "keychain", "private-key"
    ]

    private static func isSensitive(_ component: String) -> Bool {
        let lower = component.lowercased()
        if sensitiveNames.contains(where: lower.contains) { return true }
        guard component.utf8.count >= 12 else { return false }
        if lower.range(of: #"^[a-f0-9]{12,}$"#, options: .regularExpression) != nil { return true }
        // Treat long mixed-case IDs and opaque base36 runs as credentials,
        // even when the parent folder looks innocuous.
        guard component.utf8.count >= 16 else { return false }
        if component.contains(where: \.isLowercase) && component.contains(where: \.isUppercase) { return true }
        return component.contains(where: \.isNumber)
            && component.range(of: #"[A-Za-z0-9]{16,}"#, options: .regularExpression) != nil
    }

    static func read(for expected: ProcessIdentity, current: (pid_t) -> ProcessIdentity? = ProcessIdentity.current,
                     readPath: (pid_t) -> String? = readPath) -> String? {
        guard let path = verifiedPath(for: expected, current: current, readPath: readPath) else { return nil }
        return suffix(path, homeDirectory: home, physicalHome: physicalHome)
    }

    /// Absolute paths are transient: only for redaction or resolving a relative local agent config.
    static func verifiedPath(for expected: ProcessIdentity, current: (pid_t) -> ProcessIdentity? = ProcessIdentity.current,
                             readPath: (pid_t) -> String? = readPath) -> String? {
        guard expected.uid == getuid(), current(expected.pid) == expected,
              let path = readPath(expected.pid), path.hasPrefix("/"), current(expected.pid) == expected else { return nil }
        return path
    }

    private static func readPath(_ pid: pid_t) -> String? {
        var vnode = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: vnode))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, size) == size else { return nil }
        return withUnsafeBytes(of: &vnode.pvi_cdir.vip_path) { bytes in
            guard let end = bytes.firstIndex(of: 0) else { return nil }
            return String(bytes: bytes[..<end], encoding: .utf8)
        }
    }

    static func suffix(_ path: String, homeDirectory: String, physicalHome: String? = nil) -> String? {
        guard path.hasPrefix("/"), !path.contains("//"), !path.contains("\0") else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        let lower = parts.map { $0.lowercased() }
        guard !lower.contains(where: { $0.hasPrefix(".") }), !parts.contains(where: isSensitive),
              !lower.starts(with: ["private", "var", "folders"]), !lower.contains("net") else { return nil }

        // The kernel returns the physical vnode path, which may differ from the login home.
        var start = 0
        var privateNames = [NSUserName().lowercased(), "localhost",
                            ProcessInfo.processInfo.hostName.lowercased().components(separatedBy: ".")[0]]
        for home in [homeDirectory, physicalHome].compactMap({ $0 }) {
            let components = home.split(separator: "/").map { $0.lowercased() }
            if let username = components.last { privateNames.append(username) }
            if lower.starts(with: components) { start = max(start, components.count) }
        }
        for index in lower.indices where ["users", "home", "volumes"].contains(lower[index]) {
            guard index + 1 < parts.count else { return nil }
            privateNames.append(lower[index + 1])
            start = max(start, index + 2)
        }
        let labels = parts.dropFirst(start).suffix(2)
        guard !labels.isEmpty, start > 0 || parts.count > 1 else { return nil }
        // Allow short project slugs only. Never abbreviate rejected labels or splice around them.
        for label in labels {
            let value = label.lowercased()
            guard label.range(of: #"^[A-Za-z][A-Za-z0-9_-]{0,23}\z"#, options: .regularExpression) != nil,
                  !privateNames.contains(where: { name in
                      !name.isEmpty && (name.count >= 3 ? value.contains(name) :
                          value.split(whereSeparator: { $0 == "-" || $0 == "_" }).contains(Substring(name)))
                  }),
                  value.range(of: #"[a-f0-9]{12}|[0-9]{6}"#, options: .regularExpression) == nil
            else { return nil }
        }
        return labels.joined(separator: "/")
    }
}

struct ServiceSocketKey: Hashable {
    let kind: ServiceSocketKind
    let family: ServiceFamily
    let endpoint: ServiceEndpoint
}

public struct ServiceListener: Identifiable, Hashable, Sendable {
    var socketKey: ServiceSocketKey { .init(kind: kind, family: family, endpoint: endpoint) }
    public let kind: ServiceSocketKind
    public let family: ServiceFamily
    public let endpoint: ServiceEndpoint
    public var process: ServiceProcess
    public var binding: ServiceBinding
    public var routes: [ServiceRoute] = []
    // SO_REUSEPORT may produce several otherwise indistinguishable rows.
    var occurrence = 0
    public var id: String { "\(kind.rawValue)/\(family.rawValue)/\(endpoint.address)/\(process.identity)/\(occurrence)" }
}

public struct ServiceTunnel: Identifiable, Hashable, Sendable {
    public var process: ServiceProcess
    public var routes: [ServiceRoute]
    public let agentName: String
    public let hasLocalConfig: Bool
    init(process: ServiceProcess, routes: [ServiceRoute], agentName: String? = nil, hasLocalConfig: Bool = false) {
        self.process = process
        self.routes = routes
        self.hasLocalConfig = hasLocalConfig
        self.agentName = agentName ?? process.executableName ?? process.reportedName ?? ""
    }
    public var id: String { process.identity }
}

public struct NetworkServicesSnapshot: Sendable {
    public let date: Date
    public var listeners: [ServiceListener]
    public var tunnels: [ServiceTunnel]
    public let tcpState: ServiceProbeState
    public let udpState: ServiceProbeState
    public let firewall: ServiceFirewall
    public let tailscale: ServiceTailscaleState
    public let serveState: ServiceRouteState
    public let funnelState: ServiceRouteState
    public var tcpCount: Int { listeners.lazy.filter { $0.kind == .tcpListener }.count }
    /// Number of rows under the Tunnels filter before any search is applied.
    public var tunnelCount: Int { listeners.lazy.filter { !$0.routes.isEmpty }.count + tunnels.count }
    public let passiveState: ServiceProbeState
    public var trafficState: ServiceTrafficState = .loading
}

public enum NetworkServicesInspector {
    /// The current Darwin header names the owner "process:pid"; older releases have "pid".
    /// UDP prints the same header with a blank state field in the data rows.
    static func parseNetstat(_ output: String, kind: ServiceSocketKind, status: Int32 = 0, stderr: String = "")
        -> (state: ServiceProbeState, listeners: [ServiceListener]) {
        let denial = ["permission denied", "operation not permitted", "access denied"]
        let stdoutErrors = output.split(whereSeparator: \.isNewline).filter {
            let line = $0.trimmingCharacters(in: .whitespaces).lowercased()
            return line.hasPrefix("netstat:") || denial.contains(line)
        }
        let diagnostic = (stderr + "\n" + stdoutErrors.joined(separator: "\n")).lowercased()
        if denial.contains(where: diagnostic.contains) {
            return (.denied, [])
        }
        guard status == 0, diagnostic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (.failed, [])
        }
        var pidColumn: Int?
        var hasStateHeader = true
        var sawHeader = false
        var malformed = false
        var rows: [ServiceListener] = []
        var occurrences: [String: Int] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let proto = fields.first else { continue }
            if proto == "Proto" {
                let header = line.replacingOccurrences(of: #"(?i)(Local|Foreign)\s+Address"#, with: "$1", options: .regularExpression)
                    .split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
                hasStateHeader = header.contains("(state)")
                pidColumn = header.firstIndex { $0 == "pid" || $0 == "process:pid" }
                sawHeader = header.contains("local") && header.contains("foreign")
                malformed = malformed || !sawHeader
                continue
            }
            if line.hasPrefix("Active Internet connections") || line.hasPrefix("Some tcp sockets") || line.hasPrefix("Some udp sockets") { continue }
            let prefix = kind == .tcpListener ? "tcp" : "udp"
            guard proto.hasPrefix(prefix) else { malformed = true; continue }
            let family: ServiceFamily
            switch proto.dropFirst(3) {
            case "4": family = .ipv4
            case "6": family = .ipv6
            case "46": family = .dual
            default: malformed = true; continue
            }
            guard fields.count >= (kind == .tcpListener ? 6 : 5) else { malformed = true; continue }
            if kind == .tcpListener, fields[5] != "LISTEN" { continue }
            if kind == .udpBound, fields[3].hasSuffix(".*") { continue } // unbound (no port)
            guard let endpoint = parseEndpoint(fields[3]) else { malformed = true; continue }
            let statsStart = kind == .tcpListener ? 6 : 5
            let ownerIndex = pidColumn.map { $0 - (kind == .udpBound && hasStateHeader ? 1 : 0) }
            let process: ServiceProcess
            if let i = ownerIndex, i >= statsStart, i < fields.count {
                process = parseOwner(fields[i...])
            } else if !sawHeader, fields.count > statsStart {
                // Darwin's older -anv numeric layout starts rhiwat, shiwat, pid, epid.
                // Newer versions also have byte counters, but delimit the owner with a colon.
                let firstName = fields.dropFirst(statsStart).drop(while: { UInt64($0) != nil })
                let named = parseOwner(firstName)
                if named.pid != nil {
                    process = named
                } else if fields.count == statsStart + 6,
                          UInt64(fields[statsStart]) != nil, UInt64(fields[statsStart + 1]) != nil,
                          let pid = Int32(fields[statsStart + 2]), pid >= 0, Int32(fields[statsStart + 3]) != nil {
                    process = ServiceProcess(pid: pid)
                } else {
                    process = ServiceProcess()
                }
            } else {
                process = ServiceProcess()
            }
            var row = ServiceListener(kind: kind, family: family, endpoint: endpoint, process: process,
                                      binding: binding(for: endpoint, family: family, interfaces: [:], tailscaleIPs: []))
            let key = row.id
            row.occurrence = occurrences[key, default: 0]
            occurrences[key] = row.occurrence + 1
            rows.append(row)
        }
        return (malformed || !sawHeader ? .failed : .available, rows)
    }

    private static func parseOwner(_ fields: ArraySlice<Substring>) -> ServiceProcess {
        guard let first = fields.first else { return ServiceProcess() }
        if let pid = Int32(first) { return ServiceProcess(pid: pid >= 0 ? pid : nil) }
        var words = [Substring]()
        for token in fields.prefix(18) {
            if let colon = token.lastIndex(of: ":") {
                guard let pid = Int32(token[token.index(after: colon)...]) else { return ServiceProcess() }
                words.append(token[..<colon])
                let name = words.joined(separator: " ").trimmingCharacters(in: .whitespaces)
                return ServiceProcess(pid: pid >= 0 ? pid : nil, reportedName: name.isEmpty ? nil : name)
            }
            words.append(token)
        }
        return ServiceProcess()
    }

    private static func parseEndpoint(_ field: Substring) -> ServiceEndpoint? {
        // Darwin separates the port with a dot, even for IPv6.
        guard let dot = field.lastIndex(of: "."), let port = UInt16(field[field.index(after: dot)...]), port > 0 else { return nil }
        let host = String(field[..<dot])
        guard host == "*" || numericAddress(host) != nil else { return nil }
        return ServiceEndpoint(host: host, port: Int(port))
    }

    /// Normalize numeric IPv6 for interface comparison; never resolve a hostname.
    static func numericAddress(_ host: String) -> String? {
        let pieces = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = pieces.first else { return nil }
        var v4 = in_addr()
        if pieces.count == 1, inet_pton(AF_INET, String(first), &v4) == 1 { return host }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, String(first), &v6) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer) + (pieces.count == 2 ? "%" + pieces[1] : "")
    }

    static func binding(for endpoint: ServiceEndpoint, family: ServiceFamily,
                        interfaces: [String: String], tailscaleIPs: Set<String>) -> ServiceBinding {
        let host = numericAddress(endpoint.host) ?? endpoint.host
        if host == "::1" || (host.hasPrefix("127.") && !host.contains(":")) { return .loopback }
        if host == "*" || host == "0.0.0.0" || host == "::" { return .all(family) }
        if tailscaleIPs.contains(host) { return .tailscale }
        if let interface = interfaces[host] { return .interface(interface) }
        return .address
    }

    static func interfaces() -> [String: String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return [:] }
        defer { freeifaddrs(head) }
        var result: [String: String] = [:]
        for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr,
                  [Int32(AF_INET), Int32(AF_INET6)].contains(Int32(address.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0,
                  let host = numericAddress(String(cString: buffer)) else { continue }
            result[host] = String(cString: entry.pointee.ifa_name)
        }
        return result
    }

    private static func startTime(_ info: proc_bsdinfo) -> UInt64 {
        info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    static func matchesIdentity(_ expected: ServiceProcess) -> Bool {
        guard let pid = expected.pid, let birth = expected.startTime, birth > 0, let uid = expected.uid,
              let info = ProcessIdentity.bsdInfo(pid) else { return false }
        return info.pbi_uid == uid && startTime(info) == birth
    }

    static func process(pid: Int32, reportedName: String? = nil) -> ServiceProcess {
        let unknown = ServiceProcess(pid: pid, reportedName: reportedName)
        guard var info = ProcessIdentity.bsdInfo(pid) else { return unknown }
        let name = withUnsafeBytes(of: &info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let comm = withUnsafeBytes(of: &info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
        guard let current = ProcessIdentity.bsdInfo(pid), startTime(current) == startTime(info), current.pbi_uid == info.pbi_uid else { return unknown }
        var isDirectory: ObjCBool = false
        let verified = path.flatMap { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory)
            && !isDirectory.boolValue ? $0 : nil }
        let executableName = verified.map { URL(fileURLWithPath: $0).lastPathComponent } ?? (name.isEmpty ? comm : name)
        let cwdSuffix = ProcessIdentity(current).flatMap { ServiceWorkingDirectory.read(for: $0) }
        return ServiceProcess(pid: pid, reportedName: reportedName ?? (name.isEmpty ? (comm.isEmpty ? nil : comm) : name),
                              executableName: executableName.isEmpty ? nil : executableName, binaryPath: verified,
                              uid: info.pbi_uid, startTime: startTime(info), cwdSuffix: cwdSuffix)
    }

    static func sameTarget(_ expected: ServiceProcess, _ current: ServiceProcess) -> Bool {
        expected.canTerminate && current.canTerminate && expected.pid == current.pid &&
            expected.uid == current.uid && expected.startTime == current.startTime
    }

    /// Re-verifies user ownership and kernel birth timestamp immediately before `SIGTERM`.
    /// macOS userland exposes no public token-bound signal syscall without `task_for_pid`.
    public static func terminate(_ expected: ServiceProcess) -> Bool {
        guard expected.canTerminate, let pid = expected.pid, let info = ProcessIdentity.bsdInfo(pid),
              sameTarget(expected, ServiceProcess(pid: pid, uid: info.pbi_uid, startTime: startTime(info))) else { return false }
        return kill(pid, SIGTERM) == 0
    }

    /// A convention, not a claim about the software on this socket.
    public static func wellKnownPortNote(port: Int, protocol kind: ServiceSocketKind) -> String? {
        if kind == .udpBound {
            switch port {
            case 53: return "DNS"
            case 123: return "NTP"
            case 5353: return "mDNS / Bonjour"
            default: return nil
            }
        }
        switch port {
        case 22: return "SSH"
        case 53: return "DNS"
        case 80: return "HTTP"
        case 443: return "HTTPS"
        case 631: return "IPP / CUPS"
        case 3000, 5173: return "Локальная веб-разработка"
        case 3689: return "DAAP / iTunes"
        case 5000, 7000: return "AirPlay"
        case 5432: return "PostgreSQL"
        case 5900: return "VNC"
        case 6379: return "Redis"
        case 8000, 8080: return "Альтернативный порт HTTP"
        case 11434: return "Ollama"
        default: return nil
        }
    }
}

extension NetworkServicesInspector {
    /// Fallback for denied or indeterminate netstat output. Counts cover only
    /// inspectable processes of this user, never system-wide socket ownership.
    static func nativeSockets(tcp: Bool, udp: Bool, cancelled: () -> Bool)
        -> (state: ServiceProbeState, listeners: [ServiceListener]) {
        guard tcp || udp else { return (.notRequested, []) }
        guard !cancelled() else { return (.failed, []) }
        let uid = getuid()
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return (errno == EPERM || errno == EACCES ? .denied : .failed, []) }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 32)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return (errno == EPERM || errno == EACCES ? .denied : .failed, []) }
        var rows: [ServiceListener] = [], inspected = false
        for pid in Set(pids.prefix(Int(count))).sorted() where pid > 0 {
            guard !cancelled() else { return (.failed, []) }
            guard let before = ProcessIdentity.bsdInfo(pid), before.pbi_uid == uid else { continue }
            let fdBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdBytes > 0 else { continue }
            let fdStride = MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(fdBytes) / fdStride + 8)
            let count = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            guard count > 0 else { continue }
            let socketFDs = fds.prefix(Int(count) / fdStride).filter { $0.proc_fdtype == PROX_FDTYPE_SOCKET }
            var candidates = [ServiceListener](), seen = Set<String>()
            for fd in socketFDs {
                guard !cancelled() else { return (.failed, []) }
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout.size(ofValue: info))
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { continue }
                inspected = true
                if let row = nativeSocket(info.psi, tcp: tcp, udp: udp), seen.insert(row.id).inserted {
                    candidates.append(row)
                }
            }
            guard !candidates.isEmpty else { continue }
            // Only attach rows to the same process incarnation that owned the
            // descriptor table. Neither a reused PID nor an effective UID change qualifies.
            let identity = process(pid: pid)
            guard identity.uid == uid, identity.startTime == startTime(before) else { continue }
            for var row in candidates {
                row.process = identity
                rows.append(row)
            }
        }
        guard !cancelled() else { return (.failed, []) }
        return (inspected ? .userOnly : .failed, rows)
    }

    static func nativeSocket(_ socket: socket_info, tcp: Bool, udp: Bool) -> ServiceListener? {
        guard socket.soi_family == AF_INET || socket.soi_family == AF_INET6 else { return nil }
        let kind: ServiceSocketKind
        var inet: in_sockinfo
        if tcp, socket.soi_kind == SOCKINFO_TCP, socket.soi_protocol == IPPROTO_TCP,
           socket.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN {
            kind = .tcpListener
            inet = socket.soi_proto.pri_tcp.tcpsi_ini
        } else if udp, socket.soi_kind == SOCKINFO_IN, socket.soi_protocol == IPPROTO_UDP {
            kind = .udpBound
            inet = socket.soi_proto.pri_in
        } else { return nil }
        let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: inet.insi_lport))
        guard port > 0 else { return nil }
        let family: ServiceFamily
        let host: String
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if socket.soi_family == AF_INET || inet.insi_vflag == INI_IPV4 {
            family = .ipv4
            var address = inet.insi_laddr.ina_46.i46a_addr4
            guard inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            host = String(cString: buffer)
        } else {
            var address = inet.insi_laddr.ina_6
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            let literal = String(cString: buffer)
            family = literal == "::" && inet.insi_vflag & UInt8(INI_IPV4) != 0 ? .dual : .ipv6
            host = literal
        }
        let endpoint = ServiceEndpoint(host: host == "::" || host == "0.0.0.0" ? "*" : host, port: Int(port))
        return .init(kind: kind, family: family, endpoint: endpoint, process: .init(),
                     binding: binding(for: endpoint, family: family, interfaces: [:], tailscaleIPs: []))
    }
}
