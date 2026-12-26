import Foundation

public enum ServiceFilter: CaseIterable, Sendable { case all, exposed, tunnels, local }
public enum ServiceSort: CaseIterable, Sendable { case traffic, memory, port }

/// A projection of one in-memory snapshot. Columns refer to the owning process, not per-port usage.
public struct ServiceRows: Sendable {
    public struct LocalhostConflict: Identifiable, Sendable {
        public let kind: ServiceSocketKind
        public let port: Int
        public let ipv4: ServiceProcess
        public let ipv6: ServiceProcess
        public var id: String { "\(kind.rawValue):\(port)" }
    }

    /// Use the whole snapshot: a search may hide one of the two owners.
    public static func localhostConflicts(in snapshot: NetworkServicesSnapshot) -> [LocalhostConflict] {
        let local = snapshot.listeners.filter {
            ($0.process.pid ?? 0) > 0 && ($0.endpoint.host == "127.0.0.1" || $0.endpoint.host == "::1")
        }
        let groups = Dictionary(grouping: local) { "\($0.kind.rawValue):\($0.endpoint.port)" }
        return groups.values.compactMap { rows -> LocalhostConflict? in
            for v4 in rows where v4.endpoint.host == "127.0.0.1" {
                if let v6 = rows.first(where: { $0.endpoint.host == "::1" && $0.process.pid != v4.process.pid }) {
                    return LocalhostConflict(kind: v4.kind, port: v4.endpoint.port, ipv4: v4.process, ipv6: v6.process)
                }
            }
            return nil
        }.sorted { ($0.port, $0.kind.rawValue) < ($1.port, $1.kind.rawValue) }
    }

    private let sockets: [ServiceListener]
    private let agents: [ServiceTunnel]

    public init(snapshot: NetworkServicesSnapshot, query: String, sort: ServiceSort = .traffic,
                listenerText: (ServiceListener) -> String = { _ in "" },
                tunnelText: (ServiceTunnel) -> String = { _ in "" }) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ text: String) -> Bool { text.localizedCaseInsensitiveContains(term) }
        sockets = snapshot.listeners.filter { row in
            term.isEmpty || matches([row.process.reportedName, row.process.executableName,
                                     row.endpoint.address, listenerText(row)].compactMap { $0 }.joined(separator: " "))
        }.sorted { lhs, rhs in
            Self.precedes(lhs.process, port: lhs.endpoint.port, id: lhs.id,
                          rhs.process, port: rhs.endpoint.port, id: rhs.id, sort: sort)
        }
        agents = snapshot.tunnels.filter { row in
            term.isEmpty || matches([row.agentName, row.process.reportedName, row.process.executableName,
                                     tunnelText(row)].compactMap { $0 }.joined(separator: " "))
        }.sorted { lhs, rhs in
            Self.precedes(lhs.process, port: Self.port(lhs), id: lhs.id,
                          rhs.process, port: Self.port(rhs), id: rhs.id, sort: sort)
        }
    }

    private static func port(_ tunnel: ServiceTunnel) -> Int? {
        if tunnel.routes.count == 1, let route = tunnel.routes.first,
           route.kind == .sshLocal || route.kind == .sshDynamic { return route.frontendPort }
        return tunnel.routes.lazy.compactMap { $0.target?.port }.first
    }

    private static func precedes(_ a: ServiceProcess, port ap: Int?, id ai: @autoclosure () -> String,
                                 _ b: ServiceProcess, port bp: Int?, id bi: @autoclosure () -> String, sort: ServiceSort) -> Bool {
        // Relational comparisons (no negation, subtraction, or nil-as-zero sentinel).
        func descending(_ x: UInt64?, _ y: UInt64?) -> Bool? {
            guard x != y else { return nil }
            guard let x else { return false }
            guard let y else { return true }
            return x > y
        }
        switch sort {
        case .traffic:
            if let order = descending(a.traffic?.total, b.traffic?.total) ??
                descending(a.memoryBytes, b.memoryBytes) { return order }
        case .memory:
            if let order = descending(a.memoryBytes, b.memoryBytes) ??
                descending(a.traffic?.total, b.traffic?.total) { return order }
        case .port: break
        }
        if ap != bp { return (ap ?? .max) < (bp ?? .max) }
        let an = a.reportedName ?? a.executableName ?? "", bn = b.reportedName ?? b.executableName ?? ""
        if an != bn { return an < bn }
        if a.pid != b.pid { return (a.pid.map(Int.init) ?? .max) < (b.pid.map(Int.init) ?? .max) }
        return ai() < bi()
    }

    public func listeners(for filter: ServiceFilter) -> [ServiceListener] {
        switch filter {
        case .all: sockets
        case .exposed: sockets.filter { $0.binding != .loopback || !$0.routes.isEmpty }
        case .tunnels: sockets.filter { !$0.routes.isEmpty }
        case .local: sockets.filter { $0.binding == .loopback && $0.routes.isEmpty }
        }
    }

    public func tunnels(for filter: ServiceFilter) -> [ServiceTunnel] {
        switch filter {
        case .all, .tunnels: agents
        case .local: []
        case .exposed:
            agents.filter { tunnel in
                tunnel.routes.contains { [.funnel, .serve, .cloudflare, .sshRemote].contains($0.kind) }
            }
        }
    }
    public func count(_ filter: ServiceFilter) -> Int { listeners(for: filter).count + tunnels(for: filter).count }
}
