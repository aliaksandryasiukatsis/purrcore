import Darwin
import Foundation

typealias ServiceProbeSession = BoundedSubprocess

extension ServiceProbeSession {
    struct Output {
        var status: Int32
        var stdout: String
        var stderr: String
        static let failed = Output(status: -1, stdout: "", stderr: "")
    }

    func run(_ path: String, _ arguments: [String], timeout: TimeInterval = 2.5) -> Output {
        let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
                           "TAILSCALE_BE_CLI": "1", "HOME": NSHomeDirectory()]
        guard let output = try? capture(path, arguments, timeout: timeout, environment: environment) else { return .failed }
        return Output(status: output.status, stdout: String(decoding: output.stdout, as: UTF8.self),
                      stderr: String(decoding: output.stderr, as: UTF8.self))
    }
}

public enum NetworkServicesCollector {
    typealias SocketResult = (state: ServiceProbeState, listeners: [ServiceListener])
    typealias Command = (String, [String]) -> ServiceProbeSession.Output
    static let cliPaths = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale",
                           "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]

    /// The callback completes on the main actor before the first traffic sample begins.
    public static func collect(includeUDP: Bool = false, includeTraffic: Bool = true,
                               onInventory: @escaping @MainActor @Sendable (NetworkServicesSnapshot) -> Void = { _ in })
    async -> NetworkServicesSnapshot? {
        await phases(includeTraffic: includeTraffic, inventory: { session in
            collect(includeUDP: includeUDP, cancelled: { session.cancelled }, command: { session.run($0, $1) },
                    cliPath: cliPaths.first { FileManager.default.isExecutableFile(atPath: $0) })
        }, onInventory: onInventory)
    }

    private struct ProcessKey: Hashable {
        let pid: Int32, start: UInt64, uid: UInt32
        init?(_ process: ServiceProcess) {
            guard let p = process.pid, p > 0, let s = process.startTime, s > 0, let u = process.uid else { return nil }
            (pid, start, uid) = (p, s, u)
        }
    }

