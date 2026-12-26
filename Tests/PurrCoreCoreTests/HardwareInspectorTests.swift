import CoreGraphics
import Foundation
@testable import PurrCoreCore
import Security
import XCTest

final class HardwareInspectorTests: XCTestCase {
    func testDisplayLinksMustBeUniqueInBothDirections() {
        typealias ID = HardwareInspector.DisplayIdentity
        let match = HardwareInspector.matchDisplayLinks
        let a = ID(vendor: 1, model: 1, serial: 10)
        let b = ID(vendor: 1, model: 1, serial: 11)
        let c = ID(vendor: 1, model: 2, serial: 0)
        let missing = ID(vendor: 1, model: 1, serial: 0)
        XCTAssertEqual(match([a, b], [b, a]), [1, 0])
        XCTAssertEqual(match([a, b, c], [a, c]), [0, nil, 1])
        XCTAssertEqual(match([a, a], [a]), [nil, nil])
        XCTAssertEqual(match([a, b], [a, a]), [nil, nil])
        XCTAssertEqual(match([a, b], [missing]), [nil, nil])
        XCTAssertEqual(match([a], [nil]), [nil])
        XCTAssertEqual(match([a], [b]), [nil])
        XCTAssertEqual(match([a], []), [nil])
    }

    func testHiDPIBackingSizeAloneDoesNotIdentifyThePhysicalMode() {
        let accepts = HardwareInspector.isPhysicalMode
        XCTAssertFalse(accepts((5120, 2880), true, false, (3840, 2160)))
        XCTAssertFalse(accepts((5120, 2880), true, false, nil))
        XCTAssertTrue(accepts((3840, 2160), true, false, (3840, 2160)))
        XCTAssertTrue(accepts((3840, 2160), true, true, nil))
        XCTAssertTrue(accepts((1920, 1080), false, false, nil))
    }

    func testDiagnosisRequiresMatchingPhysicalEDIDTiming() {
        let edid = ParsedEDID(manufacturerID: nil, productName: nil, rangeMinHz: nil, rangeMaxHz: 240,
                              timings: [.init(width: 1920, height: 1080, refreshHz: 240, pixelClockMHz: 500),
                                        .init(width: 3840, height: 2160, refreshHz: 120, pixelClockMHz: 600, isInterlaced: true)],
                              extensionBlockCount: 0)
        let at4K = edid.maxDeclaredHz(width: 3840, height: 2160)
        XCTAssertNil(at4K)
        XCTAssertEqual(display(offered: 120, edid: at4K).diagnosis, .unknown)
        XCTAssertEqual(display(offered: 120, edid: 120).diagnosis, .higherModeInMacOS(currentHz: 60, offeredHz: 120))
        XCTAssertEqual(display(offered: 60, edid: 120).diagnosis, .edidExceedsMacOS(edidHz: 120, offeredHz: 60))
    }

    func testDockCheckCannotAssumeTwoIdenticallyNamedDisplaysAreTheSamePanel() {
        let a = DisplayInspection(id: "a", displayID: 1, name: "External", isBuiltIn: false,
            physicalWidth: 3840, physicalHeight: 2160, activeHz: 60, macOSMaxOfferedHz: 60, edidMaxHz: nil,
            edidRangeMaxHz: nil, linkSummary: nil, supportsHDR: nil, supportsVRR: nil, connectionDescription: nil)
        let b = DisplayInspection(id: "b", displayID: 2, name: "External", isBuiltIn: false,
            physicalWidth: 3840, physicalHeight: 2160, activeHz: 120, macOSMaxOfferedHz: 120, edidMaxHz: nil,
            edidRangeMaxHz: nil, linkSummary: nil, supportsHDR: nil, supportsVRR: nil, connectionDescription: nil)
        XCTAssertEqual(DockComparisonResult.compare(baseline: .init(from: a), current: .init(from: b),
                                                    cableAlsoChanged: false).outcome, .insufficientEvidence)
    }

