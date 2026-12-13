import XCTest
@testable import PurrCoreCore

final class ServiceRowsTests: XCTestCase {
    private func listener(_ pid: Int32, _ port: Int, name: String = "test", binding: ServiceBinding = .loopback,
                          routes: [ServiceRoute] = [], traffic: UInt64? = nil, memory: UInt64? = nil) -> ServiceListener {
        let process = ServiceProcess(pid: pid, reportedName: name, memoryBytes: memory,
                                     traffic: traffic.map { ServiceTraffic(bytesIn: 0, bytesOut: $0) })
        return ServiceListener(kind: .tcpListener, family: .ipv4, endpoint: .init(host: binding == .loopback ? "127.0.0.1" : "*", port: port),
                               process: process, binding: binding, routes: routes)
    }
    private func snapshot(_ sockets: [ServiceListener], _ tunnels: [ServiceTunnel] = []) -> NetworkServicesSnapshot {
        NetworkServicesSnapshot(date: .distantPast, listeners: sockets, tunnels: tunnels, tcpState: .available,
                                udpState: .notRequested, firewall: .unavailable, tailscale: .notInstalled,
                                serveState: .notRequested, funnelState: .notRequested, passiveState: .available)
    }

    func testExposedExcludesLocalForwardsAndPassiveAgents() {
        let local = listener(1, 631)
        let routed = listener(2, 11434, routes: [.init(kind: .funnel)])
        let lan = listener(3, 80, binding: .all(.ipv4))
        let kinds: [ServiceRouteKind] = [.agent, .sshLocal, .sshDynamic, .funnel, .serve, .cloudflare, .sshRemote]
        let tunnels = kinds.enumerated().map { index, kind in
            ServiceTunnel(process: .init(pid: Int32(4 + index)), routes: [.init(kind: kind)])
        }
        let passive = ServiceTunnel(process: .init(pid: 11, reportedName: "ngrok"), routes: [])
        let shot = snapshot([local, routed, lan], tunnels + [passive])
        let rows = ServiceRows(snapshot: shot, query: "")
        XCTAssertEqual(ServiceFilter.allCases.map { rows.count($0) }, [11, 6, 9, 1])
        XCTAssertEqual(rows.listeners(for: .local), [local])
        XCTAssertEqual(rows.listeners(for: .tunnels), [routed])
        XCTAssertEqual(Set(rows.listeners(for: .exposed)), [routed, lan])
        XCTAssertEqual(Set(rows.tunnels(for: .exposed)), Set(tunnels.suffix(4)))
        XCTAssertEqual(rows.count(.tunnels), shot.tunnelCount)
    }

    func testSearchUsesLocalizedListenerAndTunnelTextAndQueryFilteredCounts() {
        let socket = listener(1, 1234)
        let agent = ServiceTunnel(process: .init(pid: 4, reportedName: "ssh"), routes: [.init(kind: .sshDynamic, frontendPort: 1080)])
        let shot = snapshot([socket], [agent])
        let rows = ServiceRows(snapshot: shot, query: "  ТУННЕЛЬ ", listenerText: { _ in "принтер" },
                               tunnelText: { _ in "SSH-туннель" })
        XCTAssertEqual(rows.count(.all), 1)
        XCTAssertEqual(rows.count(.tunnels), 1)
        XCTAssertTrue(rows.listeners(for: .all).isEmpty)
        XCTAssertEqual(ServiceRows(snapshot: shot, query: "127.0.0.1:1234").listeners(for: .all), [socket])
    }

    func testTrafficOrMemoryDescendingThenOtherMetricPortNamePIDWithMissingLast() {
        let topTraffic = listener(10, 3000, traffic: .max, memory: 0)
        let topMemory = listener(11, 3000, traffic: 12, memory: .max)
        let sameTraffic = listener(12, 3000, traffic: 12)
        let zero = listener(13, 3000, traffic: 0, memory: 0)
        let unknown = listener(14, 10)
        let shot = snapshot([unknown, zero, sameTraffic, topMemory, topTraffic])
        func pids(_ sort: ServiceSort) -> [Int32] {
            ServiceRows(snapshot: shot, query: "", sort: sort).listeners(for: .all).compactMap { $0.process.pid }
        }
        XCTAssertEqual(pids(.traffic), [10, 11, 12, 13, 14])
        XCTAssertEqual(pids(.memory), [11, 10, 13, 12, 14])
        XCTAssertEqual(pids(.port), [14, 10, 11, 12, 13])
        let a = listener(4, 123, name: "a"), b = listener(2, 123, name: "b"), b2 = listener(3, 123, name: "b")
        for sort in ServiceSort.allCases {
            let sorted = ServiceRows(snapshot: snapshot([b2, b, a]), query: "", sort: sort).listeners(for: .all)
            XCTAssertEqual(sorted, [a, b, b2])
        }
    }

    func testAgentSortUsesLocalForwardPortOrFirstTargetAndUnknownRanksBelowZero() {
        func tunnel(_ pid: Int32, memory: UInt64?, traffic: UInt64?, routes: [ServiceRoute]) -> ServiceTunnel {
            ServiceTunnel(process: listener(pid, 0, traffic: traffic, memory: memory).process, routes: routes)
        }
        let dynamic = tunnel(1, memory: 10, traffic: 100, routes: [.init(kind: .sshDynamic, frontendPort: 1080)])
        let local = tunnel(2, memory: nil, traffic: 0, routes: [.init(kind: .sshLocal, frontendPort: 8080)])
        let serve = tunnel(3, memory: .max, traffic: nil, routes: [
            .init(kind: .serve, frontendPort: 443, target: .init(host: "127.0.0.1", port: 3000)),
            .init(kind: .serve, target: .init(host: "127.0.0.1", port: 80))
        ])
        let passive = tunnel(4, memory: nil, traffic: nil, routes: [])
        let shot = snapshot([], [serve, passive, local, dynamic])
        XCTAssertEqual(ServiceRows(snapshot: shot, query: "", sort: .port).tunnels(for: .all), [dynamic, serve, local, passive])
        XCTAssertEqual(ServiceRows(snapshot: shot, query: "", sort: .traffic).tunnels(for: .all), [dynamic, local, serve, passive])
        XCTAssertEqual(ServiceRows(snapshot: shot, query: "", sort: .memory).tunnels(for: .all), [serve, dynamic, local, passive])
    }
}
