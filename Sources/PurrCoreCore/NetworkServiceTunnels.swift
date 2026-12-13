import Darwin
import Foundation

/// Passive discovery. No commands, subprocess listings, DNS, HTTP or agent control APIs.
enum NetworkServiceTunnels {
    private static let passive: Set<String> = [
        "autossh", "bore", "caddy", "frpc", "haproxy", "mitmproxy", "nginx",
        "ngrok", "socat", "tor", "wireguard-go", "zerotier-one", "localtunnel", "lt"
    ]
    private static let needsArguments: Set<String> = ["ssh", "cloudflared", "node"]

    static func inspect(cancelled: () -> Bool, process: (Int32, String) -> ServiceProcess)
        -> (state: ServiceProbeState, tunnels: [ServiceTunnel]) {
        func failure() -> ServiceProbeState { errno == EACCES || errno == EPERM ? .denied : .failed }
        errno = 0
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return (failure(), []) }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        errno = 0
        let actual = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard actual > 0 else { return (failure(), []) }
        var result: [ServiceTunnel] = []
        for pid in pids.prefix(Int(actual)) where pid > 0 {
            if cancelled() { break }
            var name = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
            guard proc_name(pid, &name, UInt32(name.count)) > 0 else { continue }
            let reportedName = String(cString: name)
            guard passive.contains(reportedName) || needsArguments.contains(reportedName) else { continue }
            let identity = process(pid, reportedName)
            if let tunnel = inspectCandidate(identity, reportedName: reportedName) { result.append(tunnel) }
        }
        return (.available, result.sorted { ($0.agentName, $0.process.pid ?? 0) < ($1.agentName, $1.process.pid ?? 0) })
    }

    static func inspectCandidate(_ identity: ServiceProcess, reportedName: String,
                                 matches: (ServiceProcess) -> Bool = NetworkServicesInspector.matchesIdentity,
                                 readArguments: (pid_t) -> [String] = arguments) -> ServiceTunnel? {
        // A listener may have populated the PID cache earlier in the refresh.
        guard let pid = identity.pid, matches(identity) else { return nil }
        let executable = identity.executableName ?? reportedName
        let argv = needsArguments.contains(executable) ? readArguments(pid) : []
        guard matches(identity) else { return nil }
        return detect(executable: executable, arguments: argv, process: identity)
    }

    private static func arguments(pid: pid_t) -> [String] {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > 4, size <= 2 * 1024 * 1024 else { return [] }
        var data = Data(count: size)
        let success = data.withUnsafeMutableBytes { sysctl(&query, 3, $0.baseAddress, &size, nil, 0) == 0 }
        guard success else { return [] }
        data.count = size
        return decodeArguments(data)
    }

    /// Darwin layout: argc, exec_path\0, padding, argv[0..argc), environment.
    /// Never stringify or iterate the trailing environment.
    static func decodeArguments(_ data: Data) -> [String] {
        guard data.count > MemoryLayout<Int32>.size else { return [] }
        let count = Int(data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard (1...65536).contains(count),
              let pathEnd = data[4...].firstIndex(of: 0) else { return [] }
        var index = pathEnd
        while index < data.count && data[index] == 0 { index += 1 }
        var result = [String]()
        for _ in 0..<count {
            guard index < data.count, let end = data[index...].firstIndex(of: 0),
                  let value = String(bytes: data[index..<end], encoding: .utf8) else { return [] }
            result.append(value)
            index = end + 1
        }
        return result
    }

    static func detect(executable: String, arguments: [String], process: ServiceProcess,
                       readConfig: ((String) -> String?)? = nil) -> ServiceTunnel? {
        var agent = executable
        var localConfig = false
        var routes: [ServiceRoute] = []
        switch executable {
        case "ssh":
            routes = sshRoutes(Array(arguments.dropFirst()))
            guard !routes.isEmpty else { return nil } // Interactive shells are not necessarily tunnels.
        case "cloudflared":
            if !arguments.contains(where: { ["--token", "--token-file"].contains($0) ||
                $0.hasPrefix("--token=") || $0.hasPrefix("--token-file=") }) {
                let args = Array(arguments.dropFirst().prefix(while: { $0 != "--" }))
                let paths = args.indices.compactMap { i -> String? in
                    if args[i].hasPrefix("--config=") { return String(args[i].dropFirst(9)) }
                    return args[i] == "--config" && i + 1 < args.count ? args[i + 1] : nil
                }
                if paths.count == 1 {
                    let contents: String?
                    if let readConfig { contents = readConfig(paths[0]) }
                    else { contents = configPath(paths[0], in: process).flatMap { Self.readConfig($0) } }
                    if let contents { localConfig = true; routes = ingress(contents) }
                }
            }
        case "node":
            // Only the entry point counts. A random script's args, JS source or -r module do not.
            var args = arguments.dropFirst()
            if args.first == "--" { args = args.dropFirst() }
            guard let script = args.first, !script.hasPrefix("-") else { return nil }
            let parts = script.split(separator: "/")
            let entry = parts.last
            guard entry == "lt" || entry == "localtunnel" ||
                (parts.suffix(3) == ["localtunnel", "bin", "lt.js"]) else { return nil }
            agent = "localtunnel"
        default:
            guard passive.contains(executable) else { return nil }
            if executable == "lt" { agent = "localtunnel" }
        }
        return ServiceTunnel(process: process, routes: routes, agentName: agent, hasLocalConfig: localConfig)
    }

    private static func sshRoutes(_ args: [String]) -> [ServiceRoute] {
        var routes = [ServiceRoute]()
        var i = 0, sawDestination = false
        while i < args.count {
            let option = args[i]
            i += 1
            if option == "--" { break }
            if option.count <= 1 || option.first != "-" {
                // ssh accepts client flags on either side of the destination.
                // The next non-option is the remote command; never inspect its arguments.
                guard !sawDestination else { break }
                sawDestination = true
                continue
            }
            var flags = option.dropFirst()
            while let flag = flags.popFirst() {
                if "46AaCfGgKkMNnqsTtVvXxYyZ".contains(flag) { continue }
                guard "BbcDEeFIiJLlmOoPpQRSWw".contains(flag) else { return routes }
                let value: String
                if !flags.isEmpty { value = String(flags) }
                else {
                    guard i < args.count else { return routes }
                    value = args[i]
                    i += 1
                }
                if let route = forward(flag, value), !routes.contains(route) { routes.append(route) }
                break
            }
        }
        return routes
    }

    private static func forward(_ flag: Character, _ value: String) -> ServiceRoute? {
        guard "RLD".contains(flag), let parts = forwardParts(value) else { return nil }
        if flag == "D" {
            guard (1...2).contains(parts.count), let port = port(parts.last!) else { return nil }
            return ServiceRoute(kind: .sshDynamic, frontendPort: port)
        }
        guard (3...4).contains(parts.count), let bindPort = port(parts[parts.count - 3], allowZero: flag == "R"),
              let targetPort = port(parts.last!) else { return nil }
        if flag == "L" { return ServiceRoute(kind: .sshLocal, frontendPort: bindPort) }
        let target = localHost(parts[parts.count - 2]).map { ServiceEndpoint(host: $0, port: targetPort) }
        return ServiceRoute(kind: .sshRemote, target: target)
    }

    private static func forwardParts(_ value: String) -> [String]? {
        var parts: [String] = [], field = "", bracket = false, closed = false
        for char in value {
            switch char {
            case "[":
                guard !bracket, field.isEmpty, !closed else { return nil }
                bracket = true
            case "]":
                guard bracket else { return nil }
                bracket = false; closed = true
            case ":" where !bracket:
                parts.append(field); field = ""; closed = false
            default:
                guard !closed, !char.isWhitespace else { return nil }
                field.append(char)
            }
        }
        guard !bracket else { return nil }
        parts.append(field)
        return parts
    }

    private static func port(_ value: String, allowZero: Bool = false) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let n = UInt16(value), allowZero || n != 0 else { return nil }
        return Int(n)
    }

    /// Allowlist numeric loopback, LAN, link-local and shared address space only.
    /// No resolver: a private DNS name or scoped identifier never reaches a model.
    private static func localHost(_ value: String) -> String? {
        if value.lowercased() == "localhost" { return "localhost" }
        guard !value.contains("%"), !value.utf8.contains(0), let canonical = NetworkServicesInspector.numericAddress(value) else { return nil }
        if canonical.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, canonical, &address) == 1 else { return nil }
            let local = withUnsafeBytes(of: address) {
                $0[0] & 0xfe == 0xfc || ($0[0] == 0xfe && $0[1] & 0xc0 == 0x80)
            }
            return local || canonical == "::1" ? canonical : nil
        }
        let numbers = canonical.split(separator: ".").compactMap { UInt8($0) }
        guard numbers.count == 4 else { return nil }
        let (a, b) = (numbers[0], numbers[1])
        return a == 127 || a == 10 || (a == 172 && (16...31).contains(b)) ||
            (a == 192 && b == 168) || (a == 169 && b == 254) || (a == 100 && (64...127).contains(b)) ? canonical : nil
    }

    /// A relative --config belongs to the agent's working directory, not PurrCore's.
    static func configPath(_ path: String, in process: ServiceProcess) -> String? {
        guard !path.isEmpty else { return nil }
        if path.hasPrefix("/") { return path }
        guard let pid = process.pid, pid > 0, let uid = process.uid,
              let birth = process.startTime, birth >= 1_000_000 else { return nil }
        let expected = ProcessIdentity(pid: pid, uid: uid, seconds: birth / 1_000_000, microseconds: birth % 1_000_000)
        guard let directory = ServiceWorkingDirectory.verifiedPath(for: expected) else { return nil }
        // Never standardize away "..": readConfig must reject directory traversal.
        let relative = path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        return directory + "/" + relative
    }

    /// Open a regular YAML file beneath a trusted root, never through an interior symlink.
    /// O_NONBLOCK matters: checking the file type *after* a blocking FIFO open is too late.
    static func readConfig(_ path: String, allowedRoots: [String] = [
        FileManager.default.homeDirectoryForCurrentUser.path, "/etc", "/private/etc",
        "/opt/homebrew/etc/cloudflared", "/usr/local/etc/cloudflared"
    ]) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
              ["yaml", "yml"].contains((path as NSString).pathExtension.lowercased()),
              let root = allowedRoots.first(where: { path.hasPrefix($0 + "/") }) else { return nil }
        // Bypass only these exact system aliases (macOS /etc and /var), never resolve
        // arbitrary symlinks in a Homebrew config directory, its ancestors, or a home.
        let physicalRoot: String
        if ["/etc", "/var"].contains(where: { root == $0 || root.hasPrefix($0 + "/") }) {
            physicalRoot = "/private" + root
        } else { physicalRoot = root }
        let directory = open(physicalRoot, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        let relative = path.dropFirst(root.count).drop(while: { $0 == "/" })
        guard !relative.isEmpty else { return nil }
        let fd = openat(directory, String(relative), O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        let limit = 256 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (info.st_uid == getuid() || info.st_uid == 0), (0...limit).contains(Int(info.st_size)) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 8192), data = Data()
        while data.count <= limit {
            let count = read(fd, &bytes, min(bytes.count, limit - data.count + 1))
            if count == 0 { return String(data: data, encoding: .utf8) }
            if count < 0 { if errno == EINTR { continue }; return nil }
            data.append(contentsOf: bytes.prefix(count))
        }
        return nil
    }

    /// Deliberately narrow YAML reader: only direct entries in one top-level ingress list.
    /// No aliases, interpolation, includes, tags, or credential references are followed.
    static func ingress(_ yaml: String) -> [ServiceRoute] {
        guard yaml.utf8.count <= 256 * 1024 else { return [] }
        var inIngress = false, indent: Int?, fieldIndent = 0, invalidEntry = false
        var route: ServiceRoute?, routes = [ServiceRoute]()
        var frontend: URL?, sawHostname = false
        func finish() {
            if !invalidEntry, var rule = route {
                rule.probeURL = frontend
                if !routes.contains(rule) { routes.append(rule) }
            }
            route = nil
            frontend = nil
            sawHostname = false
            invalidEntry = false
        }
        for raw in yaml.split(whereSeparator: \.isNewline) {
            let line = raw.drop(while: { $0 == " " })
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let level = raw.count - line.count
            if !inIngress {
                guard level == 0 else { continue }
                if line.prefix(while: { $0 != "#" }).trimmingCharacters(in: .whitespaces) == "ingress:" {
                    inIngress = true
                }
                continue
            }
            if level == 0, !line.hasPrefix("- ") { break }
            let field: Substring
            if line.hasPrefix("- "), indent == nil || level == indent {
                finish()
                indent = level
                let content = line.dropFirst().drop(while: { $0 == " " })
                fieldIndent = level + line.count - content.count
                field = content
            } else if indent != nil, level == fieldIndent { field = line }
            else { continue } // e.g. originRequest, nested options
            let isHost = field.hasPrefix("hostname:")
            let keyLength = isHost ? 9 : 8
            guard (isHost || field.hasPrefix("service:")),
                  field.count == keyLength || field.dropFirst(keyLength).first?.isWhitespace == true else { continue }
            var value = field.dropFirst(keyLength).trimmingCharacters(in: .whitespaces)
            if let comment = value.range(of: " #") { value = String(value[..<comment.lowerBound]) }
            value = value.trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "\"" || quote == "'" {
                guard value.count > 1, value.last == quote else { invalidEntry = true; continue }
                value = String(value.dropFirst().dropLast())
            }
            if isHost {
                // Duplicate or wildcard hostname rules still identify a local backend,
                // but cannot safely identify one concrete, configured HTTPS frontend.
                frontend = sawHostname ? nil : ServiceRoute.httpsProbeURL(host: value)
                sawHostname = true
                continue
            }
            guard route == nil else { invalidEntry = true; continue }
            route = backendRoute(value)
            if route == nil { invalidEntry = true }
        }
        finish()
        return routes
    }

    private static func backendRoute(_ value: String) -> ServiceRoute? {
        guard !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              let input = URLComponents(string: value),
              let scheme = input.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = input.host else { return nil }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard let safe = localHost(host) else { return nil }
        // URLComponents.port may return nil for an explicitly malformed port. Never interpret
        // such an authority as an implicit default port.
        guard let authority = value.range(of: "://").map({ value[$0.upperBound...].prefix(while: { !"/?#".contains($0) }) }),
              let hostPort = authority.split(separator: "@", omittingEmptySubsequences: false).last else { return nil }
        let suffix: Substring
        if hostPort.hasPrefix("[") {
            guard let end = hostPort.firstIndex(of: "]") else { return nil }
            suffix = hostPort[hostPort.index(after: end)...]
        } else { suffix = hostPort.drop(while: { $0 != ":" }) }
        let n: Int
        if suffix.isEmpty { n = scheme == "https" ? 443 : 80 }
        else {
            guard suffix.first == ":", let parsed = port(String(suffix.dropFirst())) else { return nil }
            n = parsed
        }
        let target = ServiceEndpoint(host: safe, port: n)
        // Reconstruct rather than redact. Never pass on userinfo, path, query, fragment or hostname.
        let openable = input.user == nil && input.password == nil && input.query == nil && input.fragment == nil &&
            (input.path.isEmpty || input.path == "/")
        return ServiceRoute(kind: .cloudflare, target: target,
                            browserURL: openable ? URL(string: "\(scheme)://\(target.address)") : nil)
    }
}
