import Foundation
import XCTest
@testable import PurrCoreCore

final class ServiceAccessPlanTests: XCTestCase {
    private func endpoint(_ host: String, _ port: Int = 443) -> ServiceEndpoint {
        ServiceEndpoint(host: host, port: port)
    }
    private func row(_ host: String, _ binding: ServiceBinding, _ routes: [ServiceRoute] = [],
                     kind: ServiceSocketKind = .tcpListener) -> ServiceListener {
        ServiceListener(kind: kind, family: host.contains(":") ? .ipv6 : .ipv4, endpoint: endpoint(host),
                        process: ServiceProcess(), binding: binding, routes: routes)
    }
    private func tunnel(_ routes: [ServiceRoute]) -> ServiceTunnel {
        ServiceTunnel(process: .init(pid: 90, reportedName: "agent"), routes: routes)
    }

    func testLocalhostSplitOwnersProbeOnlyTheSelectedSocket() async {
        let route = ServiceRoute(kind: .sshRemote, target: endpoint("localhost"))
        var rows = [row("127.0.0.1", .loopback), row("::1", .loopback)]
        rows[0].process.pid = 80
        rows[1].process.pid = 81
        XCTAssertTrue(NetworkServicesCollector.attach([tunnel([route])], to: &rows, localIPs: []).isEmpty)
        for listener in rows {
            XCTAssertEqual(listener.routes.first?.target, route.target)
            XCTAssertEqual(listener.routes.first?.matchedLocalEndpoint, listener.endpoint)
            XCTAssertEqual(listener.routes.first?.ambiguousLocalTarget, true)
            let plan = ServiceAccessPlan.listener(listener)
            var checked: [ServiceEndpoint] = []
            _ = await plan.run(https: { _ in XCTFail(); return .failed },
                               tcp: { checked.append($0); return .connected(1) })
            XCTAssertEqual(checked, [listener.endpoint])
        }
    }

    func testBrowserCannotBypassSplitSharedOrUnspecifiedSocketOwnership() throws {
        for (host, listeners) in [
            ("localhost", [row("127.0.0.1", .loopback), row("::1", .loopback)]),
            ("localhost", [row("0.0.0.0", .all(.ipv4)), row("::", .all(.ipv6))]),
            ("127.0.0.1", [row("127.0.0.1", .loopback), row("0.0.0.0", .all(.ipv4))]),
            ("0.0.0.0", [row("0.0.0.0", .all(.ipv4))]),
            ("::", [row("::", .all(.ipv6))])
        ] {
            var rows = listeners
            for i in rows.indices { rows[i].process.pid = Int32(80 + i) }
            let target = endpoint(host)
            let url = try XCTUnwrap(URL(string: "http://" + target.address))
            let route = ServiceRoute(kind: .serve, target: target, browserURL: url)
            XCTAssertTrue(NetworkServicesCollector.attach([tunnel([route])], to: &rows, localIPs: []).isEmpty)
            XCTAssertTrue(rows.allSatisfy { !$0.routes.isEmpty && $0.routes.allSatisfy { $0.browserURL == nil } }, host)
        }
        var rows = [row("127.0.0.1", .loopback)]
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:443"))
        let route = ServiceRoute(kind: .serve, target: rows[0].endpoint, browserURL: url)
        _ = NetworkServicesCollector.attach([tunnel([route])], to: &rows, localIPs: [])
        XCTAssertEqual(rows[0].routes.first?.browserURL, url)
    }

    func testSharedEndpointCannotProveWhichListenerResponded() {
        for host in ["localhost", "127.0.0.1"] {
            let route = ServiceRoute(kind: .sshRemote, target: endpoint(host))
            for other in [row("127.0.0.1", .loopback), row("0.0.0.0", .all(.ipv4))] {
                var rows = [row("127.0.0.1", .loopback), other]
                rows[0].process.pid = 80
                rows[1].process.pid = 81
                XCTAssertTrue(NetworkServicesCollector.attach([tunnel([route])], to: &rows, localIPs: []).isEmpty)
                for listener in rows {
                    XCTAssertEqual(listener.routes.first?.ambiguousLocalTarget, true)
                    XCTAssertEqual(ServiceAccessPlan.listener(listener), .unavailable)
                }
            }
        }
    }

