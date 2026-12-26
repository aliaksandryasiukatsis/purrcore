import XCTest
@testable import PurrCoreCore

final class V010HardwareServicesTests: XCTestCase {
    func testOnlyVerifiedSMARTIsVerified() {
        for value in ["Unverified", "not verified", "unVERIFIED"] {
            XCTAssertNil(SSDHealthFallbackParser.parse("SMART Status: " + value).smartStatus)
            XCTAssertNil(ExternalSSDParsing.smart(value))
        }
        XCTAssertEqual(ExternalSSDParsing.smart("vErIfIeD"), true)
    }

    func testGPUUsesOnlyPercentKeys() {
        XCTAssertNil(SystemSampler.gpuUtilizationPercent(from: ["GPU Core Utilization": 900_000_000]))
        XCTAssertEqual(SystemSampler.gpuUtilizationPercent(from: ["Device Utilization %": 120]), 100)
    }

    func testNVMeWarningIsNotVerified() throws {
        var bytes = [UInt8](repeating: 0, count: 512)
        XCTAssertTrue(try XCTUnwrap(SSDHealthNVMeDecoder.decode(data: bytes)).nativeSmartStatus)
        bytes[0] = 4
        XCTAssertFalse(try XCTUnwrap(SSDHealthNVMeDecoder.decode(data: bytes)).nativeSmartStatus)
    }

    func testBatteryDirectionAndPhysicalLimits() {
        func reading(_ value: NSNumber) -> BuiltInPowerReading {
            HardwareInspector.batteryReading(["Voltage": 10_000, "InstantAmperage": value])
        }
        for current in [-25, 0, 25] { XCTAssertTrue(reading(NSNumber(value: current)).isIdle) }
        XCTAssertFalse(reading(-26).isIdle)
        XCTAssertEqual(reading(26), .batteryFlow(watts: 0.26, isCharging: true, adapterWatts: nil))
        for value in [NSNumber(value: UInt32(0xFFFFFB50)), NSNumber(value: UInt64(bitPattern: -1200)), -1200] {
            XCTAssertEqual(reading(value), .batteryFlow(watts: 12, isCharging: false, adapterWatts: nil))
        }
        XCTAssertEqual(reading(-50001), .unavailable)
        XCTAssertEqual(reading(50001), .unavailable)
        XCTAssertEqual(HardwareInspector.batteryReading(["Voltage": 12000]), .unavailable)
    }

    func testLowBatteryRequiresFreshEvidence() {
        let now = Date()
        func verdict(age: Double, changed: Double) -> DiagnosticVerdict? {
            let item = PeripheralBatteryItem(id: "m", name: "Mouse", transport: "BLE", batteryPercent: 15,
                isConnected: true, reportChangedAt: now.addingTimeInterval(-changed), lastSeenAt: now)
            let hardware = HardwareSnapshot(capturedAt: now.addingTimeInterval(-age), displays: [], ports: [],
                peripherals: [item], builtInPower: .unavailable, externalPlug: nil)
            return DiagnosticVerdictEngine.evaluate(snapshot: .empty, hardware: hardware,
                sustainedPressureSeconds: 0, sustainedHighCPUSeconds: 0, now: now)
        }
        XCTAssertNotNil(verdict(age: 0, changed: 599))
        XCTAssertNil(verdict(age: 0, changed: 600))
        XCTAssertNil(verdict(age: 600, changed: 0))
    }

    func testCPULimitsIgnoreUnavailableOrUnrestrictedStatus() {
        XCTAssertNil(CPUPowerLimitInspector.limit(in: [:]))
        XCTAssertNil(CPUPowerLimitInspector.limit(in: ["CPU_Speed_Limit": 100, "CPU_Scheduler_Limit": -1]))
        XCTAssertEqual(CPUPowerLimitInspector.limit(in: ["CPU_Speed_Limit": 80, "CPU_Scheduler_Limit": 60]), 60)
        XCTAssertEqual(CPUPowerLimitInspector.limit(in: ["CPU_Speed_Limit": 75]), 75)
    }

