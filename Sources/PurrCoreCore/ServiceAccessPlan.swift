import Foundation

/// A description of a possible *user-initiated* check. Building or inspecting a plan performs no I/O.
public enum ServiceAccessPlan: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case https(URL, tailnet: Bool)
    case port(ServiceEndpoint, command: String?)
    case local(ServiceEndpoint)
    case targets([ServiceEndpoint])
    case providerHidden
    case unavailable

    // A configured HTTPS frontend can be private. Don't print its URL via interpolation, dump or Mirror.
    public var description: String {
        switch self {
        case .https(_, let tailnet): tailnet ? "Tailnet HTTPS" : "External HTTPS"
        case .port: "Bound TCP port"
        case .local: "Local TCP response"
        case .targets: "Tunnel TCP targets"
        case .providerHidden: "Provider-managed"
        case .unavailable: "Unavailable"
        }
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["check": description]) }

    public static func listener(_ row: ServiceListener) -> Self {
        if let plan = routePlan(row.routes) { return plan }
        guard row.kind == .tcpListener, (1...65535).contains(row.endpoint.port) else { return .unavailable }
        if case .all(let family) = row.binding {
            let loopback = family == .ipv6 ? "::1" : "127.0.0.1"
            return .port(.init(host: loopback, port: row.endpoint.port), command: nil)
        }
        guard let endpoint = numericEndpoint(row.endpoint), !["0.0.0.0", "::"].contains(endpoint.host) else {
            return .unavailable
        }
        if row.binding == .loopback { return row.routes.isEmpty ? .local(endpoint) : .unavailable }
        let knownLocal: Set<String>
        switch row.binding {
        case .interface, .tailscale: knownLocal = [endpoint.host]
        default: knownLocal = []
        }
        guard ServiceAccessProbe.acceptsTCP(endpoint.host, localIPs: knownLocal) else { return .unavailable }
        return .port(endpoint, command: "nc -vz \(endpoint.host) \(endpoint.port)")
    }

    public static func tunnel(_ tunnel: ServiceTunnel) -> Self {
        if let plan = routePlan(tunnel.routes) { return plan }
        return tunnel.routes.contains { $0.target != nil } ? .unavailable : .providerHidden
    }

    private static func routePlan(_ routes: [ServiceRoute]) -> Self? {
        // Prefer a public frontend over a tailnet-only one. Never probe a browser/backend URL as a frontend.
        for tailnet in [false, true] {
            for route in routes {
                let allowed = tailnet ? route.kind == .serve : route.kind == .funnel || route.kind == .cloudflare
                if allowed, let url = route.probeURL { return .https(url, tailnet: tailnet) }
            }
        }
        var targets = [ServiceEndpoint]()
        for route in routes where !route.sharedLocalEndpoint {
            guard let target = route.matchedLocalEndpoint ?? route.target,
                  let endpoint = localTarget(target), !targets.contains(endpoint) else { continue }
            targets.append(endpoint)
            if targets.count == 6 { break }
        }
        if !targets.isEmpty { return .targets(targets) }
        // A TCP connect to a shared address cannot attribute a response to the selected process.
        return routes.contains(where: \.sharedLocalEndpoint) ? .unavailable : nil
    }

    private static func numericEndpoint(_ endpoint: ServiceEndpoint) -> ServiceEndpoint? {
        let host = endpoint.host
        guard (1...65535).contains(endpoint.port), !host.contains("%"), !host.utf8.contains(0),
              let normalized = NetworkServicesInspector.numericAddress(host) else { return nil }
        return .init(host: normalized, port: endpoint.port)
    }

    private static func localTarget(_ raw: ServiceEndpoint) -> ServiceEndpoint? {
        // Only a matched socket can disambiguate localhost; never resolve names here.
        guard let endpoint = numericEndpoint(raw),
              ServiceAccessProbe.acceptsTCP(endpoint.host, localIPs: []) else { return nil }
        return endpoint
    }

    public func run() async -> [ServiceCheckOutcome] {
        await run(https: ServiceAccessProbe.https, tcp: ServiceAccessProbe.tcp)
    }

    func run(https: (URL) async -> ServiceCheckOutcome, tcp: (ServiceEndpoint) async -> ServiceCheckOutcome) async
        -> [ServiceCheckOutcome] {
        guard !Task.isCancelled else { return [] }
        switch self {
        case .https(let url, _): return [await https(url)]
        case .port(let endpoint, _), .local(let endpoint): return [await tcp(endpoint)]
        case .targets(let endpoints):
            var outcomes: [ServiceCheckOutcome] = []
            for endpoint in endpoints.prefix(6) {
                guard !Task.isCancelled else { break }
                let outcome = await tcp(endpoint)
                outcomes.append(outcome)
                if case .cancelled = outcome { break }
            }
            return outcomes
        case .providerHidden, .unavailable: return []
        }
    }
}