    func testSingleDualStackListenerIsNotMultipleOwners() {
        var rows = [row("::", .all(.dual))]
        let route = ServiceRoute(kind: .sshRemote, target: endpoint("localhost"))
        XCTAssertTrue(NetworkServicesCollector.attach([tunnel([route])], to: &rows, localIPs: []).isEmpty)
        XCTAssertFalse(rows[0].routes.contains(where: \.ambiguousLocalTarget))
        XCTAssertEqual(ServiceAccessPlan.listener(rows[0]), .targets([endpoint("127.0.0.1"), endpoint("::1")]))
    }

    func testLocalhostNeedsEvidenceAndRespectsIPv6WildcardAndDistinctFrontends() {
        let routes = [443, 8443].map { ServiceRoute(kind: .serve, frontendPort: $0, target: endpoint("localhost")) }
        XCTAssertEqual(ServiceAccessPlan.tunnel(tunnel(routes)), .unavailable)
        for listener in [row("::1", .loopback), row("::", .all(.ipv6))] {
            var rows = [listener]
            XCTAssertTrue(NetworkServicesCollector.attach([tunnel(routes + routes)], to: &rows, localIPs: []).isEmpty)
            XCTAssertEqual(rows[0].routes.map(\.frontendPort), [443, 8443])
            XCTAssertEqual(rows[0].routes.first?.ambiguousLocalTarget, false)
            XCTAssertEqual(ServiceAccessPlan.listener(rows[0]), .targets([endpoint("::1")]))
        }
    }

    func testConfiguredHTTPSFrontendsWinAndOnlyOneHTTPSRequestIsScheduledOnClick() async throws {
        let privateURL = try XCTUnwrap(ServiceRoute.httpsProbeURL(host: "identity.private.ts.net"))
        let publicURL = try XCTUnwrap(ServiceRoute.httpsProbeURL(host: "edge.example.org"))
        let serve = ServiceRoute(kind: .serve, target: endpoint("127.0.0.1"), probeURL: privateURL)
        let funnel = ServiceRoute(kind: .funnel, target: endpoint("::1"), probeURL: publicURL)
        var requests = [URL]()
        let publicPlan = ServiceAccessPlan.listener(row("127.0.0.1", .loopback, [serve, funnel]))
        XCTAssertEqual(publicPlan, .https(publicURL, tailnet: false))
        let privatePlan = ServiceAccessPlan.tunnel(tunnel([serve]))
        XCTAssertEqual(privatePlan, .https(privateURL, tailnet: true))
        var printed = ""
        dump(privatePlan, to: &printed)
        XCTAssertFalse((String(reflecting: privatePlan) + String(describing: privatePlan) + printed).contains("identity.private"))
        XCTAssertTrue(requests.isEmpty)
        let outcome = await publicPlan.run(https: { requests.append($0); return .http(403, 10) },
                                           tcp: { _ in XCTFail("No backend fallthrough"); return .failed })
        XCTAssertEqual(requests, [publicURL])
        XCTAssertEqual(outcome, [.http(403, 10)])
        XCTAssertEqual(ServiceAccessPlan.tunnel(tunnel([.init(kind: .cloudflare, probeURL: publicURL)])),
                       .https(publicURL, tailnet: false))
    }