    private func panelEDID(_ descriptor: String, serial: UInt32 = 42) -> Data {
        var bytes = [UInt8](repeating: 0, count: 128)
        bytes[0..<12] = [0, 255, 255, 255, 255, 255, 255, 0, 0x61, 0xa9, 2, 0]
        withUnsafeBytes(of: serial.littleEndian) { bytes.replaceSubrange(12..<16, with: $0) }
        bytes[54..<59] = [0, 0, 0, 0xff, 0]
        bytes.replaceSubrange(59..<(59 + descriptor.utf8.count), with: descriptor.utf8)
        bytes[127] = 0 &- bytes.reduce(0, &+)
        return Data(bytes)
    }

    func testDockCheckRequiresUniqueSerialAndRejectsAnotherPanelOfSameModel() throws {
        typealias ID = HardwareInspector.DisplayIdentity
        let a = ID(vendor: 0x61a9, model: 2, serial: 42)
        let b = ID(vendor: 0x61a9, model: 2, serial: 43)
        let unknown = ID(vendor: 0x61a9, model: 2, serial: 0)
        let edid = panelEDID("Panel-A")
        XCTAssertNil(a.uniqueDockIdentity(among: [a, a], edid: edid))
        XCTAssertNil(unknown.uniqueDockIdentity(among: [unknown], edid: nil))
        XCTAssertNil(a.uniqueDockIdentity(among: [a, unknown], edid: edid))
        XCTAssertNil(a.uniqueDockIdentity(among: [a], edid: panelEDID("000000")))
        XCTAssertNil(a.uniqueDockIdentity(among: [a], edid: panelEDID("Panel-A", serial: 43)))
        XCTAssertNil(a.uniqueDockIdentity(among: [a], edid: edid.dropLast()))
        var current = display(offered: 120)
        current.dockIdentity = try XCTUnwrap(b.uniqueDockIdentity(among: [a, b], edid: panelEDID("Panel-B", serial: 43)))
        let baseline = DockComparisonSnapshot(from: display(offered: 60))
        let result = DockComparisonResult.compare(baseline: baseline, current: .init(from: current), cableAlsoChanged: false)
        XCTAssertEqual(result.outcome, .mismatchWarning(reason: "display"))
        // Connected one at a time, these two panels report the same numeric serial.
        current.dockIdentity = try XCTUnwrap(a.uniqueDockIdentity(among: [a], edid: panelEDID("Panel-B")))
        XCTAssertEqual(DockComparisonResult.compare(baseline: baseline, current: .init(from: current),
                                                    cableAlsoChanged: false).outcome, .mismatchWarning(reason: "display"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(baseline), as: UTF8.self).contains("Panel-A"))
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(baseline)) as? [String: Any])
        stored.removeValue(forKey: "dockIdentity")
        let old = try JSONDecoder().decode(DockComparisonSnapshot.self, from: JSONSerialization.data(withJSONObject: stored))
        XCTAssertEqual(DockComparisonResult.compare(baseline: old, current: baseline,
                                                    cableAlsoChanged: false).outcome, .insufficientEvidence)
    }

    func testDockCheckCannotUseActiveHzAsProofOfOfferedHz() {
        let known = DockComparisonSnapshot(from: display(offered: 60))
        let missing = DockComparisonSnapshot(from: display(offered: nil))
        for (a, b) in [(known, missing), (missing, known), (missing, missing)] {
            XCTAssertEqual(DockComparisonResult.compare(baseline: a, current: b, cableAlsoChanged: false).outcome,
                           .insufficientEvidence)
        }
        XCTAssertEqual(DockComparisonResult.compare(baseline: known, current: known, cableAlsoChanged: false).outcome,
                       .identical)
    }

    func testDockCheckRequiresFreshSnapshotOfTheSameDisplay() throws {
        let legacy = Data(#"{"capturedAt":0,"displayName":"External","physicalWidth":3840,"physicalHeight":2160,"activeHz":60,"macOSMaxOfferedHz":60}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(DockComparisonSnapshot.self, from: legacy))
        let baseline = DockComparisonSnapshot(from: display(offered: 60))
        XCTAssertEqual(try JSONDecoder().decode(DockComparisonSnapshot.self, from: JSONEncoder().encode(baseline)), baseline)
        let renamed = DockComparisonSnapshot(from: display(offered: 60, name: "External Display 2"))
        XCTAssertEqual(DockComparisonResult.compare(baseline: baseline, current: renamed, cableAlsoChanged: false).outcome,
                       .identical)
    }

    func testDockAudioRequiresTwoDistinctNamesAndAcceptsOlderBaseline() throws {
        let panel = display(offered: 60)
        let baseline = DockComparisonSnapshot(from: panel, defaultAudioOutputName: "Speakers")
        func compare(_ baseline: DockComparisonSnapshot, _ name: String?) -> DockComparisonResult {
            .compare(baseline: baseline, current: .init(from: panel, defaultAudioOutputName: name),
                     cableAlsoChanged: false)
        }
        XCTAssertEqual(compare(baseline, "Dock").audioSwitch?.from, "Speakers")
        XCTAssertEqual(compare(baseline, "Dock").audioSwitch?.to, "Dock")
        for name in [nil, "   ", "Speakers"] { XCTAssertNil(compare(baseline, name).audioSwitch) }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(baseline)) as? [String: Any])
        json.removeValue(forKey: "defaultAudioOutputName")
        let old = try JSONDecoder().decode(DockComparisonSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.defaultAudioOutputName)
        XCTAssertNil(compare(old, "Dock").audioSwitch)
    }

    private func display(offered: Double?, edid: Double? = nil, name: String = "External") -> DisplayInspection {
        var display = DisplayInspection(id: "external", displayID: 42, name: name, isBuiltIn: false,
                          physicalWidth: 3840, physicalHeight: 2160, activeHz: 60, macOSMaxOfferedHz: offered,
                          edidMaxHz: edid, edidRangeMaxHz: 240, linkSummary: nil, supportsHDR: nil, supportsVRR: nil,
                          connectionDescription: nil, matchedPortID: "HDMI")
        let a = HardwareInspector.DisplayIdentity(vendor: 0x61a9, model: 2, serial: 42)
        display.dockIdentity = a.uniqueDockIdentity(among: [a], edid: panelEDID("Panel-A"))
        return display
    }

    func testHomeAssistantAcceptsPowerUnitsOnlyAndConvertsBeforePeakTracking() throws {
        func watts(_ value: String, _ unit: String?) -> Double? {
            HomeAssistantPowerClient.watts(state: value, unit: unit)
        }
        for unit in ["W", "Вт"] { XCTAssertEqual(watts("12.5", unit), 12.5) }
        for unit in ["kW", "кВт"] { XCTAssertEqual(watts("1,25", unit), 1250) }
        XCTAssertEqual(watts("500", "mW"), 0.5)
        XCTAssertEqual(watts("0", " W "), 0)
        for unit in [nil, "", "kWh", "Wh", "MW", "A", "V", "unknown"] { XCTAssertNil(watts("10", unit)) }
        for value in ["NaN", "Inf", "1e307", "unavailable", ""] { XCTAssertNil(watts(value, "kW")) }
    }

    func testHomeAssistantKeychainAccountUsesOnlyTheNormalizedOrigin() throws {
        let origin = HomeAssistantTokenStore.normalizedOrigin
        let account = try XCTUnwrap(HomeAssistantTokenStore.keychainQuery(origin: "  HTTPS://HA.Home:443/ha/  "))
        XCTAssertEqual(account[kSecAttrAccount] as? String, "https://ha.home:443")
        XCTAssertEqual(origin("https://ha.home"), account[kSecAttrAccount] as? String)
        XCTAssertEqual(origin("http://[::1]/prefix"), "http://[::1]:80")
        XCTAssertEqual(origin("https://[::1]:8123/ha"), "https://[::1]:8123")
        for other in ["https://ha.home:8123", "http://ha.home:443", "https://ha2.home"] {
            let otherQuery = try XCTUnwrap(HomeAssistantTokenStore.keychainQuery(origin: other))
            XCTAssertNotEqual(account[kSecAttrAccount] as? String, otherQuery[kSecAttrAccount] as? String)
        }
        for invalid in ["", "ha.home", "file:///etc", "https://user@ha.home", "https://ha.home:0",
                        "http://ha.home:65536", "http://ha.home:999999999999999999999", "https://ha.home:",
                        "https://%2Fha.home", "https://ha.home?query=1", "https://ha.home/#x"] {
            XCTAssertNil(HomeAssistantTokenStore.keychainQuery(origin: invalid), invalid)
        }
    }

    func testHomeAssistantRequestUsesTheConfiguredOriginAndRejectsRedirects() throws {
        var config = HomeAssistantPlugConfig(enabled: true, baseURL: "https://ha.home:8123/ha/", entityID: "sensor.power")
        let url = try XCTUnwrap(HomeAssistantPowerClient.stateURL(config: config))
        XCTAssertEqual(url.absoluteString, "https://ha.home:8123/ha/api/states/sensor.power")
        XCTAssertEqual(HomeAssistantTokenStore.normalizedOrigin(config.baseURL),
                       HomeAssistantTokenStore.normalizedOrigin(url.absoluteString))
        for entity in ["../secret", "https://other.home", "test#x", ".", "..", ""] {
            config.entityID = entity
            XCTAssertNil(HomeAssistantPowerClient.stateURL(config: config))
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        let redirect = try XCTUnwrap(URL(string: "https://other.home"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil,
                                                    headerFields: ["Location": redirect.absoluteString]))
        var handled = false
        HomeAssistantNoRedirects().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                 newRequest: URLRequest(url: redirect)) { next in
            XCTAssertNil(next)
            handled = true
        }
        XCTAssertTrue(handled)
    }

    func testParsesReal256ByteMiMonitorEDIDAndRejectsBadChecksum() {
        // Real 256-byte EDID captured from Apple Silicon IORegistry (Mi Monitor, XMI, 1920x1080 @ 100Hz + 75Hz + 60Hz).
        let hex =
            "00ffffffffffff0061a9a1270101010132220103803c21782aa201ad4f46a9270e5054a5cb0081809500a9c0d1c001010101010101016a5e00a0a0a029503020350055502100001a000000fc004d69204d6f6e69746f720a2020000000ff0036333035393130303133363038000000fd0030641ca03c000a2020202020200173" +
            "02033af149010312130414051f9023097f078301000067030c00100038446dd85dc401788000000000000000e305c000e6060701626200e200caf27600a0a0a034503020350055502100001a5aa000a0a0a046503040350055502100001e000000000000000000000000000000000000000000000000000000000000000000c5"
        let data = Data(hexString: hex)!
        let parsed = EDIDParser.parse(data)

        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.manufacturerID, "XMI")
        let identity = HardwareInspector.DisplayIdentity.fromEDID(data)
        XCTAssertEqual(identity, .init(vendor: 0x61a9, model: 0x27a1, serial: 0x01010101))
        if let identity {
            XCTAssertNotNil(identity.uniqueDockIdentity(among: [identity], edid: data),
                            "A checksum-verified text serial can distinguish a panel with a placeholder numeric serial")
            XCTAssertNil(identity.uniqueDockIdentity(among: [identity, identity], edid: data))
        }
        let first = HardwareInspector.DisplayIdentity(vendor: 0x61a9, model: 0x1234, serial: 0)
        let second = HardwareInspector.DisplayIdentity(vendor: 0x61a9, model: 0x27a1, serial: 0)
        // A mode on the first monitor matching the second's native size must not steal its link.
        XCTAssertEqual(HardwareInspector.matchDisplayLinks([first, second], [identity]), [nil, 0])
        XCTAssertEqual(parsed?.productName, "Mi Monitor")
        XCTAssertEqual(parsed?.rangeMinHz, 48)
        XCTAssertEqual(parsed?.rangeMaxHz, 100)
        // The real Mi Monitor EDID declares 2560x1440 DTDs (60Hz / 75Hz / 100Hz across base + CTA-861).
        let maxQHD = parsed?.maxDeclaredHz(width: 2560, height: 1440) ?? 0
        XCTAssertGreaterThanOrEqual(maxQHD, 99.0)
        XCTAssertLessThanOrEqual(maxQHD, 101.0)

        // Corrupt 1 byte -> base checksum must fail cleanly.
        var bad = data
        bad[20] ^= 0xFF
        XCTAssertNil(EDIDParser.parse(bad))
        XCTAssertNil(HardwareInspector.DisplayIdentity.fromEDID(bad))
    }

    func testDecodesRealEMarkerSOPpVDO100WAnd240WEPR() {
        let vdo100W = Data([0x41, 0x48, 0x08, 0x00]) // 5A (bits 6:5 = 2), 20V (bits 10:9 = 0), USB 3.2 Gen 1 (bits 2:0 = 1)
        let vdos = [Data([0x00, 0x00, 0x00, 0x18]), Data(count: 4), Data(count: 4), vdo100W]
        let parsed = EMarkerCapability.parse(vdos: vdos, productTypeDescription: "Passive Cable", specRevision: 3)

        XCTAssertEqual(parsed?.maxCurrentAmps, 5)
        XCTAssertEqual(parsed?.maxVoltageVolts, 20)
        XCTAssertEqual(parsed?.maxRatedWatts, 100)
        XCTAssertEqual(parsed?.speedDescription, "USB 3.2 Gen 1 (5 Gbps)")

        // 5A (bits 6:5 = 2 -> 0x40), 50V EPR (bits 10:9 = 3 -> 0x0600), USB4 Gen 3 (3)
        let eprVal: UInt32 = 3 | (2 << 5) | (3 << 9)
        let eprData = Data([
            UInt8(eprVal & 0xFF),
            UInt8((eprVal >> 8) & 0xFF),
            UInt8((eprVal >> 16) & 0xFF),
            UInt8((eprVal >> 24) & 0xFF)
        ])
        let parsedEPR = EMarkerCapability.parse(
            vdos: [Data(count: 4), Data(count: 4), Data(count: 4), eprData],
            productTypeDescription: "Passive Cable",
            specRevision: 3
        )
        XCTAssertEqual(parsedEPR?.maxRatedWatts, 240)
        XCTAssertEqual(parsedEPR?.speedDescription, "USB4 Gen 3 (40 Gbps)")
    }

    func testDeferredHardwareFocusSelectsOnlyAvailableTargets() {
        XCTAssertNil(HardwareSelection.initial(in: .empty, focus: .display("external")))
        XCTAssertNil(HardwareSelection.initial(in: .empty, focus: .ports))
        let port = USBCPortInspection(
            id: "u1", name: "USB-C", portKind: .usbC, portNumber: 1,
            isConnected: true, plugOrientation: nil, activeTransports: [],
            activeCable: nil, opticalCable: nil, dpMode: .none, dpLinkSummary: nil,
            dpDisplayName: nil, emarker: nil, connectedDeviceNames: []
        )
        let sample = HardwareSnapshot(capturedAt: .now, displays: [display(offered: 120)], ports: [port],
                                      peripherals: [], builtInPower: .unavailable, externalPlug: nil)
        XCTAssertEqual(HardwareSelection.initial(in: sample, focus: .ports), .port("u1"))
        XCTAssertEqual(HardwareSelection.initial(in: sample, focus: .display("external")), .display("external"))
        XCTAssertEqual(HardwareSelection.initial(in: sample, focus: .display("gone")), .display("external"))
        XCTAssertFalse(HardwareSelection.port("gone").isPresent(in: sample))
        XCTAssertTrue(HardwareSelection.display("external").isPresent(in: sample))
    }

    func testTypeCPinoutHighlightsOnlyWhenOrientationAndTransportsAreKnown() {
        let unknownPort = USBCPortInspection(
            id: "u1", name: "Port-USB-C@2", portKind: .usbC, portNumber: 2,
            isConnected: true, plugOrientation: nil, activeTransports: ["CC", "USB3"],
            activeCable: nil, opticalCable: nil, dpMode: .none, dpLinkSummary: nil,
            dpDisplayName: nil, emarker: nil, connectedDeviceNames: []
        )
        let unknownRows = TypeCPinoutMapper.rows(for: unknownPort)
        XCTAssertTrue(unknownRows.top.allSatisfy { !$0.isActive })
        XCTAssertTrue(unknownRows.bottom.allSatisfy { !$0.isActive })

        let dpFlipped = USBCPortInspection(
            id: "u2", name: "Port-USB-C@1", portKind: .usbC, portNumber: 1,
            isConnected: true, plugOrientation: .flipped, activeTransports: ["CC", "DisplayPort"],
            activeCable: false, opticalCable: false, dpMode: .dpAltMode, dpLinkSummary: "HBR3 × 4",
            dpDisplayName: "GB27V1", emarker: nil, connectedDeviceNames: []
        )
        let flippedRows = TypeCPinoutMapper.rows(for: dpFlipped)
        // Flipped orientation activates CC2 on B5 and all 4 DP pairs + AUX.
        XCTAssertTrue(flippedRows.bottom.first(where: { $0.id == "B5" })?.role == .cc)
        XCTAssertTrue(flippedRows.top.first(where: { $0.id == "A2" })?.role == .displayPort)
        XCTAssertTrue(flippedRows.top.first(where: { $0.id == "A8" })?.role == .sbuAux)
    }

    func testDockComparisonDetectsUnlockedRefreshRate() {
        var dockDisplay = DisplayInspection(
            id: "d1", displayID: 1, name: "GB27V1", isBuiltIn: false,
            physicalWidth: 3840, physicalHeight: 2160, activeHz: 144,
            macOSMaxOfferedHz: 144, edidMaxHz: 160, edidRangeMaxHz: 160,
            linkSummary: "HBR3 × 4", supportsHDR: true, supportsVRR: true, connectionDescription: "USB-C"
        )
        var directDisplay = DisplayInspection(
            id: "d1", displayID: 1, name: "GB27V1", isBuiltIn: false,
            physicalWidth: 3840, physicalHeight: 2160, activeHz: 160,
            macOSMaxOfferedHz: 160, edidMaxHz: 160, edidRangeMaxHz: 160,
            linkSummary: "HBR3 × 4", supportsHDR: true, supportsVRR: true, connectionDescription: "USB-C"
        )
        dockDisplay.dockIdentity = display(offered: 144).dockIdentity
        directDisplay.dockIdentity = dockDisplay.dockIdentity
        let diff = DockComparisonResult.compare(
            baseline: DockComparisonSnapshot(from: dockDisplay),
            current: DockComparisonSnapshot(from: directDisplay),
            cableAlsoChanged: false
        )
        if case let .directUnlockedHigherMode(beforeHz, afterHz, _) = diff.outcome {
            XCTAssertEqual(beforeHz, 144)
            XCTAssertEqual(afterHz, 160)
        } else {
            XCTFail("Expected directUnlockedHigherMode")
        }
    }

    func testPeripheralBatteryCachePreservesAgeAndDisconnection() {
        let suiteName = "PurrCoreTests.Battery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cache = PeripheralBatteryCache(defaults: defaults, storageKey: "test.cache")

        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 2_000)
        let t2 = Date(timeIntervalSince1970: 3_000)
        let t3 = Date(timeIntervalSince1970: 4_000)

        let dev80 = PeripheralBatteryItem(id: "mouse", name: "G304", transport: "BLE", batteryPercent: 80, isConnected: true, reportChangedAt: nil, lastSeenAt: t0)
        let r0 = cache.merge(liveDevices: [dev80], now: t0)
        XCTAssertNil(r0.first?.reportChangedAt, "Initial reading age is unknown until a delta occurs")

        XCTAssertTrue(r0.first?.hasFreshBattery(at: t0) == true)
        let unchanged = cache.merge(liveDevices: [dev80], now: t0.addingTimeInterval(601))
        XCTAssertFalse(unchanged.first?.hasFreshBattery(at: t0.addingTimeInterval(601)) == true)

        let dev79 = PeripheralBatteryItem(id: "mouse", name: "G304", transport: "BLE", batteryPercent: 79, isConnected: true, reportChangedAt: nil, lastSeenAt: t1)
        let r1 = cache.merge(liveDevices: [dev79], now: t1)
        XCTAssertEqual(r1.first?.reportChangedAt, t1)

        // Repeated identical read must NOT reset reportChangedAt!
        let r2 = cache.merge(liveDevices: [dev79], now: t2)
        XCTAssertEqual(r2.first?.reportChangedAt, t1)
        XCTAssertEqual(r2.first?.lastSeenAt, t2)

        // Disconnection keeps last known percent (never turns into 0%).
        let r3 = cache.merge(liveDevices: [], now: t3)
        XCTAssertEqual(r3.first?.isConnected, false)
        XCTAssertEqual(r3.first?.batteryPercent, 79)
        XCTAssertEqual(r3.first?.reportChangedAt, t1)
    }

    func testMenuPrioritySelectsOneLiveWarningBeforeDiagnosticAndRetainsDisplayID() {
        func snapshot(_ thermal: ThermalLevel = .nominal, memoryValid: Bool = true) -> SystemSnapshot {
            SystemSnapshot(timestamp: .now, cpuPercent: 10,
                memory: MemorySnapshot(totalBytes: 100, usedBytes: 95, appBytes: 50, wiredBytes: 45,
                    compressedBytes: 0, cachedBytes: 0, swapUsedBytes: 0, pressure: .critical),
                network: .zero, disk: .zero, thermalState: thermal, processes: [],
                availability: .init(memory: memoryValid))
        }
        let disk = SSDSnapshot(totalBytes: 100, freeBytes: 1)
        let memory = DiagnosticVerdict(kind: .highMemoryPressure(minutes: 3, critical: true),
                                       severity: .critical, destination: .memory)
        let display = DiagnosticVerdict(kind: .displayHigherModeInMacOS(displayName: "Same", currentHz: 60, offeredHz: 120),
                                        severity: .info, destination: .hardwareDisplays, displayID: "second")
        let choose = DiagnosticVerdictEngine.menuPriority
        XCTAssertEqual(choose(snapshot(.critical), disk, memory)?.kind, .criticalMemory)
        XCTAssertEqual(choose(snapshot(.serious, memoryValid: false), disk, display)?.kind, .highThermal)
        XCTAssertEqual(choose(.empty, disk, display)?.kind, .lowDiskSpace(freeBytes: 1))
        XCTAssertEqual(choose(.empty, nil, display)?.displayID, "second")
        XCTAssertEqual(choose(.empty, nil, display)?.destination, .hardwareDisplays)
        XCTAssertNil(choose(.empty, .init(totalBytes: 0, freeBytes: 0), nil))
    }

    func testDiagnosticVerdictFollowsAstraPriorityAndSilenceRules() {
        let now = Date()
        let calmSnap = SystemSnapshot(
            timestamp: now,
            cpuPercent: 18,
            coreCount: 1,
            perCoreCPU: [18],
            coreClusters: [],
            gpuPercent: 5,
            memory: MemorySnapshot(
                totalBytes: 16_000_000_000,
                usedBytes: 8_000_000_000,
                appBytes: 5_000_000_000,
                wiredBytes: 2_000_000_000,
                compressedBytes: 1_000_000_000,
                cachedBytes: 0,
                swapUsedBytes: 3_500_000_000,
                pressure: .normal
            ),
            network: ThroughputSnapshot(downloadBytesPerSecond: 0, uploadBytesPerSecond: 0),
            disk: ThroughputSnapshot(downloadBytesPerSecond: 0, uploadBytesPerSecond: 0),
            thermalState: .nominal,
            processes: [],
            availability: MetricAvailability()
        )

        // Swap 3.5 GB with NORMAL memory pressure -> cat stays silent (nil)!
        let silent = DiagnosticVerdictEngine.evaluate(
            snapshot: calmSnap,
            hardware: HardwareSnapshot(capturedAt: now, displays: [], ports: [], peripherals: [], builtInPower: .unavailableOnDesktop, externalPlug: nil),
            sustainedPressureSeconds: 0,
            sustainedHighCPUSeconds: 0,
            now: now
        )
        XCTAssertNil(silent)

        // Display where macOS offers 160Hz but 144Hz is active -> surfaces display verdict.
        let disp = DisplayInspection(
            id: "d1", displayID: 1, name: "GB27V1", isBuiltIn: false,
            physicalWidth: 3840, physicalHeight: 2160, activeHz: 144,
            macOSMaxOfferedHz: 160, edidMaxHz: 160, edidRangeMaxHz: 160,
            linkSummary: "HBR3 × 4", supportsHDR: true, supportsVRR: false, connectionDescription: "USB-C"
        )
        let hw = HardwareSnapshot(capturedAt: now, displays: [disp], ports: [], peripherals: [], builtInPower: .unavailableOnDesktop, externalPlug: nil)
        let dispVerdict = DiagnosticVerdictEngine.evaluate(
            snapshot: calmSnap,
            hardware: hw,
            sustainedPressureSeconds: 0,
            sustainedHighCPUSeconds: 0,
            now: now
        )
        XCTAssertEqual(dispVerdict?.destination, DiagnosticVerdictDestination.hardwareDisplays)
        XCTAssertEqual(dispVerdict?.displayID, disp.id)
        if let kind = dispVerdict?.kind, case let .displayHigherModeInMacOS(_, currentHz, offeredHz) = kind {
            XCTAssertEqual(currentHz, 144)
            XCTAssertEqual(offeredHz, 160)
        } else {
            XCTFail("Expected displayHigherModeInMacOS")
        }
    }

    func testSinglePortraitPhotoAutoDetectsAsSinglePhotoInsteadOfSlicing() throws {
        // Draw a continuous cat silhouette occupying the center of a 300x400 portrait photo on beige background.
        let w = 300, h = 400
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.setFillColor(red: 0.92, green: 0.89, blue: 0.84, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 0.22, green: 0.16, blue: 0.12, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: 55, y: 50, width: 190, height: 300))
        let img = ctx.makeImage()!

        let detected = PetSpriteProcessor.detectGrid(for: img)
        XCTAssertEqual(detected.columns, 1)
        XCTAssertEqual(detected.rows, 1)

        let processed = try PetSpriteProcessor.process(sourceFrames: [img], isAnimated: false, options: PetImportOptions(gridPreset: .auto))
        XCTAssertTrue(processed.detectedSinglePhoto)
        XCTAssertEqual(processed.frames.count, 8) // gentle bounce frames
    }

    func testVirtualDummyDisplayDetection() {
        // BetterDisplay virtual HiDPI dummy (vendor 0xF0F0) must always be filtered out.
        XCTAssertTrue(HardwareInspector.isVirtualDummyDisplay(vendorNumber: 0xF0F0, isBuiltIn: false, mirroredByOtherDisplay: true))
        XCTAssertTrue(HardwareInspector.isVirtualDummyDisplay(vendorNumber: 0xF0F0, isBuiltIn: false, mirroredByOtherDisplay: false))
        // Synthetic zero-vendor display mirrored by a physical monitor must be filtered out.
        XCTAssertTrue(HardwareInspector.isVirtualDummyDisplay(vendorNumber: 0x0000, isBuiltIn: false, mirroredByOtherDisplay: true))
        // Real external monitor (e.g. Xiaomi 0x61A9) and built-in Apple panel must never be filtered.
        XCTAssertFalse(HardwareInspector.isVirtualDummyDisplay(vendorNumber: 0x61A9, isBuiltIn: false, mirroredByOtherDisplay: false))
        XCTAssertFalse(HardwareInspector.isVirtualDummyDisplay(vendorNumber: 0x0610, isBuiltIn: true, mirroredByOtherDisplay: false))
    }

    func testResolveMacIdentityFormFactors() {
        XCTAssertEqual(HardwareInspector.resolveMacIdentity(model: "Mac16,10", hasBattery: false).formFactor, .macMini)
        XCTAssertEqual(HardwareInspector.resolveMacIdentity(model: "Mac15,12", hasBattery: true).formFactor, .macBook)
        XCTAssertEqual(HardwareInspector.resolveMacIdentity(model: "MacBookPro18,3", hasBattery: false).formFactor, .macBook)
        XCTAssertEqual(HardwareInspector.resolveMacIdentity(model: "Mac14,13", hasBattery: false).formFactor, .macStudio)
        XCTAssertEqual(HardwareInspector.resolveMacIdentity(model: "Mac16,2", hasBattery: false).formFactor, .iMac)
        XCTAssertEqual(HardwareInspector.resolveMacIdentity(model: "Mac14,8", hasBattery: false).formFactor, .macPro)
    }
}

private extension Data {
    init?(hexString: String) {
        let chars = Array(hexString)
        guard chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let byte = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes)
    }
}