    func testLoopbackRequiresDistinctKnownOwnersAndSameTransport() {
        func row(_ host: String, _ pid: Int32?, _ kind: ServiceSocketKind = .tcpListener, port: Int = 3000) -> ServiceListener {
            ServiceListener(kind: kind, family: host.contains(":") ? .ipv6 : .ipv4,
                endpoint: .init(host: host, port: port), process: .init(pid: pid, cwdSuffix: "checkout"), binding: .loopback)
        }
        func conflicts(_ rows: [ServiceListener]) -> [ServiceRows.LocalhostConflict] {
            ServiceRows.localhostConflicts(in: .init(date: .now, listeners: rows, tunnels: [],
                tcpState: .available, udpState: .available, firewall: .unavailable, tailscale: .notInstalled,
                serveState: .notRequested, funnelState: .notRequested, passiveState: .notRequested))
        }
        let v4 = row("127.0.0.1", 1)
        for other in [row("::1", 1), row("::1", nil), row("::", 2), row("::1", 2, .udpBound), row("::1", 2, port: 4000)] {
            XCTAssertTrue(conflicts([v4, other]).isEmpty)
        }
        let result = conflicts([v4, row("::1", 2), row("::1", 3, .udpBound), row("127.0.0.1", 4, .udpBound)])
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first?.ipv4.cwdSuffix, "checkout")
        XCTAssertEqual(result.first?.ipv6.pid, 2)
    }

    func testOnlyOneConnectionCanEndTheTask() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("history.sqlite")
        let a = try HistoryStore(url: url), b = try HistoryStore(url: url)
        func marker(_ id: String, _ kind: TaskEventKind, _ seconds: Double) -> TaskMarker {
            TaskMarker(id: id, source: "test", taskID: "one", label: "Task", kind: kind,
                       timestamp: Date(timeIntervalSince1970: seconds))
        }
        try await a.addTaskMarker(marker("begin", .begin, 100))
        let first = marker("a", .end, 101), second = marker("b", .end, 102)
        async let one = a.endTask(first)
        async let two = b.endTask(second)
        let winners = try await [one, two].compactMap { $0 }
        XCTAssertEqual(winners.map(\.id), ["begin"])
        let late = try await a.endTask(marker("older", .end, 100))
        XCTAssertNil(late)
        let markers = try await b.loadTaskMarkers(since: .distantPast, until: .distantFuture)
        XCTAssertEqual(markers.map(\.kind), [.begin, .end])
    }

    func testMissingBatteryServiceIsNotProofOfDesktop() {
        func reading(_ form: MacFormFactor) -> BuiltInPowerReading {
            HardwareSnapshot(capturedAt: .now, displays: [], ports: [], peripherals: [],
                             builtInPower: .unavailableOnDesktop, externalPlug: nil, macFormFactor: form).builtInPower
        }
        XCTAssertEqual(reading(.macBook), .unavailable)
        XCTAssertEqual(reading(.macDesktop), .unavailable)
        XCTAssertEqual(reading(.macMini), .unavailableOnDesktop)
    }

    func testLogicalLoadCountIsNotPhysicalCoreCount() throws {
        let snapshot = SystemSnapshot(timestamp: .now, cpuPercent: 50, coreCount: 8, physicalCoreCount: 4,
            memory: SystemSnapshot.empty.memory, network: .zero, disk: .zero, thermalState: .nominal, processes: [])
        XCTAssertTrue(snapshot.hasMultipleThreadsPerCore)
        XCTAssertEqual(snapshot.busyCoreCount(), 4)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        json.removeValue(forKey: "physicalCoreCount")
        let old = try JSONDecoder().decode(SystemSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(old.hasMultipleThreadsPerCore)
    }

    func testIntelMacBookNames() {
        XCTAssertEqual(HardwareInspector.resolveMacIdentity(model: "MacBookPro16,2", hasBattery: true).label, "MacBook Pro")
        XCTAssertEqual(HardwareInspector.resolveMacIdentity(model: "MacBookAir9,1", hasBattery: false).label, "MacBook Air")
    }
}
