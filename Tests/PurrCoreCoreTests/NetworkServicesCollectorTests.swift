import Foundation
import XCTest
@testable import PurrCoreCore

final class NetworkServicesCollectorTests: XCTestCase {
    typealias Collector = NetworkServicesCollector
    typealias Output = ServiceProbeSession.Output

    private func ok(_ text: String) -> Output { .init(status: 0, stdout: text, stderr: "") }

    func testStatusOnlyProjectsActiveSelfIPs() {
        let json = #"{"BackendState":"Running","TailscaleIPs":["100.82.3.4","fd7a::a","peer.secret"],"Peer":{"secret":{"TailscaleIPs":["100.66.0.2"]}},"User":{"login":"alice"}}"#
        let (state, ips) = Collector.parseStatus(ok(json))
        XCTAssertEqual(state, .running)
        XCTAssertEqual(ips, ["100.82.3.4", "fd7a::a"])
        let stopped = Collector.parseStatus(ok(json.replacingOccurrences(of: "Running", with: "Stopped")))
        XCTAssertEqual(stopped.0, .stopped)
        XCTAssertTrue(stopped.1.isEmpty)
        XCTAssertEqual(Collector.parseStatus(ok("{}")).0, .failed)
        let unsupported = Output(status: 1, stdout: "", stderr: "flag provided but not defined: --json")
        XCTAssertEqual(Collector.parseStatus(unsupported).0, .unsupported)
        XCTAssertEqual(Collector.parseStatus(.failed).0, .failed)
    }