    static func phases(
        includeTraffic: Bool = true,
        inventory: @escaping @Sendable (ServiceProbeSession) -> NetworkServicesSnapshot?,
        fast: @escaping @Sendable (ServiceProcess, () -> Bool) -> ServiceProcessMetrics.Sample = { ServiceProcessMetrics.fast($0, cancelled: $1) },
        sample: @escaping @Sendable (ServiceProbeSession, String, [String], TimeInterval) -> ServiceProbeSession.Output = { $0.run($1, $2, timeout: $3) },
        current: @escaping @Sendable (ServiceProcess) -> Bool = { ServiceProcessMetrics.matchesIdentity($0) },
        onInventory: @escaping @MainActor @Sendable (NetworkServicesSnapshot) -> Void
    ) async -> NetworkServicesSnapshot? {
        let session = ServiceProbeSession()
        return await withTaskCancellationHandler {
            let first: NetworkServicesSnapshot? = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    guard !session.cancelled, var snapshot = inventory(session) else {
                        continuation.resume(returning: nil); return
                    }
                    var metrics: [ProcessKey: ServiceProcessMetrics.Sample] = [:]
                    updateProcesses(&snapshot) { process, socket in
                        guard !session.cancelled, let key = ProcessKey(process) else {
                            process.cwdSuffix = nil
                            return
                        }
                        let value = metrics[key] ?? fast(process, { session.cancelled })
                        metrics[key] = value
                        if key.uid != getuid() || socket.map({ !value.bound.contains($0) }) == true {
                            process.cwdSuffix = nil
                        }
                        process.memoryBytes = value.memoryBytes
                        process.cpuTimeSeconds = value.cpuTimeSeconds
                        process.establishedConnections = value.establishedConnections
                    }
                    snapshot.trafficState = includeTraffic ? .loading : .notRequested
                    continuation.resume(returning: session.cancelled ? nil : snapshot)
                }
            }
            guard let first, !session.cancelled else { return nil }
            await onInventory(first)
            guard !session.cancelled else { return nil }
            guard includeTraffic else { return first }
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    guard !session.cancelled else { continuation.resume(returning: nil); return }
                    let output = sample(session, "/usr/bin/nettop", ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"], 8)
                    guard !session.cancelled else { continuation.resume(returning: nil); return }
                    let byPID = output.status == 0 ? ServiceProcessMetrics.parseNettop(output.stdout) : nil
                    var snapshot = first
                    snapshot.trafficState = .unavailable
                    if let byPID, !byPID.isEmpty {
                        snapshot.trafficState = .available
                        var verified: [ProcessKey: Bool] = [:]
                        updateProcesses(&snapshot) { process, _ in
                            guard !session.cancelled, let key = ProcessKey(process), let traffic = byPID[key.pid] else { return }
                            let stillCurrent = verified[key] ?? current(process)
                            verified[key] = stillCurrent
                            if stillCurrent { process.traffic = traffic }
                        }
                    }
                    continuation.resume(returning: session.cancelled ? nil : snapshot)
                }
            }
        } onCancel: { session.cancel() }
    }

    private static func updateProcesses(_ snapshot: inout NetworkServicesSnapshot,
                                        _ update: (inout ServiceProcess, ServiceSocketKey?) -> Void) {
        for i in snapshot.listeners.indices {
            let socket = snapshot.listeners[i].socketKey
            update(&snapshot.listeners[i].process, socket)
        }
        for i in snapshot.tunnels.indices { update(&snapshot.tunnels[i].process, nil) }
    }

    static func collect(includeUDP: Bool, cancelled: @escaping () -> Bool, command: Command, cliPath: String?,
                        nativeSockets: (Bool, Bool, () -> Bool) -> SocketResult = NetworkServicesInspector.nativeSockets,
                        interfaces: () -> [String: String] = NetworkServicesInspector.interfaces,
                        lookup: @escaping (Int32, String?) -> ServiceProcess = NetworkServicesInspector.process,
                        inspect: (() -> Bool, (Int32, String) -> ServiceProcess) -> (state: ServiceProbeState, tunnels: [ServiceTunnel]) = NetworkServiceTunnels.inspect)
    -> NetworkServicesSnapshot? {
        func sockets(_ proto: String, _ kind: ServiceSocketKind) -> (state: ServiceProbeState, listeners: [ServiceListener]) {
            let result = command("/usr/sbin/netstat", ["-anv", "-p", proto])
            return NetworkServicesInspector.parseNetstat(result.stdout, kind: kind, status: result.status, stderr: result.stderr)
        }
        guard !cancelled() else { return nil }
        let observationStart = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        var tcp = sockets("tcp", .tcpListener)
        guard !cancelled() else { return nil }
        var udp = includeUDP ? sockets("udp", .udpBound) : (state: .notRequested, listeners: [])
        guard !cancelled() else { return nil }
        let needTCP = tcp.state == .denied || tcp.state == .failed
        let needUDP = udp.state == .denied || udp.state == .failed
        var cache: [Int32: ServiceProcess] = [:]
        if needTCP || needUDP {
            let native = nativeSockets(needTCP, needUDP, cancelled)
            guard !cancelled() else { return nil }
            if native.state == .userOnly {
                if needTCP { tcp = (.userOnly, native.listeners.filter { $0.kind == .tcpListener }) }
                if needUDP { udp = (.userOnly, native.listeners.filter { $0.kind == .udpBound }) }
                for row in native.listeners {
                    if let pid = row.process.pid { cache[pid] = row.process }
                }
            }
        }
        let fw = firewall(command("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"]))
        var ts = TailscaleData()
        if let cliPath, !cancelled() {
            let status = command(cliPath, ["status", "--json"])
            (ts.state, ts.ips) = parseStatus(status)
            if ts.state == .running {
                for (subcommand, kind): (String, ServiceRouteKind) in [("serve", .serve), ("funnel", .funnel)] {
                    guard !cancelled() else { return nil }
                    let (state, routes) = parseRoutes(command(cliPath, [subcommand, "status", "--json"]), kind: kind)
                    if kind == .serve { ts.serve = state } else { ts.funnel = state }
                    ts.routes += routes
                }
            }
        }
        guard !cancelled() else { return nil }
        let addresses = interfaces()
        var listeners = tcp.listeners + udp.listeners
        func identity(_ pid: Int32, _ name: String?) -> ServiceProcess {
            var info: ServiceProcess
            if let hit = cache[pid] {
                info = hit
            } else {
                info = lookup(pid, name)
                cache[pid] = info
            }
            // Never attach a newer process incarnation to an earlier socket observation.
            if let start = info.startTime, start > observationStart { return .init(pid: pid, reportedName: name) }
            if let name { info.reportedName = name }
            return info
        }
        for i in listeners.indices {
            guard !cancelled() else { return nil }
            let source = listeners[i].kind == .tcpListener ? tcp.state : udp.state
            if source != .userOnly, let pid = listeners[i].process.pid {
                listeners[i].process = identity(pid, listeners[i].process.reportedName)
            }
            listeners[i].binding = NetworkServicesInspector.binding(for: listeners[i].endpoint, family: listeners[i].family,
                                                                    interfaces: addresses, tailscaleIPs: ts.ips)
        }
        let passive = inspect(cancelled) { identity($0, $1) }
        var tunnels = passive.tunnels
        if !ts.routes.isEmpty {
            tunnels.append(.init(process: .init(reportedName: "Tailscale"), routes: ts.routes))
        }
        guard !cancelled() else { return nil }
        let unmatched = attach(tunnels, to: &listeners, localIPs: Set(addresses.keys).union(ts.ips),
                               tcpInventoryComplete: tcp.state == .available)
        return .init(date: Date(), listeners: listeners, tunnels: unmatched, tcpState: tcp.state, udpState: udp.state,
                     firewall: fw, tailscale: ts.state, serveState: ts.serve, funnelState: ts.funnel,
                     passiveState: passive.state)
    }

    private struct TailscaleData {
        var state = ServiceTailscaleState.notInstalled
        var ips: Set<String> = []
        var serve = ServiceRouteState.notRequested, funnel = ServiceRouteState.notRequested
        var routes: [ServiceRoute] = []
    }

    static func firewall(_ output: ServiceProbeSession.Output) -> ServiceFirewall {
        guard output.status == 0 else { return .unavailable }
        let line = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if line.hasPrefix("firewall is disabled") { return .disabled }
        if line.hasPrefix("firewall is enabled") || line.hasPrefix("firewall is set to block all") { return .enabled }
        return .unavailable
    }

    private static func unsupported(_ output: ServiceProbeSession.Output) -> Bool {
        let diagnostic = (output.stderr + output.stdout).lowercased()
        return ["unknown command", "unknown subcommand", "flag provided but not defined",
                "unrecognized flag", "unknown flag", "not supported"].contains(where: diagnostic.contains)
    }

    // Decode the self fields only; avoid retaining Peer, User, DNSName or the original JSON.
    static func parseStatus(_ output: ServiceProbeSession.Output) -> (ServiceTailscaleState, Set<String>) {
        struct Status: Decodable { let BackendState: String; let TailscaleIPs: [String]? }
        guard let status = try? JSONDecoder().decode(Status.self, from: Data(output.stdout.utf8)) else {
            let diagnostic = output.stderr.lowercased()
            if output.status != 0 && (diagnostic.contains("tailscale is stopped") || diagnostic.contains("tailscaled is not running")) {
                return (.stopped, [])
            }
            return (output.status != 0 && unsupported(output) ? .unsupported : .failed, [])
        }
        switch status.BackendState {
        case "Running" where output.status == 0:
            return (.running, Set((status.TailscaleIPs ?? []).compactMap(canonicalIP)))
        case "Stopped", "NeedsLogin", "NeedsMachineAuth", "InUseOtherUser": return (.stopped, [])
        default: return (.failed, [])
        }
    }

    private static func canonicalIP(_ text: String) -> String? {
        guard !text.utf8.contains(0) else { return nil }
        var bits = in6_addr(), chars = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        for family in [AF_INET, AF_INET6] where inet_pton(family, text, &bits) == 1 {
            guard inet_ntop(family, &bits, &chars, socklen_t(chars.count)) != nil else { return nil }
            return String(cString: chars)
        }
        return nil
    }

    // Reconstruct from validated parts. Neither frontend hostnames nor backend path,
    // userinfo, fragment and query are allowed into the model, logs or pasteboard.
    private static func backend(_ value: String, web: Bool) -> (ServiceEndpoint, URL?)? {
        let explicit = value.hasPrefix("http://") || value.hasPrefix("https://")
        if value.contains("://") && !explicit { return nil }
        if explicit && !web { return nil }
        if !explicit, web, let port = UInt16(value), port > 0 {
            return (.init(host: "localhost", port: Int(port)), nil)
        }
        guard let parts = URLComponents(string: explicit ? value : "tcp://" + value),
              let host = parts.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              let safeHost = host.lowercased() == "localhost" ? "localhost" : canonicalIP(host),
              let port = parts.port ?? (explicit ? (parts.scheme == "https" ? 443 : 80) : nil),
              (1...65535).contains(port) else { return nil }
        let endpoint = ServiceEndpoint(host: safeHost, port: port)
        let browserURL = explicit && parts.user == nil && parts.password == nil && parts.query == nil && parts.fragment == nil &&
            (parts.path.isEmpty || parts.path == "/") ? URL(string: (parts.scheme ?? "") + "://" + endpoint.address) : nil
        return (endpoint, browserURL)
    }

    static func parseRoutes(_ output: ServiceProbeSession.Output, kind: ServiceRouteKind) -> (ServiceRouteState, [ServiceRoute]) {
        guard output.status == 0 else { return (unsupported(output) ? .unsupported : .failed, []) }
        struct HTTPHandler: Decodable { let Proxy: String? }
        struct WebConfig: Decodable { let Handlers: [String: HTTPHandler] }
        struct TCPHandler: Decodable { let TCPForward: String?; let HTTP: Bool?; let HTTPS: Bool? }
        struct Config: Decodable {
            let Web: [String: WebConfig]?
            let TCP: [String: TCPHandler]?
            let AllowFunnel: [String: Bool]?
            let Services: [String: Config]?
            let Foreground: [String: Config]?
        }
        let bytes = Data(output.stdout.utf8)
        // Optional config is the CLI's actual no-config representation (JSON null).
        let config: Config?
        do { config = try JSONDecoder().decode(Config?.self, from: bytes) } catch { return (.failed, []) }
        guard let config else { return (.noRoutes, []) }
        var routes: [ServiceRoute] = [], seen = Set<ServiceRoute>()
        func decode(_ config: Config) -> Bool {
            var unrepresented = false
            let allow = config.AllowFunnel ?? [:]
            for (frontend, block) in (config.Web ?? [:]).sorted(by: { $0.key < $1.key }) {
                guard (allow[frontend] == true) == (kind == .funnel) else { continue }
                guard let colon = frontend.lastIndex(of: ":"), colon != frontend.startIndex,
                      let port = UInt16(frontend[frontend.index(after: colon)...]), port > 0 else {
                    unrepresented = true; continue
                }
                for (_, handler) in block.Handlers.sorted(by: { $0.key < $1.key }) {
                    guard let proxy = handler.Proxy, let (target, url) = backend(proxy, web: true) else {
                        unrepresented = true; continue
                    }
                    let rawPort = frontend[frontend.index(after: colon)...]
                    let tls = kind == .funnel || config.TCP?[String(port)]?.HTTPS == true
                    let origin = tls && rawPort.utf8.allSatisfy { (48...57).contains($0) }
                        ? ServiceRoute.httpsProbeURL(host: String(frontend[..<colon]), port: Int(port)) : nil
                    let route = ServiceRoute(kind: kind, frontendPort: Int(port), target: target, browserURL: url, probeURL: origin)
                    if seen.insert(route).inserted { routes.append(route) }
                }
            }
            for (portString, handler) in (config.TCP ?? [:]).sorted(by: { $0.key < $1.key }) {
                let publicPort = allow.contains { $0.value && $0.key.hasSuffix(":" + portString) }
                guard publicPort == (kind == .funnel) else { continue }
                guard let forward = handler.TCPForward else {
                    // HTTP handlers are represented by Web; don't call an orphaned TCP entry an empty config.
                    if !(config.Web?.keys.contains { $0.hasSuffix(":" + portString) } ?? false) { unrepresented = true }
                    continue
                }
                guard let port = UInt16(portString), port > 0, let (target, _) = backend(forward, web: false) else {
                    unrepresented = true; continue
                }
                let route = ServiceRoute(kind: kind, frontendPort: Int(port), target: target)
                if seen.insert(route).inserted { routes.append(route) }
            }
            for group in [config.Services, config.Foreground] {
                for (_, child) in (group ?? [:]).sorted(by: { $0.key < $1.key }) {
                    if !decode(child) { unrepresented = true }
                }
            }
            return !unrepresented
        }
        if !decode(config) { return (.unsupported, routes) }
        if !routes.isEmpty { return (.available, routes) }
        if config.Web == nil && config.TCP == nil && config.AllowFunnel == nil &&
            config.Services == nil && config.Foreground == nil {
            // {} is valid; don't report an unrecognized schema as "no routes".
            let keys = try? JSONDecoder().decode([String: IgnoredValue].self, from: bytes)
            if keys?.isEmpty != true { return (.unsupported, []) }
        }
        return (.noRoutes, [])
    }

    private struct IgnoredValue: Decodable {
        init(from decoder: Decoder) throws {} // only the dictionary's keys are of interest
    }

    static func attach(_ tunnels: [ServiceTunnel], to listeners: inout [ServiceListener], localIPs: Set<String>,
                       tcpInventoryComplete: Bool = true) -> [ServiceTunnel] {
        let local = Set(localIPs.compactMap(canonicalIP))
        func matches(_ ip: String, _ listener: ServiceListener) -> Bool {
            if canonicalIP(listener.endpoint.host) == ip { return true }
            guard local.contains(ip) || ip.hasPrefix("127.") || ip == "::1",
                  case .all(let family) = listener.binding else { return false }
            return family == .dual || family == (ip.contains(":") ? .ipv6 : .ipv4)
        }
        let tcpByPort = Dictionary(grouping: listeners.indices.filter { listeners[$0].kind == .tcpListener },
                                   by: { listeners[$0].endpoint.port })
        var unmatched: [ServiceTunnel] = []
        for tunnel in tunnels {
            var remaining: [ServiceRoute] = []
            for var route in tunnel.routes {
                guard let target = route.target else { remaining.append(route); continue }
                // A localhost route does not tell us which family its owner will use.
                // Retain each candidate on its own row; never silently pick the IPv4 owner.
                let localhost = target.host.lowercased() == "localhost"
                let hosts = localhost ? ["127.0.0.1", "::1"] : [target.host].compactMap(canonicalIP)
                let candidates = (tcpByPort[target.port] ?? []).flatMap { index in
                    hosts.filter { matches($0, listeners[index]) }.map { (index, $0) }
                }
                let multipleListeners = Set(candidates.map(\.0)).count > 1
                // A browser resolves localhost independently and can select a different owner.
                // Unspecified addresses aren't destinations, even with a single wildcard listener.
                if !tcpInventoryComplete || multipleListeners || (localhost && candidates.isEmpty) ||
                    hosts.contains("0.0.0.0") || hosts.contains("::") {
                    route.browserURL = nil
                }
                if candidates.isEmpty { remaining.append(route) }
                for (index, host) in candidates {
                    var attached = route
                    if localhost {
                        attached.matchedLocalEndpoint = ServiceEndpoint(host: host, port: target.port)
                    }
                    attached.ambiguousLocalTarget = multipleListeners
                    attached.sharedLocalEndpoint = candidates.contains { $0.0 != index && $0.1 == host }
                    if !listeners[index].routes.contains(attached) { listeners[index].routes.append(attached) }
                }
            }
            if tunnel.routes.isEmpty || !remaining.isEmpty {
                var residual = tunnel
                residual.routes = remaining
                unmatched.append(residual)
            }
        }
        return unmatched
    }
}