    func testBoundTCPFamiliesCopyOnlyConcreteNonLoopback() async {
        let port = endpoint("192.168.10.2")
        XCTAssertEqual(ServiceAccessPlan.listener(row(port.host, .interface("en0"))),
                       .port(port, command: "nc -vz 192.168.10.2 443"))
        XCTAssertEqual(ServiceAccessPlan.listener(row("*", .all(.ipv4))), .port(endpoint("127.0.0.1"), command: nil))
        XCTAssertEqual(ServiceAccessPlan.listener(row("::", .all(.ipv6))), .port(endpoint("::1"), command: nil))
        XCTAssertEqual(ServiceAccessPlan.listener(row("*", .all(.dual))), .port(endpoint("127.0.0.1"), command: nil))
        let plan = ServiceAccessPlan.listener(row("::1", .loopback))
        XCTAssertEqual(plan, .local(endpoint("::1")))
        var destinations = [ServiceEndpoint]()
        let outcome = await plan.run(https: { _ in XCTFail(); return .failed },
                                     tcp: { destinations.append($0); return .connected(8) })
        XCTAssertEqual(destinations, [endpoint("::1")])
        XCTAssertEqual(outcome, [.connected(8)])
        XCTAssertEqual(ServiceAccessPlan.listener(row("192.168.1.1;echo", .address)), .unavailable)
    }

    func testTargetsNeverUseDNSBackendURLsPublicArbitraryAddressesOrMoreThanSix() async {
        let raw = ["192.168.0.8", "localhost", "127.0.0.1", "8.8.8.8", "::ffff:8.8.8.8", "::", "0.0.0.0",
                   "private.example.net", "fd7a::1", "10.5.0.3", "::1", "172.16.0.1", "192.168.0.15"]
        let routes = raw.map { ServiceRoute(kind: .sshRemote, target: endpoint($0),
                                            browserURL: URL(string: "https://127.0.0.1:443")) }
        let targets = ["192.168.0.8", "127.0.0.1", "fd7a::1", "10.5.0.3", "::1", "172.16.0.1"].map { endpoint($0) }
        let plan = ServiceAccessPlan.tunnel(tunnel(routes))
        XCTAssertEqual(plan, .targets(targets))
        XCTAssertEqual(ServiceAccessPlan.listener(row("::1", .loopback, routes)), plan)
        var checked = [ServiceEndpoint]()
        let outcomes = await plan.run(https: { _ in XCTFail("No frontend HTTPS origin"); return .failed },
                                      tcp: { checked.append($0); return .timeout })
        XCTAssertEqual(checked, targets)
        XCTAssertEqual(outcomes, Array(repeating: .timeout, count: 6))
    }

    func testNoTargetsFallsBackWithoutProbingUDPorProvider() async {
        let plans = [ServiceAccessPlan.listener(row("127.0.0.1", .loopback, kind: .udpBound)),
                     ServiceAccessPlan.tunnel(tunnel([])), ServiceAccessPlan.tunnel(tunnel([.init(kind: .agent)]))]
        XCTAssertEqual(plans, [.unavailable, .providerHidden, .providerHidden])
        let unknownRoute = ServiceRoute(kind: .sshRemote)
        XCTAssertEqual(ServiceAccessPlan.listener(row("127.0.0.1", .loopback, [unknownRoute])), .unavailable)
        for plan in plans {
            let outcomes = await plan.run(https: { _ in XCTFail(); return .failed }, tcp: { _ in XCTFail(); return .failed })
            XCTAssertTrue(outcomes.isEmpty)
        }
    }

    func testCancelledTaskNeverSchedulesNextTarget() async {
        let targets = [endpoint("127.0.0.1", 1), endpoint("::1", 2)]
        let result = await Task {
            await ServiceAccessPlan.targets(targets).run(https: { _ in XCTFail(); return .failed }, tcp: { value in
                XCTAssertEqual(value, targets[0])
                withUnsafeCurrentTask { $0?.cancel() }
                return .cancelled
            })
        }.value
        XCTAssertEqual(result, [.cancelled])
        let preCancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ServiceAccessPlan.targets(targets).run(https: { _ in XCTFail(); return .failed },
                                                                 tcp: { _ in XCTFail(); return .failed })
        }.value
        XCTAssertTrue(preCancelled.isEmpty)
    }
}