    private let config = #"""
        {"TCP":{"443":{"HTTPS":true},"9443":{"HTTPS":true},"10000":{"TCPForward":"[::1]:5900"}},
         "Web":{"private-node:443":{"Handlers":{"/private-key":{"Proxy":"http://127.0.0.1:11434"}}},
                "private-node:9443":{"Handlers":{"/":{"Proxy":"https://alice:pass@localhost:4178/token?key=secret"}}}},
         "AllowFunnel":{"private-node:443":true,"private-node:9443":false}}
        """#

    func testFunnelAndServeAreDistinctAndSecretsNeverLeaveBoundary() throws {
        let (s, serve) = Collector.parseRoutes(ok(config), kind: .serve)
        let (f, funnel) = Collector.parseRoutes(ok(config), kind: .funnel)
        XCTAssertEqual(s, .available); XCTAssertEqual(f, .available)
        XCTAssertEqual(funnel.count, 1)
        XCTAssertEqual(funnel.first?.frontendPort, 443)
        XCTAssertEqual(funnel.first?.target?.address, "127.0.0.1:11434")
        XCTAssertEqual(funnel.first?.browserURL?.absoluteString, "http://127.0.0.1:11434")
        XCTAssertEqual(Set(serve.compactMap(\.target?.address)), ["localhost:4178", "[::1]:5900"])
        XCTAssertTrue(serve.allSatisfy { $0.browserURL == nil })
        let rendered = String(reflecting: serve + funnel)
        for word in ["private-node", "alice", "pass@", "secret", "private-key", "token?"] {
            XCTAssertFalse(rendered.contains(word))
        }
    }

    func testEmptyUnsupportedAndFailedRouteReadsDiffer() {
        XCTAssertEqual(Collector.parseRoutes(ok("{}"), kind: .serve).0, .noRoutes)
        XCTAssertEqual(Collector.parseRoutes(ok("null"), kind: .serve).0, .noRoutes)
        XCTAssertEqual(Collector.parseRoutes(ok(config.replacingOccurrences(of: "true,", with: "false,")), kind: .funnel).0, .noRoutes)
        XCTAssertEqual(Collector.parseRoutes(ok("not json"), kind: .serve).0, .failed)
        XCTAssertEqual(Collector.parseRoutes(ok(#"{"unexpected":1}"#), kind: .serve).0, .unsupported)
        XCTAssertEqual(Collector.parseRoutes(.init(status: 1, stdout: "", stderr: "unknown subcommand"), kind: .serve).0, .unsupported)
        for malformed in [#"{"AllowFunnel":{"host:443":1}}"#, #"{"Web":[]}"#,
                          #"{"Web":{"host:443":{"Handlers":42}}}"#, #"{"TCP":{"8000":{"TCPForward":false}}}"#,
                          #"{"Foreground":"#] {
            XCTAssertEqual(Collector.parseRoutes(ok(malformed), kind: .serve).0, .failed)
        }
        let unix = #"{"TCP":{"5000":{"TCPForward":"unix:/home/private/secrets"}}}"#
        XCTAssertEqual(Collector.parseRoutes(ok(unix), kind: .serve).0, .unsupported)
        XCTAssertTrue(Collector.parseRoutes(ok(unix), kind: .serve).1.isEmpty)
    }

    func testFirewallNeverTreatsAmbiguousOrUnavailableOutputAsDisabled() {
        XCTAssertEqual(Collector.firewall(ok("Firewall is enabled. (State = 1)")), .enabled)
        XCTAssertEqual(Collector.firewall(ok("Firewall is disabled. (State = 0)")), .disabled)
        XCTAssertEqual(Collector.firewall(ok("Unknown operation")), .unavailable)
        XCTAssertEqual(Collector.firewall(.init(status: 1, stdout: "Firewall is disabled.", stderr: "")), .unavailable)
    }

    func testRouteAttachmentRequiresTCPAddressAndAddressFamily() {
        func row(_ host: String, _ family: ServiceFamily, _ binding: ServiceBinding, _ kind: ServiceSocketKind = .tcpListener) -> ServiceListener {
            .init(kind: kind, family: family, endpoint: .init(host: host, port: 11434), process: .init(), binding: binding)
        }
        let funnel = ServiceRoute(kind: .funnel, frontendPort: 443, target: .init(host: "127.0.0.1", port: 11434))
        let serve = ServiceRoute(kind: .serve, frontendPort: 443, target: .init(host: "100.80.24.1", port: 11434))
        let unmatched = ServiceRoute(kind: .sshRemote, target: .init(host: "192.168.9.9", port: 11434))
        let tunnel = ServiceTunnel(process: .init(reportedName: "Tailscale"), routes: [funnel, serve, unmatched])
        let agent = ServiceTunnel(process: .init(reportedName: "node"), routes: [], agentName: "localtunnel")
        var sockets = [row("127.0.0.1", .ipv4, .loopback), row("*", .ipv6, .all(.ipv6)),
                       row("*", .ipv4, .all(.ipv4)), row("*", .dual, .all(.dual), .udpBound)]
        let result = Collector.attach([tunnel, agent], to: &sockets, localIPs: ["100.80.24.1"])
        var shared = funnel
        shared.ambiguousLocalTarget = true
        shared.sharedLocalEndpoint = true
        XCTAssertEqual(sockets.map(\.routes), [[shared], [], [shared, serve], []])
        XCTAssertEqual(result.map(\.routes), [[unmatched], []])
        XCTAssertEqual(result.last?.agentName, "localtunnel")
    }

    func testOnlyRequestedCollectorsLaunchAndProcessLookupIsDeduplicated() throws {
        let tcp = """
        Proto Recv-Q Send-Q Local Address Foreign Address (state) pid
        tcp4 0 0 *.22 *.* LISTEN 1
        tcp4 0 0 127.0.0.1.23 *.* LISTEN 1
        """
        for udp in [false, true] {
            var commands = [[String]](), lookups = [Int32]()
            let snapshot = try XCTUnwrap(Collector.collect(includeUDP: udp, cancelled: { false }, command: { path, args in
                commands.append([path] + args)
                switch args {
                case ["-anv", "-p", "tcp"]: return self.ok(tcp)
                case ["-anv", "-p", "udp"]: return self.ok("Proto Recv-Q Send-Q Local Address Foreign Address pid")
                case ["status", "--json"]: return self.ok(#"{"BackendState":"Running","TailscaleIPs":["100.64.0.1"]}"#)
                case ["--getglobalstate"]: return self.ok("Firewall is disabled.")
                default: return self.ok("{}")
                }
            }, cliPath: "/fixture/tailscale", nativeSockets: { _, _, _ in
                XCTFail("Recognized empty netstat output does not need a fallback"); return (.failed, [])
            }, interfaces: { [:] }, lookup: { pid, _ in
                lookups.append(pid); return .init(pid: pid)
            }, inspect: { _, identity in
                _ = identity(1, "launchd")
                let route = ServiceRoute(kind: .sshRemote, target: .init(host: "127.0.0.1", port: 23))
                return (.available, [1, 2].map { .init(process: .init(pid: $0, reportedName: "ssh"), routes: [route]) })
            }))
            XCTAssertEqual(lookups, [1])
            XCTAssertEqual(snapshot.tcpCount, 2)
            XCTAssertTrue(snapshot.tunnels.isEmpty)
            XCTAssertEqual(snapshot.tunnelCount, 1, "The two agents match one listener row in the tunnel filter")
            XCTAssertEqual(snapshot.passiveState, .available)
            XCTAssertEqual(snapshot.udpState, udp ? .available : .notRequested)
            XCTAssertEqual(snapshot.serveState, .noRoutes)
            XCTAssertEqual(snapshot.funnelState, .noRoutes)
            XCTAssertEqual(commands, [["/usr/sbin/netstat", "-anv", "-p", "tcp"]] +
                           (udp ? [["/usr/sbin/netstat", "-anv", "-p", "udp"]] : []) +
                           [["/usr/libexec/ApplicationFirewall/socketfilterfw", "--getglobalstate"],
                            ["/fixture/tailscale", "status", "--json"], ["/fixture/tailscale", "serve", "status", "--json"],
                            ["/fixture/tailscale", "funnel", "status", "--json"]])
        }
    }

    func testStoppedMissingAndCancelledDoNotLaunchRouteReads() throws {
        for cli in [nil, "/fixture/tailscale"] as [String?] {
            let result = try XCTUnwrap(Collector.collect(includeUDP: false, cancelled: { false }, command: { _, args in
                XCTAssertFalse(args.contains("serve") || args.contains("funnel"))
                if args == ["status", "--json"] { return self.ok(#"{"BackendState":"Stopped"}"#) }
                return .failed
            }, cliPath: cli, nativeSockets: { _, _, _ in (.denied, []) }, interfaces: { [:] }, inspect: { _, _ in (.denied, []) }))
            XCTAssertEqual(result.tailscale, cli == nil ? .notInstalled : .stopped)
            XCTAssertEqual(result.serveState, .notRequested)
            XCTAssertEqual(result.passiveState, .denied)
        }
        var launches = 0
        XCTAssertNil(Collector.collect(includeUDP: true, cancelled: { launches > 0 }, command: { _, _ in
            launches += 1; return .failed
        }, cliPath: nil, nativeSockets: { _, _, _ in XCTFail(); return (.failed, []) }, interfaces: { XCTFail(); return [:] }, inspect: { _, _ in XCTFail(); return (.failed, []) }))
        XCTAssertEqual(launches, 1)
    }

    private let header = "Proto Recv-Q Send-Q Local Address Foreign Address (state) pid"
    private var denied: Output { Output(status: 1, stdout: "", stderr: "netstat: Operation not permitted") }
    private func nativeRow(_ kind: ServiceSocketKind = .tcpListener) -> ServiceListener {
        .init(kind: kind, family: .ipv4, endpoint: .init(host: "127.0.0.1", port: 4177),
              process: .init(pid: 71, reportedName: "Fixture", executableName: "fixture-server", uid: 501, startTime: 12345),
              binding: .loopback)
    }

    func testUserOnlyFallbackAttachesCloudflareAndPreservesNativeIdentity() throws {
        let row = nativeRow(), origin = URL(string: "http://localhost:4177")!
        let route = ServiceRoute(kind: .cloudflare, target: .init(host: "localhost", port: 4177), browserURL: origin)
        var calls = 0
        let result = try XCTUnwrap(Collector.collect(includeUDP: false, cancelled: { false }, command: { _, args in
            args.last == "tcp" ? self.denied : .failed
        }, cliPath: nil, nativeSockets: { tcp, udp, _ in
            calls += 1; XCTAssertTrue(tcp); XCTAssertFalse(udp)
            return (.userOnly, [row])
        }, interfaces: { [:] }, lookup: { _, _ in
            XCTFail("Native metadata must not be overwritten by a second PID lookup"); return .init()
        }, inspect: { _, _ in
            (.available, [.init(process: .init(reportedName: "cloudflared"), routes: [route])])
        }))
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(result.tcpState, .userOnly)
        XCTAssertEqual(result.udpState, .notRequested)
        XCTAssertEqual(result.listeners.map(\.process), [row.process])
        let attached = try XCTUnwrap(result.listeners.first?.routes.first)
        XCTAssertEqual(attached.matchedLocalEndpoint, row.endpoint)
        XCTAssertEqual(attached.kind, .cloudflare)
        XCTAssertNil(attached.browserURL, "A user-only inventory cannot rule out another IPv6 owner")
        XCTAssertTrue(result.tunnels.isEmpty)
        XCTAssertEqual(result.tunnelCount, 1)
    }

    func testOnlyUnavailableProtocolsUseNativeInventoryAndReadItOnce() throws {
        for (failTCP, failUDP) in [(true, false), (false, true), (true, true), (false, false)] {
            var calls = 0
            let result = try XCTUnwrap(Collector.collect(includeUDP: true, cancelled: { false }, command: { _, args in
                if args.last == "tcp" { return failTCP ? self.denied : self.ok(self.header) }
                if args.last == "udp" { return failUDP ? .failed : self.ok(self.header) }
                return .failed
            }, cliPath: nil, nativeSockets: { tcp, udp, _ in
                calls += 1; XCTAssertEqual(tcp, failTCP); XCTAssertEqual(udp, failUDP)
                // Include unexpected rows too: they're not allowed to replace a successful primary.
                return (.userOnly, [self.nativeRow(), self.nativeRow(.udpBound)])
            }, interfaces: { [:] }, inspect: { _, _ in (.available, []) }))
            XCTAssertEqual(calls, failTCP || failUDP ? 1 : 0)
            XCTAssertEqual(result.tcpState, failTCP ? .userOnly : .available)
            XCTAssertEqual(result.udpState, failUDP ? .userOnly : .available)
            XCTAssertEqual(result.tcpCount, failTCP ? 1 : 0)
            XCTAssertEqual(result.listeners.filter { $0.kind == .udpBound }.count, failUDP ? 1 : 0)
        }
    }

    func testEmptyUserOnlyAndBothSourcesUnavailableDiffer() throws {
        for state: ServiceProbeState in [.userOnly, .failed, .denied] {
            let result = try XCTUnwrap(Collector.collect(includeUDP: true, cancelled: { false }, command: { _, args in
                args.last == "tcp" ? self.denied : .failed
            }, cliPath: nil, nativeSockets: { _, _, _ in (state, []) },
               interfaces: { [:] }, inspect: { _, _ in (.available, []) }))
            XCTAssertEqual(result.tcpState, state == .userOnly ? .userOnly : .denied)
            XCTAssertEqual(result.udpState, state == .userOnly ? .userOnly : .failed)
            XCTAssertTrue(result.listeners.isEmpty)
        }
    }

    func testSuccessfulFallbackIsStrictlyUserScopedButFailedFallbackPreservesPrimaryEvidence() throws {
        let input = header + "\ntcp4 0 0 127.0.0.1.4177 *.* LISTEN 71\ntcp4 0 0 *.22 *.* LISTEN 1\nmalformed"
        for state: ServiceProbeState in [.userOnly, .failed] {
            let result = try XCTUnwrap(Collector.collect(includeUDP: false, cancelled: { false }, command: { _, args in
                args.last == "tcp" ? self.ok(input) : .failed
            }, cliPath: nil, nativeSockets: { _, _, _ in (state, state == .userOnly ? [self.nativeRow()] : []) },
               interfaces: { [:] }, lookup: { pid, name in .init(pid: pid, reportedName: name) },
               inspect: { _, _ in (.available, []) }))
            XCTAssertEqual(result.tcpState, state)
            XCTAssertEqual(result.listeners.map(\.endpoint.port).sorted(), state == .userOnly ? [4177] : [22, 4177])
        }
    }

    func testCancelledFallbackPublishesNothingAndStartsNoMoreCommands() {
        var cancelled = false
        let result = Collector.collect(includeUDP: false, cancelled: { cancelled }, command: { _, args in
            XCTAssertEqual(args.last, "tcp"); return self.denied
        }, cliPath: nil, nativeSockets: { _, _, isCancelled in
            cancelled = true
            XCTAssertTrue(isCancelled())
            return (.userOnly, [self.nativeRow()])
        }, interfaces: { XCTFail(); return [:] }, inspect: { _, _ in XCTFail(); return (.failed, []) })
        XCTAssertNil(result)
    }

    func testTimeoutReapsChildEvenWhenItIgnoresSIGTERM() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let result = ServiceProbeSession().run("/bin/sh", ["-c", #"trap '' TERM; echo $$ > "$1"; exec /bin/sleep 15"#,
                                                           "fixture", marker.path], timeout: 0.3)
        XCTAssertEqual(result.status, -1)
        let contents = try String(contentsOf: marker, encoding: .utf8)
        let pid = try XCTUnwrap(Int32(contents.trimmingCharacters(in: .whitespacesAndNewlines)))
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while kill(pid, 0) == 0 && ProcessInfo.processInfo.systemUptime < deadline { usleep(5_000) }
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func add(_ value: String) { lock.withLock { values.append(value) } }
        var events: [String] { lock.withLock { values } }
    }

    private func phaseFixture(tcpState: ServiceProbeState = .userOnly) -> NetworkServicesSnapshot {
        var row = nativeRow()
        var other = nativeRow()
        other.process.pid = 72
        row.routes = [.init(kind: .cloudflare, target: row.endpoint)]
        return NetworkServicesSnapshot(date: Date(), listeners: [row, other],
                                       tunnels: [.init(process: row.process, routes: [], agentName: "caddy")],
                                       tcpState: tcpState, udpState: .notRequested, firewall: .unavailable,
                                       tailscale: .notInstalled, serveState: .notRequested, funnelState: .notRequested,
                                       passiveState: .available)
    }

    func testCheckoutRequiresExactSocketOwnershipNotJustANetstatPID() async throws {
        var snapshot = phaseFixture(tcpState: .available)
        var match = nativeRow()
        match.process.uid = getuid()
        match.process.cwdSuffix = "project/api"
        let otherFamily = ServiceListener(kind: match.kind, family: .ipv6, endpoint: match.endpoint,
                                      process: match.process, binding: .loopback)
        let otherKind = ServiceListener(kind: .udpBound, family: match.family, endpoint: match.endpoint,
                                    process: match.process, binding: .loopback)
        let otherPort = ServiceListener(kind: match.kind, family: match.family, endpoint: .init(host: "127.0.0.1", port: 5000),
                                        process: match.process, binding: .loopback)
        snapshot.listeners = [match, otherKind, otherFamily, otherPort]
        let fixture = snapshot, actual = match.socketKey
        let result = await Collector.phases(includeTraffic: false, inventory: { _ in fixture },
            fast: { _, _ in .init(bound: [actual]) }, onInventory: { first in
                XCTAssertEqual(first.listeners.map(\.process.cwdSuffix), ["project/api", nil, nil, nil])
            })
        XCTAssertEqual(result?.listeners.compactMap(\.process.cwdSuffix), ["project/api"])
    }

    func testInventoryOnlySkipsNettopAndStillCollectsFastMetrics() async {
        let fixture = phaseFixture()
        let result = await Collector.phases(includeTraffic: false, inventory: { _ in fixture },
            fast: { _, _ in .init(memoryBytes: 42) }, sample: { _, _, _, _ in
                XCTFail("Inventory must not invoke nettop"); return .failed
            }, onInventory: { XCTAssertEqual($0.trafficState, .notRequested) })
        XCTAssertEqual(result?.trafficState, .notRequested)
        XCTAssertEqual(result?.listeners.first?.process.memoryBytes, 42)
        XCTAssertNil(result?.listeners.first?.process.traffic)
    }

    func testFirstPhasePublishesFastMetricsBeforeNettopAndLateTrafficChecksIdentity() async throws {
        let events = Events(), fixture = phaseFixture()
        let final = await Collector.phases(inventory: { _ in fixture }, fast: { process, _ in
            events.add("fast \(process.pid ?? 0)")
            return .init(memoryBytes: 1234, cpuTimeSeconds: 4.5, establishedConnections: 0)
        }, sample: { _, path, args, timeout in
            XCTAssertEqual(events.events.last, "published")
            XCTAssertEqual(path, "/usr/bin/nettop")
            XCTAssertEqual(args, ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"])
            XCTAssertEqual(timeout, 8)
            events.add("nettop")
            return .init(status: 0, stdout: ",bytes_in,bytes_out,\nservice.71,0,987,\nreused.72,12,34,\n", stderr: "")
        }, current: { process in
            events.add("verify \(process.pid ?? 0)")
            return process.pid == 71
        }, onInventory: { first in
            XCTAssertEqual(first.trafficState, .loading)
            XCTAssertEqual(first.listeners.map(\.process.memoryBytes), [1234, 1234])
            XCTAssertEqual(first.listeners.map(\.process.cpuTimeSeconds), [4.5, 4.5])
            XCTAssertEqual(first.tunnels.first?.process.establishedConnections, 0)
            XCTAssertNil(first.listeners.first?.process.traffic)
            events.add("published")
        })
        let snapshot = try XCTUnwrap(final)
        XCTAssertEqual(snapshot.trafficState, .available)
        XCTAssertEqual(snapshot.date, fixture.date)
        XCTAssertEqual(snapshot.listeners.map(\.id), fixture.listeners.map(\.id))
        XCTAssertEqual(snapshot.listeners.map(\.process.traffic?.total), [987, nil])
        XCTAssertEqual(snapshot.tunnels.first?.process.traffic?.bytesIn, 0)
        XCTAssertEqual(events.events, ["fast 71", "fast 72", "published", "nettop", "verify 71", "verify 72"])
        XCTAssertEqual(ServiceTraffic(bytesIn: 500, bytesOut: 300).delta(since: .init(bytesIn: 200, bytesOut: 100)),
                       ServiceTraffic(bytesIn: 300, bytesOut: 200))
        XCTAssertNil(ServiceTraffic(bytesIn: 100, bytesOut: 300).delta(since: .init(bytesIn: 200, bytesOut: 100)))
    }

    func testEmptyFailedOrMalformedTrafficKeepsInventoryAndDoesNotInventZero() async throws {
        let fixture = phaseFixture()
        for result in [Output.failed, ok("unknown"), ok(",bytes_in,bytes_out,")] {
            let final = await Collector.phases(inventory: { _ in fixture }, fast: { _, _ in .init() },
                                               sample: { _, _, _, _ in result },
                                               current: { _ in XCTFail(); return false }, onInventory: { _ in })
            let snapshot = try XCTUnwrap(final)
            XCTAssertEqual(snapshot.trafficState, .unavailable)
            XCTAssertEqual(snapshot.listeners, fixture.listeners)
        }
    }

    func testCancellingPhaseTwoTerminatesItsChildAndNeverPublishesLateTraffic() async throws {
        let fixture = phaseFixture(), events = Events()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let task = Task {
            await Collector.phases(inventory: { _ in fixture }, fast: { _, _ in .init() },
                                   sample: { session, _, _, _ in
                XCTAssertEqual(events.events, ["published"])
                return session.run("/bin/sh", ["-c", #"echo $$ > "$1"; exec /bin/sleep 15"#, "fixture", marker.path], timeout: 8)
            }, current: { _ in XCTFail(); return false }, onInventory: { _ in events.add("published") })
        }
        defer { task.cancel() }
        var pid: Int32?
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while pid == nil && ProcessInfo.processInfo.systemUptime < deadline {
            pid = (try? String(contentsOf: marker, encoding: .utf8)).flatMap {
                Int32($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if pid == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        let child = try XCTUnwrap(pid, "Wait until the phase-two child itself confirms launch")
        task.cancel()
        let final = await task.value
        XCTAssertNil(final)
        let grace = ProcessInfo.processInfo.systemUptime + 1
        while kill(child, 0) == 0 && ProcessInfo.processInfo.systemUptime < grace { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(kill(child, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testSessionTimeoutAndCancellationDoNotWaitForSlowChild() {
        let result = ServiceProbeSession().run("/bin/sleep", ["10"], timeout: 0.1)
        XCTAssertEqual(result.status, -1)
        let session = ServiceProbeSession()
        let done = expectation(description: "child cancelled")
        DispatchQueue.global().async {
            let result = session.run("/bin/sleep", ["10"])
            XCTAssertEqual(result.status, -1)
            done.fulfill()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { session.cancel() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(session.run("/bin/echo", ["should not run"]).status, -1)
    }
}
