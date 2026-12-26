import CoreAudio
import CoreGraphics
import CryptoKit
import Foundation
import IOKit
import IOKit.graphics
import Security

// MARK: - EDID Parser (Zero-Root, Checksum-Verified)

public struct EDIDTiming: Equatable, Codable, Sendable {
    public let width: Int
    public let height: Int
    public let refreshHz: Double
    public let pixelClockMHz: Double
    public let isInterlaced: Bool

    public init(width: Int, height: Int, refreshHz: Double, pixelClockMHz: Double, isInterlaced: Bool = false) {
        self.width = width
        self.height = height
        self.refreshHz = refreshHz
        self.pixelClockMHz = pixelClockMHz
        self.isInterlaced = isInterlaced
    }
}

public struct ParsedEDID: Equatable, Codable, Sendable {
    public let manufacturerID: String?
    public let productName: String?
    public let rangeMinHz: Int?
    public let rangeMaxHz: Int?
    public let timings: [EDIDTiming]
    public let extensionBlockCount: Int

    public init(
        manufacturerID: String?,
        productName: String?,
        rangeMinHz: Int?,
        rangeMaxHz: Int?,
        timings: [EDIDTiming],
        extensionBlockCount: Int
    ) {
        self.manufacturerID = manufacturerID
        self.productName = productName
        self.rangeMinHz = rangeMinHz
        self.rangeMaxHz = rangeMaxHz
        self.timings = timings
        self.extensionBlockCount = extensionBlockCount
    }

    /// Highest declared timing refresh rate for a specific physical pixel resolution.
    public func maxDeclaredHz(width: Int, height: Int) -> Double? {
        timings
            .filter { $0.width == width && $0.height == height && !$0.isInterlaced }
            .map(\.refreshHz)
            .max()
    }

    public var overallMaxDeclaredHz: Double? {
        timings
            .filter { !$0.isInterlaced }
            .map(\.refreshHz)
            .max()
    }
}

public enum EDIDParser {
    private static let baseHeader: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]

    public static func parse(_ data: Data) -> ParsedEDID? {
        let bytes = [UInt8](data)
        guard bytes.count >= 128 else { return nil }
        guard Array(bytes[0..<8]) == baseHeader else { return nil }
        guard verifyChecksum(bytes[0..<128]) else { return nil }

        // Manufacturer PNP 3-letter ID (bytes 8..9, big-endian 5-bit ASCII offset by 64).
        let mfgRaw = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
        let c1 = Int((mfgRaw >> 10) & 0x1F)
        let c2 = Int((mfgRaw >> 5) & 0x1F)
        let c3 = Int(mfgRaw & 0x1F)
        let manufacturerID: String? = (c1 >= 1 && c1 <= 26 && c2 >= 1 && c2 <= 26 && c3 >= 1 && c3 <= 26)
            ? String([Character(UnicodeScalar(c1 + 64)!), Character(UnicodeScalar(c2 + 64)!), Character(UnicodeScalar(c3 + 64)!)])
            : nil

        var productName: String?
        var rangeMinHz: Int?
        var rangeMaxHz: Int?
        var timings: [EDIDTiming] = []

        // Parse 4 18-byte descriptor blocks in Base EDID (offsets 54, 72, 90, 108).
        for slot in 0..<4 {
            let offset = 54 + slot * 18
            guard offset + 18 <= 128 else { break }
            if bytes[offset] == 0 && bytes[offset + 1] == 0 {
                let tag = bytes[offset + 3]
                if tag == 0xFC {
                    let rawName = bytes[(offset + 5)..<(offset + 18)]
                    let cleaned = String(bytes: rawName, encoding: .ascii)?
                        .components(separatedBy: CharacterSet.newlines).first?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let cleaned, !cleaned.isEmpty {
                        productName = cleaned
                    }
                } else if tag == 0xFD {
                    let minV = Int(bytes[offset + 5])
                    let maxV = Int(bytes[offset + 6])
                    if minV > 0 && maxV >= minV {
                        rangeMinHz = minV
                        rangeMaxHz = maxV
                    }
                }
            } else if let timing = parseDetailedTiming(bytes, offset: offset) {
                timings.append(timing)
            }
        }

        // Parse CTA-861 extension blocks (128 bytes each), verifying each block's checksum.
        let declaredExtensions = Int(bytes[126])
        let availableExtensions = min(declaredExtensions, (bytes.count - 128) / 128)
        for extIdx in 0..<max(0, availableExtensions) {
            let base = 128 + extIdx * 128
            guard base + 128 <= bytes.count else { break }
            guard verifyChecksum(bytes[base..<(base + 128)]) else { continue }
            let tag = bytes[base]
            if tag == 0x02 { // CTA-861 Extension
                let dtdOffset = Int(bytes[base + 2])
                if dtdOffset >= 4 && dtdOffset < 127 {
                    var cursor = base + dtdOffset
                    while cursor + 18 <= base + 127 {
                        if bytes[cursor] == 0 && bytes[cursor + 1] == 0 {
                            break
                        }
                        if let timing = parseDetailedTiming(bytes, offset: cursor) {
                            timings.append(timing)
                        }
                        cursor += 18
                    }
                }
            }
        }

        return ParsedEDID(
            manufacturerID: manufacturerID,
            productName: productName,
            rangeMinHz: rangeMinHz,
            rangeMaxHz: rangeMaxHz,
            timings: timings,
            extensionBlockCount: availableExtensions
        )
    }

    private static func verifyChecksum(_ slice: ArraySlice<UInt8>) -> Bool {
        var sum: UInt8 = 0
        for b in slice {
            sum &+= b
        }
        return sum == 0
    }

    private static func parseDetailedTiming(_ bytes: [UInt8], offset: Int) -> EDIDTiming? {
        guard offset + 18 <= bytes.count else { return nil }
        let pclk10k = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        guard pclk10k > 0 else { return nil }

        let hActive = Int(bytes[offset + 2]) | ((Int(bytes[offset + 4]) & 0xF0) << 4)
        let hBlank = Int(bytes[offset + 3]) | ((Int(bytes[offset + 4]) & 0x0F) << 8)
        let vActive = Int(bytes[offset + 5]) | ((Int(bytes[offset + 7]) & 0xF0) << 4)
        let vBlank = Int(bytes[offset + 6]) | ((Int(bytes[offset + 7]) & 0x0F) << 8)

        let hTotal = hActive + hBlank
        let vTotal = vActive + vBlank
        guard hActive >= 320, vActive >= 200, hTotal > 0, vTotal > 0 else { return nil }

        let pixelClockHz = Double(pclk10k) * 10_000.0
        let refreshHz = pixelClockHz / Double(hTotal * vTotal)
        guard refreshHz >= 20.0 && refreshHz <= 600.0 else { return nil }

        let interlaced = (bytes[offset + 17] & 0x80) != 0
        return EDIDTiming(
            width: hActive,
            height: vActive,
            refreshHz: (refreshHz * 100.0).rounded() / 100.0,
            pixelClockMHz: (pixelClockHz / 1_000_000.0 * 100.0).rounded() / 100.0,
            isInterlaced: interlaced
        )
    }
}

// MARK: - Display Inspection & Dock A/B Comparison

public enum DisplayRefreshDiagnosis: Equatable, Codable, Sendable {
    case higherModeInMacOS(currentHz: Double, offeredHz: Double)
    case edidExceedsMacOS(edidHz: Double, offeredHz: Double)
    case optimal
    case unknown
}

public struct DisplayInspection: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let displayID: UInt32
    public let name: String
    public let isBuiltIn: Bool
    public let physicalWidth: Int?
    public let physicalHeight: Int?
    public let activeHz: Double?
    public let macOSMaxOfferedHz: Double?
    public let edidMaxHz: Double?
    public let edidRangeMaxHz: Int?
    public let linkSummary: String?
    public let supportsHDR: Bool?
    public let supportsVRR: Bool?
    public let connectionDescription: String?
    public let matchedPortID: String?
    // Local comparison only. Do not export serial numbers in a display report.
    var dockIdentity: Data?
    public var canIdentifyForDockCheck: Bool { dockIdentity != nil }

    public init(
        id: String,
        displayID: UInt32,
        name: String,
        isBuiltIn: Bool,
        physicalWidth: Int?,
        physicalHeight: Int?,
        activeHz: Double?,
        macOSMaxOfferedHz: Double?,
        edidMaxHz: Double?,
        edidRangeMaxHz: Int?,
        linkSummary: String?,
        supportsHDR: Bool?,
        supportsVRR: Bool?,
        connectionDescription: String?,
        matchedPortID: String? = nil
    ) {
        self.id = id
        self.displayID = displayID
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.physicalWidth = physicalWidth
        self.physicalHeight = physicalHeight
        self.activeHz = activeHz
        self.macOSMaxOfferedHz = macOSMaxOfferedHz
        self.edidMaxHz = edidMaxHz
        self.edidRangeMaxHz = edidRangeMaxHz
        self.linkSummary = linkSummary
        self.supportsHDR = supportsHDR
        self.supportsVRR = supportsVRR
        self.connectionDescription = connectionDescription
        self.matchedPortID = matchedPortID
    }

    public var diagnosis: DisplayRefreshDiagnosis {
        // A range limit or a timing at a different resolution is not evidence for this mode.
        guard let edid = edidMaxHz, let offered = macOSMaxOfferedHz,
              edid > 0, offered > 0 else { return .unknown }
        if let active = activeHz, offered - active >= 2.0 {
            return .higherModeInMacOS(currentHz: active, offeredHz: offered)
        }
        if edid - offered >= 2.0 {
            return .edidExceedsMacOS(edidHz: edid, offeredHz: offered)
        }
        return activeHz == nil ? .unknown : .optimal
    }
}

public struct DockComparisonSnapshot: Equatable, Codable, Sendable {
    // Older snapshots mixed active, logical and offered rates. Require recapture instead of comparing them.
    private let modeEvidenceVersion: Int
    private let dockIdentity: Data?
    public let capturedAt: Date
    public let displayName: String
    public let physicalWidth: Int?
    public let physicalHeight: Int?
    public let activeHz: Double?
    public let macOSMaxOfferedHz: Double?
    public let edidMaxHz: Double?
    public let linkSummary: String?
    public let supportsHDR: Bool?
    public let supportsVRR: Bool?

    public let defaultAudioOutputName: String?

    public static func readDefaultAudioOutputName() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                         &size, &device) == noErr, device != kAudioObjectUnknown else { return nil }
        address.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout.size(ofValue: name))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr,
              let name else { return nil }
        return name.takeRetainedValue() as String
    }

    public init(from display: DisplayInspection, capturedAt: Date = Date(),
                defaultAudioOutputName: String? = DockComparisonSnapshot.readDefaultAudioOutputName()) {
        self.defaultAudioOutputName = defaultAudioOutputName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modeEvidenceVersion = 2
        self.dockIdentity = display.dockIdentity
        self.capturedAt = capturedAt
        self.displayName = display.name
        self.physicalWidth = display.physicalWidth
        self.physicalHeight = display.physicalHeight
        self.activeHz = display.activeHz
        self.macOSMaxOfferedHz = display.macOSMaxOfferedHz
        self.edidMaxHz = display.edidMaxHz
        self.linkSummary = display.linkSummary
        self.supportsHDR = display.supportsHDR
        self.supportsVRR = display.supportsVRR
    }

    fileprivate func identifiesSameDisplay(as other: Self) -> Bool? {
        guard let dockIdentity, let otherIdentity = other.dockIdentity else { return nil }
        return dockIdentity == otherIdentity
    }
}

public struct DockComparisonResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case directUnlockedHigherMode(beforeHz: Double, afterHz: Double, whereChanged: String)
        case baselineHadHigherMode(beforeHz: Double, afterHz: Double)
        case identical
        case insufficientEvidence
        case mismatchWarning(reason: String)
    }

    public let baseline: DockComparisonSnapshot
    public let current: DockComparisonSnapshot
    public var audioSwitch: (from: String, to: String)? {
        guard let a = baseline.defaultAudioOutputName, let b = current.defaultAudioOutputName,
              !a.isEmpty, !b.isEmpty, a != b else { return nil }
        return (a, b)
    }
    public let cableAlsoChanged: Bool
    public let outcome: Outcome

    public static func compare(
        baseline: DockComparisonSnapshot,
        current: DockComparisonSnapshot,
        cableAlsoChanged: Bool
    ) -> DockComparisonResult {
        guard let sameDisplay = baseline.identifiesSameDisplay(as: current),
              let before = baseline.macOSMaxOfferedHz, before > 0,
              let after = current.macOSMaxOfferedHz, after > 0,
              baseline.physicalWidth != nil, baseline.physicalHeight != nil,
              current.physicalWidth != nil, current.physicalHeight != nil else {
            return DockComparisonResult(baseline: baseline, current: current, cableAlsoChanged: cableAlsoChanged,
                                        outcome: .insufficientEvidence)
        }
        if !sameDisplay {
            return DockComparisonResult(baseline: baseline, current: current, cableAlsoChanged: cableAlsoChanged,
                                        outcome: .mismatchWarning(reason: "display"))
        }
        if baseline.physicalWidth != current.physicalWidth || baseline.physicalHeight != current.physicalHeight {
            return DockComparisonResult(
                baseline: baseline,
                current: current,
                cableAlsoChanged: cableAlsoChanged,
                outcome: .mismatchWarning(reason: "resolution")
            )
        }

        let outcome: Outcome
        if after - before >= 2.0 {
            var places: [String] = []
            if let be = baseline.edidMaxHz, let ae = current.edidMaxHz, ae - be >= 2.0 {
                places.append("EDID")
            }
            places.append("macOS")
            if let ba = baseline.activeHz, let aa = current.activeHz, aa - ba >= 2.0 {
                places.append("active")
            }
            outcome = .directUnlockedHigherMode(beforeHz: before, afterHz: after,
                                                whereChanged: places.joined(separator: " + "))
        } else if before - after >= 2.0 {
            outcome = .baselineHadHigherMode(beforeHz: before, afterHz: after)
        } else {
            outcome = .identical
        }
        return DockComparisonResult(baseline: baseline, current: current, cableAlsoChanged: cableAlsoChanged,
                                    outcome: outcome)
    }
}

// MARK: - USB-C / Thunderbolt Port & Honest Pinout Mode Diagram

public enum HardwarePortKind: String, Codable, Sendable {
    case usbC
    case hdmi
    case other
}

public enum PlugOrientation: Int, Codable, Sendable {
    case normal = 1
    case flipped = 2
}

public enum DisplayPortTransportMode: String, Codable, Sendable {
    case none
    case dpAltMode
    case usb4Tunnel
}

public struct EMarkerCapability: Equatable, Codable, Sendable {
    public let productTypeDescription: String
    public let maxCurrentAmps: Int?
    public let maxVoltageVolts: Int?
    public let maxRatedWatts: Int?
    public let speedDescription: String?
    public let specRevision: Int?

    public init(
        productTypeDescription: String,
        maxCurrentAmps: Int?,
        maxVoltageVolts: Int?,
        maxRatedWatts: Int?,
        speedDescription: String?,
        specRevision: Int?
    ) {
        self.productTypeDescription = productTypeDescription
        self.maxCurrentAmps = maxCurrentAmps
        self.maxVoltageVolts = maxVoltageVolts
        self.maxRatedWatts = maxRatedWatts
        self.speedDescription = speedDescription
        self.specRevision = specRevision
    }

    /// Parses USB-PD 3.0+ SOP' Passive/Active Cable VDO (`VDO[3]`) from `IOPortTransportComponentCCUSBPDSOPp`.
    public static func parse(
        vdos: [Data],
        productTypeDescription: String,
        specRevision: Int?
    ) -> EMarkerCapability? {
        guard !vdos.isEmpty else { return nil }
        // In USB-PD Discover Identity response: VDO[0] = ID Header, VDO[1] = Cert Stat, VDO[2] = Product, VDO[3] = Cable VDO.
        guard vdos.count >= 4, vdos[3].count >= 4 else {
            return EMarkerCapability(
                productTypeDescription: productTypeDescription,
                maxCurrentAmps: nil,
                maxVoltageVolts: nil,
                maxRatedWatts: nil,
                speedDescription: nil,
                specRevision: specRevision
            )
        }
        let raw = vdos[3]
        let cableVDO: UInt32 =
            UInt32(raw[raw.startIndex]) |
            (UInt32(raw[raw.startIndex + 1]) << 8) |
            (UInt32(raw[raw.startIndex + 2]) << 16) |
            (UInt32(raw[raw.startIndex + 3]) << 24)

        let speedBits = cableVDO & 0x7
        let speedDescription: String? = switch speedBits {
        case 0: "USB 2.0"
        case 1: "USB 3.2 Gen 1 (5 Gbps)"
        case 2: "USB 3.2 Gen 2 (10 Gbps)"
        case 3: "USB4 Gen 3 (40 Gbps)"
        case 4: "USB4 Gen 4 (80 Gbps)"
        default: nil
        }

        let currentBits = (cableVDO >> 5) & 0x3
        let maxCurrentAmps: Int? = switch currentBits {
        case 1: 3
        case 2: 5
        default: nil
        }

        let voltageBits = (cableVDO >> 9) & 0x3
        let maxVoltageVolts: Int? = switch voltageBits {
        case 0: 20
        case 1: 30
        case 2: 40
        case 3: 50
        default: nil
        }

        let maxRatedWatts: Int?
        if let amps = maxCurrentAmps, let volts = maxVoltageVolts {
            // USB-PD EPR 50V rating caps nominal EPR power at 240W (48V * 5A).
            maxRatedWatts = (volts == 50 && amps == 5) ? 240 : (amps * volts)
        } else {
            maxRatedWatts = nil
        }

        return EMarkerCapability(
            productTypeDescription: productTypeDescription,
            maxCurrentAmps: maxCurrentAmps,
            maxVoltageVolts: maxVoltageVolts,
            maxRatedWatts: maxRatedWatts,
            speedDescription: speedDescription,
            specRevision: specRevision
        )
    }
}

public struct USBCPortInspection: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let name: String
    public let portKind: HardwarePortKind
    public let portNumber: Int
    public let isConnected: Bool
    public let plugOrientation: PlugOrientation?
    public let activeTransports: [String]
    public let activeCable: Bool?
    public let opticalCable: Bool?
    public let dpMode: DisplayPortTransportMode
    public let dpLinkSummary: String?
    public let dpDisplayName: String?
    public let emarker: EMarkerCapability?
    public let connectedDeviceNames: [String]

    public init(
        id: String,
        name: String,
        portKind: HardwarePortKind,
        portNumber: Int,
        isConnected: Bool,
        plugOrientation: PlugOrientation?,
        activeTransports: [String],
        activeCable: Bool?,
        opticalCable: Bool?,
        dpMode: DisplayPortTransportMode,
        dpLinkSummary: String?,
        dpDisplayName: String?,
        emarker: EMarkerCapability?,
        connectedDeviceNames: [String]
    ) {
        self.id = id
        self.name = name
        self.portKind = portKind
        self.portNumber = portNumber
        self.isConnected = isConnected
        self.plugOrientation = plugOrientation
        self.activeTransports = activeTransports
        self.activeCable = activeCable
        self.opticalCable = opticalCable
        self.dpMode = dpMode
        self.dpLinkSummary = dpLinkSummary
        self.dpDisplayName = dpDisplayName
        self.emarker = emarker
        self.connectedDeviceNames = connectedDeviceNames
    }
}

public enum TypeCPinRole: String, Equatable, Sendable {
    case gnd
    case vbus
    case cc
    case vconn
    case usb2
    case usb3
    case displayPort
    case usb4
    case sbuAux
    case inactive
}

public struct TypeCPinSpec: Identifiable, Equatable, Sendable {
    public let id: String // "A1"..."A12", "B12"..."B1"
    public let pinName: String
    public let signalLabel: String
    public let role: TypeCPinRole
    public let isActive: Bool
}

public enum TypeCPinoutMapper {
    /// Generates an honest USB-C 24-pin diagram strictly by specification.
    /// High-speed pairs and CC/VCONN are highlighted ONLY when the port is connected and its orientation & active transports are known.
    public static func rows(for port: USBCPortInspection) -> (top: [TypeCPinSpec], bottom: [TypeCPinSpec]) {
        let transports = Set(port.activeTransports.map { $0.uppercased() })
        let knownState = port.isConnected && port.plugOrientation != nil && !transports.isEmpty
        let flipped = port.plugOrientation == .flipped

        let hasUSB4 = transports.contains("USB4") || transports.contains("TBT3") || transports.contains("THUNDERBOLT")
        let hasDPAlt = port.dpMode == .dpAltMode
        let hasUSB3 = transports.contains("USB3")
        let hasUSB2 = transports.contains("USB2")
        let hasCC = transports.contains("CC")
        let hasVCONN = port.emarker != nil || port.activeCable == true

        // Determine high-speed pair assignments by specification:
        // - USB4 / 4-lane DP Alt Mode uses all 4 differential pairs (TX1, RX1, TX2, RX2).
        // - 2-lane DP Alt Mode + USB3 splits TX1/RX1 for USB3 and TX2/RX2 for DP (or vice versa on flip).
        // - USB3 only activates TX1/RX1 (normal) or TX2/RX2 (flipped).
        func hsRole(sideIsA: Bool, isTX: Bool) -> (TypeCPinRole, String, Bool) {
            guard knownState else { return (.inactive, isTX ? "TX" : "RX", false) }
            if hasUSB4 {
                return (.usb4, isTX ? "USB4" : "USB4", true)
            }
            if hasDPAlt && !hasUSB3 {
                return (.displayPort, "DP", true)
            }
            if hasDPAlt && hasUSB3 {
                let primarySideIsA = !flipped
                if sideIsA == primarySideIsA {
                    return (.usb3, isTX ? "TX" : "RX", true)
                } else {
                    return (.displayPort, "DP", true)
                }
            }
            if hasUSB3 {
                let activeSideIsA = !flipped
                if sideIsA == activeSideIsA {
                    return (.usb3, isTX ? "TX" : "RX", true)
                }
                return (.inactive, isTX ? "TX" : "RX", false)
            }
            return (.inactive, isTX ? "TX" : "RX", false)
        }

        let aTX = hsRole(sideIsA: true, isTX: true)
        let aRX = hsRole(sideIsA: true, isTX: false)
        let bTX = hsRole(sideIsA: false, isTX: true)
        let bRX = hsRole(sideIsA: false, isTX: false)

        let ccActiveOnA = knownState && hasCC && !flipped
        let ccActiveOnB = knownState && hasCC && flipped
        let vconnOnA = knownState && hasVCONN && flipped
        let vconnOnB = knownState && hasVCONN && !flipped
        let auxActive = knownState && (hasDPAlt || hasUSB4)
        let usb2OnA = knownState && hasUSB2 && !flipped
        let usb2OnB = knownState && hasUSB2 && flipped
        let powerActive = knownState

        let top: [TypeCPinSpec] = [
            TypeCPinSpec(id: "A1", pinName: "A1", signalLabel: "GND", role: .gnd, isActive: powerActive),
            TypeCPinSpec(id: "A2", pinName: "A2", signalLabel: aTX.1, role: aTX.0, isActive: aTX.2),
            TypeCPinSpec(id: "A3", pinName: "A3", signalLabel: aTX.1, role: aTX.0, isActive: aTX.2),
            TypeCPinSpec(id: "A4", pinName: "A4", signalLabel: "VBUS", role: .vbus, isActive: powerActive),
            TypeCPinSpec(id: "A5", pinName: "A5", signalLabel: vconnOnA ? "VCN" : "CC1", role: vconnOnA ? .vconn : (ccActiveOnA ? .cc : .inactive), isActive: ccActiveOnA || vconnOnA),
            TypeCPinSpec(id: "A6", pinName: "A6", signalLabel: "D+", role: usb2OnA ? .usb2 : .inactive, isActive: usb2OnA),
            TypeCPinSpec(id: "A7", pinName: "A7", signalLabel: "D-", role: usb2OnA ? .usb2 : .inactive, isActive: usb2OnA),
            TypeCPinSpec(id: "A8", pinName: "A8", signalLabel: auxActive ? "AUX" : "SBU1", role: auxActive ? .sbuAux : .inactive, isActive: auxActive),
            TypeCPinSpec(id: "A9", pinName: "A9", signalLabel: "VBUS", role: .vbus, isActive: powerActive),
            TypeCPinSpec(id: "A10", pinName: "A10", signalLabel: bRX.1, role: bRX.0, isActive: bRX.2),
            TypeCPinSpec(id: "A11", pinName: "A11", signalLabel: bRX.1, role: bRX.0, isActive: bRX.2),
            TypeCPinSpec(id: "A12", pinName: "A12", signalLabel: "GND", role: .gnd, isActive: powerActive),
        ]

        let bottom: [TypeCPinSpec] = [
            TypeCPinSpec(id: "B12", pinName: "B12", signalLabel: "GND", role: .gnd, isActive: powerActive),
            TypeCPinSpec(id: "B11", pinName: "B11", signalLabel: aRX.1, role: aRX.0, isActive: aRX.2),
            TypeCPinSpec(id: "B10", pinName: "B10", signalLabel: aRX.1, role: aRX.0, isActive: aRX.2),
            TypeCPinSpec(id: "B9", pinName: "B9", signalLabel: "VBUS", role: .vbus, isActive: powerActive),
            TypeCPinSpec(id: "B8", pinName: "B8", signalLabel: auxActive ? "AUX" : "SBU2", role: auxActive ? .sbuAux : .inactive, isActive: auxActive),
            TypeCPinSpec(id: "B7", pinName: "B7", signalLabel: "D-", role: usb2OnB ? .usb2 : .inactive, isActive: usb2OnB),
            TypeCPinSpec(id: "B6", pinName: "B6", signalLabel: "D+", role: usb2OnB ? .usb2 : .inactive, isActive: usb2OnB),
            TypeCPinSpec(id: "B5", pinName: "B5", signalLabel: vconnOnB ? "VCN" : "CC2", role: vconnOnB ? .vconn : (ccActiveOnB ? .cc : .inactive), isActive: ccActiveOnB || vconnOnB),
            TypeCPinSpec(id: "B4", pinName: "B4", signalLabel: "VBUS", role: .vbus, isActive: powerActive),
            TypeCPinSpec(id: "B3", pinName: "B3", signalLabel: bTX.1, role: bTX.0, isActive: bTX.2),
            TypeCPinSpec(id: "B2", pinName: "B2", signalLabel: bTX.1, role: bTX.0, isActive: bTX.2),
            TypeCPinSpec(id: "B1", pinName: "B1", signalLabel: "GND", role: .gnd, isActive: powerActive),
        ]

        return (top, bottom)
    }
}

// MARK: - Peripheral Batteries with Honest Freshness

public struct PeripheralBatteryItem: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let name: String
    public let transport: String
    public let batteryPercent: Int?
    public let isConnected: Bool
    /// When the reported percentage was actually observed to change (nil if never observed changing or no battery report).
    public let reportChangedAt: Date?
    public let lastSeenAt: Date
    // First observation is not a measured change. Don't refresh it on cache hits.
    fileprivate let firstSeenAt: Date?

    public func hasFreshBattery(at now: Date) -> Bool {
        isConnected && batteryPercent != nil &&
            (0..<600).contains(now.timeIntervalSince(lastSeenAt)) &&
            (0..<600).contains(now.timeIntervalSince(reportChangedAt ?? firstSeenAt ?? lastSeenAt))
    }

    public init(
        id: String,
        name: String,
        transport: String,
        batteryPercent: Int?,
        isConnected: Bool,
        reportChangedAt: Date?,
        lastSeenAt: Date,
        firstSeenAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.batteryPercent = batteryPercent
        self.isConnected = isConnected
        self.reportChangedAt = reportChangedAt
        self.lastSeenAt = lastSeenAt
        self.firstSeenAt = firstSeenAt ?? lastSeenAt
    }
}

public final class PeripheralBatteryCache: @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()
    private var records: [String: PeripheralBatteryItem] = [:]

    public init(defaults: UserDefaults = .standard, storageKey: String = "purrcore.peripheralBatteryCache.v1") {
        self.defaults = defaults
        self.storageKey = storageKey
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: PeripheralBatteryItem].self, from: data)
        {
            self.records = decoded
        }
    }

    /// Merges newly sampled devices without resetting `reportChangedAt` when a cached percent repeats unchanged.
    public func merge(liveDevices: [PeripheralBatteryItem], now: Date = Date()) -> [PeripheralBatteryItem] {
        lock.lock()
        defer { lock.unlock() }

        let liveIDs = Set(liveDevices.map(\.id))

        // Mark previously cached devices that disappeared as disconnected, preserving their last known percent & timestamps.
        for (key, existing) in records where !liveIDs.contains(key) {
            // Drop disconnected devices older than 24 hours so stale clutter fades naturally.
            if now.timeIntervalSince(existing.lastSeenAt) > 24 * 3_600 {
                records.removeValue(forKey: key)
            } else if existing.isConnected {
                records[key] = PeripheralBatteryItem(
                    id: existing.id,
                    name: existing.name,
                    transport: existing.transport,
                    batteryPercent: existing.batteryPercent,
                    isConnected: false,
                    reportChangedAt: existing.reportChangedAt,
                    lastSeenAt: existing.lastSeenAt,
                    firstSeenAt: existing.firstSeenAt ?? existing.lastSeenAt
                )
            }
        }

        for device in liveDevices {
            if let existing = records[device.id] {
                let effectivePercent = device.batteryPercent ?? existing.batteryPercent
                let changedAt: Date?
                if let newP = device.batteryPercent {
                    if existing.batteryPercent != newP {
                        changedAt = now
                    } else {
                        // Never reset measurement age on repeated identical reads!
                        changedAt = existing.reportChangedAt
                    }
                } else {
                    changedAt = existing.reportChangedAt
                }
                records[device.id] = PeripheralBatteryItem(
                    id: device.id,
                    name: device.name,
                    transport: device.transport,
                    batteryPercent: effectivePercent,
                    isConnected: true,
                    reportChangedAt: changedAt,
                    lastSeenAt: now,
                    firstSeenAt: existing.firstSeenAt ?? existing.lastSeenAt
                )
            } else {
                // First time seeing this device: if it reports a battery percent we only know when we read it,
                // NOT when the hardware measured it — keep reportChangedAt = nil until an actual report delta occurs.
                records[device.id] = PeripheralBatteryItem(
                    id: device.id,
                    name: device.name,
                    transport: device.transport,
                    batteryPercent: device.batteryPercent,
                    isConnected: true,
                    reportChangedAt: nil,
                    lastSeenAt: now
                )
            }
        }

        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: storageKey)
        }

        return records.values.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected && !rhs.isConnected }
            if (lhs.batteryPercent != nil) != (rhs.batteryPercent != nil) { return lhs.batteryPercent != nil }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}

// MARK: - Honest Power & Optional Home Assistant Smart Plug

public enum BuiltInPowerReading: Equatable, Codable, Sendable {
    case batteryFlow(watts: Double, isCharging: Bool, adapterWatts: Int?)
    case unavailableOnDesktop
    case unavailable

    static let idleThreshold = 0.25

    public var isIdle: Bool {
        guard case let .batteryFlow(watts, _, _) = self else { return false }
        return abs(watts) <= Self.idleThreshold
    }
}

public struct HomeAssistantPlugConfig: Equatable, Codable, Sendable {
    public var enabled: Bool
    public var baseURL: String
    public var entityID: String
    public var displayName: String

    public init(enabled: Bool = false, baseURL: String = "", entityID: String = "", displayName: String = "") {
        self.enabled = enabled
        self.baseURL = baseURL
        self.entityID = entityID
        self.displayName = displayName
    }

    public var isConfigured: Bool {
        enabled && !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !entityID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct HomeAssistantPlugReading: Equatable, Codable, Sendable {
    public let label: String
    public let watts: Double
    public let peak60sWatts: Double
    public let fetchedAt: Date
    public let errorMessage: String?

    public init(label: String, watts: Double, peak60sWatts: Double, fetchedAt: Date, errorMessage: String? = nil) {
        self.label = label
        self.watts = watts
        self.peak60sWatts = peak60sWatts
        self.fetchedAt = fetchedAt
        self.errorMessage = errorMessage
    }
}

public enum HomeAssistantTokenStore {
    private static let service = "io.github.purrcore.PurrCore.ha-power"

    public static func normalizedOrigin(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.url?.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let hostRange = components.rangeOfHost, let string = components.string,
              !string[hostRange].contains("%") else { return nil }
        // URLComponents.port is also nil on overflow; don't silently treat that as the default port.
        guard let pathRange = components.rangeOfPath,
              hostRange.upperBound == pathRange.lowerBound || components.port != nil else { return nil }
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return nil }
        let authorityHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(authorityHost):\(port)"
    }

    static func keychainQuery(origin: String) -> [CFString: Any]? {
        guard let account = normalizedOrigin(origin) else { return nil }
        return [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    public static func loadToken(origin: String) -> String {
        guard var query = keychainQuery(origin: origin) else { return "" }
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8)
        else { return "" }
        return token
    }

    @discardableResult
    public static func saveToken(_ token: String, origin: String) -> Bool {
        guard var query = keychainQuery(origin: origin) else { return false }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(trimmed.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        query[kSecValueData] = data
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }
}

public actor HomeAssistantPowerClient {
    private var samples: [(Date, Double)] = []
    private var sampledURL: URL?

    public init() {}

    static func stateURL(config: HomeAssistantPlugConfig) -> URL? {
        let entity = config.entityID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let origin = HomeAssistantTokenStore.normalizedOrigin(config.baseURL),
              !entity.isEmpty, entity.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }),
              entity != ".", entity != "..",
              let base = URL(string: config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let url = base.appendingPathComponent("api/states").appendingPathComponent(entity)
        guard HomeAssistantTokenStore.normalizedOrigin(url.absoluteString) == origin else { return nil }
        return url
    }

    static func watts(state: String, unit: String?) -> Double? {
        guard let value = Double(state.replacingOccurrences(of: ",", with: ".")) else { return nil }
        let watts: Double
        switch unit?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "W", "Вт": watts = value
        case "kW", "кВт": watts = value * 1_000
        case "mW": watts = value / 1_000
        default: return nil
        }
        return watts.isFinite ? watts : nil
    }

    public func fetchReading(config: HomeAssistantPlugConfig, now: Date = Date()) async -> HomeAssistantPlugReading? {
        guard config.isConfigured else { return nil }
        guard let url = Self.stateURL(config: config) else {
            return HomeAssistantPlugReading(label: effectiveLabel(config), watts: 0, peak60sWatts: 0, fetchedAt: now, errorMessage: "invalid_url")
        }
        // Resolve the credential from the final request URL, never a previous server or a caller-supplied token.
        let token = HomeAssistantTokenStore.loadToken(origin: url.absoluteString)
        guard !token.isEmpty else {
            return HomeAssistantPlugReading(label: effectiveLabel(config), watts: 0, peak60sWatts: 0, fetchedAt: now, errorMessage: "token_missing")
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            configuration.timeoutIntervalForResource = 5
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: req, delegate: HomeAssistantNoRedirects())
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return HomeAssistantPlugReading(label: effectiveLabel(config), watts: 0, peak60sWatts: 0, fetchedAt: now, errorMessage: "http_error")
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let stateStr = json["state"] as? String,
                  let attrs = json["attributes"] as? [String: Any],
                  let watts = Self.watts(state: stateStr, unit: attrs["unit_of_measurement"] as? String)
            else {
                return HomeAssistantPlugReading(label: effectiveLabel(config), watts: 0, peak60sWatts: 0, fetchedAt: now, errorMessage: "parse_error")
            }
            let friendlyName = (attrs["friendly_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = !config.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? config.displayName
                : (friendlyName ?? config.entityID)

            if sampledURL != url {
                sampledURL = url
                samples.removeAll()
            }
            samples.append((now, watts))
            samples.removeAll { now.timeIntervalSince($0.0) > 60 }
            let peak = samples.map(\.1).max() ?? watts

            return HomeAssistantPlugReading(
                label: label,
                watts: watts,
                peak60sWatts: peak,
                fetchedAt: now,
                errorMessage: nil
            )
        } catch {
            return HomeAssistantPlugReading(label: effectiveLabel(config), watts: 0, peak60sWatts: 0, fetchedAt: now, errorMessage: "network_error")
        }
    }

    private func effectiveLabel(_ config: HomeAssistantPlugConfig) -> String {
        let custom = config.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? config.entityID : custom
    }
}

final class HomeAssistantNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// MARK: - Complete Hardware Snapshot

public enum MacFormFactor: String, Equatable, Codable, Sendable {
    case macBook
    case macMini
    case macStudio
    case iMac
    case macPro
    case macDesktop
}

public struct HardwareSnapshot: Equatable, Sendable {
    public let capturedAt: Date
    public let displays: [DisplayInspection]
    public let ports: [USBCPortInspection]
    public let peripherals: [PeripheralBatteryItem]
    public let builtInPower: BuiltInPowerReading
    public let externalPlug: HomeAssistantPlugReading?
    public let macModelLabel: String
    public let macSymbolName: String
    public let macFormFactor: MacFormFactor

    public static let empty = HardwareSnapshot(
        capturedAt: .distantPast,
        displays: [],
        ports: [],
        peripherals: [],
        builtInPower: .unavailable,
        externalPlug: nil
    )

    public init(
        capturedAt: Date,
        displays: [DisplayInspection],
        ports: [USBCPortInspection],
        peripherals: [PeripheralBatteryItem],
        builtInPower: BuiltInPowerReading,
        externalPlug: HomeAssistantPlugReading?,
        macModelLabel: String = "Mac",
        macSymbolName: String = "desktopcomputer",
        macFormFactor: MacFormFactor = .macDesktop
    ) {
        self.capturedAt = capturedAt
        self.displays = displays
        self.ports = ports
        self.peripherals = peripherals
        // A missing battery service alone cannot distinguish a desktop from a laptop.
        if builtInPower == .unavailableOnDesktop && (macFormFactor == .macBook || macFormFactor == .macDesktop) {
            self.builtInPower = .unavailable
        } else {
            self.builtInPower = builtInPower
        }
        self.externalPlug = externalPlug
        self.macModelLabel = macModelLabel
        self.macSymbolName = macSymbolName
        self.macFormFactor = macFormFactor
    }
}

// MARK: - Diagnostic Verdict Engine (Astra-Approved Conditions)

public enum DiagnosticVerdictDestination: Equatable, Sendable {
    case memory
    case cpu
    case disk
    case hardwareDisplays
    case hardwarePeripherals
}

public struct DiagnosticVerdict: Equatable, Sendable {
    public enum Severity: Int, Comparable, Sendable {
        case info = 1
        case warning = 2
        case critical = 3

        public static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public enum Kind: Equatable, Sendable {
        case criticalMemory
        case highThermal
        case lowDiskSpace(freeBytes: UInt64)
        case highMemoryPressure(minutes: Int, critical: Bool)
        case sustainedHighCPU(percent: Double, minutes: Int)
        case displayHigherModeInMacOS(displayName: String, currentHz: Int, offeredHz: Int)
        case displayEDIDExceedsMacOS(displayName: String, edidHz: Int, offeredHz: Int)
        case lowPeripheralBattery(deviceName: String, percent: Int)
    }

    public let kind: Kind
    public let severity: Severity
    public let destination: DiagnosticVerdictDestination
    public let displayID: String?

    public init(kind: Kind, severity: Severity, destination: DiagnosticVerdictDestination, displayID: String? = nil) {
        self.kind = kind
        self.severity = severity
        self.destination = destination
        self.displayID = displayID
    }
}

public enum DiagnosticVerdictEngine {
    /// A live warning replaces (rather than stacks with) a sustained or hardware diagnostic.
    public static func menuPriority(snapshot: SystemSnapshot, ssd: SSDSnapshot?, diagnostic: DiagnosticVerdict?) -> DiagnosticVerdict? {
        if snapshot.availability.memory, snapshot.memory.pressure == .critical {
            return DiagnosticVerdict(kind: .criticalMemory, severity: .critical, destination: .memory)
        }
        if snapshot.thermalState == .serious || snapshot.thermalState == .critical {
            return DiagnosticVerdict(kind: .highThermal,
                severity: snapshot.thermalState == .critical ? .critical : .warning, destination: .cpu)
        }
        if let ssd, ssd.totalBytes > 0, ssd.freeBytes < SmartAlertTracker.lowDiskThresholdBytes {
            return DiagnosticVerdict(kind: .lowDiskSpace(freeBytes: ssd.freeBytes), severity: .warning, destination: .disk)
        }
        return diagnostic
    }

    /// Returns ONE verifiable diagnostic fact, or `nil` when nothing warrants interrupting the user.
    /// Rules (per Astra):
    /// 1. Fresh sustained pressure/load always outranks static display mismatches.
    /// 2. Swap alone is never treated as proof of RAM shortage — only sustained macOS memory pressure.
    /// 3. Never fabricates "everything is fine"; silence means no confirmed issue.
    public static func evaluate(
        snapshot: SystemSnapshot,
        hardware: HardwareSnapshot,
        sustainedPressureSeconds: TimeInterval,
        sustainedHighCPUSeconds: TimeInterval,
        now: Date = Date()
    ) -> DiagnosticVerdict? {
        // Priority 1: Sustained high/critical memory pressure (>= 120s).
        if snapshot.availability.memory,
           (snapshot.memory.pressure == .critical || snapshot.memory.pressure == .warning),
           sustainedPressureSeconds >= 120
        {
            let mins = max(2, Int((sustainedPressureSeconds / 60.0).rounded(.down)))
            let isCritical = snapshot.memory.pressure == .critical
            return DiagnosticVerdict(
                kind: .highMemoryPressure(minutes: mins, critical: isCritical),
                severity: isCritical ? .critical : .warning,
                destination: .memory
            )
        }

        // Priority 2: Sustained high CPU (>= 120s above 85%).
        if snapshot.availability.cpu, snapshot.cpuPercent >= 85.0, sustainedHighCPUSeconds >= 120 {
            let mins = max(2, Int((sustainedHighCPUSeconds / 60.0).rounded(.down)))
            return DiagnosticVerdict(
                kind: .sustainedHighCPU(percent: snapshot.cpuPercent, minutes: mins),
                severity: .warning,
                destination: .cpu
            )
        }

        // Priority 3: Verified display refresh rate discrepancy (fresh hardware snapshot < 10 min old).
        if now.timeIntervalSince(hardware.capturedAt) < 600 {
            for display in hardware.displays where !display.isBuiltIn {
                switch display.diagnosis {
                case let .higherModeInMacOS(currentHz, offeredHz):
                    return DiagnosticVerdict(
                        kind: .displayHigherModeInMacOS(
                            displayName: display.name,
                            currentHz: Int(currentHz.rounded()),
                            offeredHz: Int(offeredHz.rounded())
                        ),
                        severity: .info,
                        destination: .hardwareDisplays,
                        displayID: display.id
                    )
                case let .edidExceedsMacOS(edidHz, offeredHz):
                    return DiagnosticVerdict(
                        kind: .displayEDIDExceedsMacOS(
                            displayName: display.name,
                            edidHz: Int(edidHz.rounded()),
                            offeredHz: Int(offeredHz.rounded())
                        ),
                        severity: .info,
                        destination: .hardwareDisplays,
                        displayID: display.id
                    )
                case .optimal, .unknown:
                    continue
                }
            }
        }

        // Priority 4: Fresh low peripheral battery (<= 15%, connected).
        if now.timeIntervalSince(hardware.capturedAt) < 600,
           let low = hardware.peripherals.first(where: {
               $0.hasFreshBattery(at: now) && ($0.batteryPercent ?? 100) <= 15
           }) {
            if let pct = low.batteryPercent {
                return DiagnosticVerdict(
                    kind: .lowPeripheralBattery(deviceName: low.name, percent: pct),
                    severity: .warning,
                    destination: .hardwarePeripherals
                )
            }
        }

        return nil
    }
}

// MARK: - Live Zero-Root Hardware Sampler

public final class HardwareInspector: @unchecked Sendable {
    private let batteryCache: PeripheralBatteryCache?

    public init(batteryCache: PeripheralBatteryCache? = PeripheralBatteryCache()) {
        self.batteryCache = batteryCache
    }

    public func sample(externalPlug: HomeAssistantPlugReading? = nil, now: Date = Date()) -> HardwareSnapshot {
        let portResult = readPortsAndDisplayLinks()
        let displays = autoreleasepool { readDisplays(dpLinks: portResult.displayLinks) }
        let peripherals = readPeripherals(now: now)
        let power = readBuiltInPower()
        let identity = readMacIdentity(hasBattery: {
            if case .batteryFlow = power { return true }
            return false
        }())

        return HardwareSnapshot(
            capturedAt: now,
            displays: displays,
            ports: portResult.ports,
            peripherals: peripherals,
            builtInPower: power,
            externalPlug: externalPlug,
            macModelLabel: identity.label,
            macSymbolName: identity.symbol,
            macFormFactor: identity.formFactor
        )
    }

    public static func resolveMacIdentity(model: String, hasBattery: Bool) -> (label: String, symbol: String, formFactor: MacFormFactor) {
        let lower = model.lowercased()
        if lower.hasPrefix("macbookpro") { return ("MacBook Pro", "laptopcomputer", .macBook) }
        if lower.hasPrefix("macbookair") { return ("MacBook Air", "laptopcomputer", .macBook) }
        if lower.contains("macbook") || hasBattery {
            return ("MacBook", "laptopcomputer", .macBook)
        }
        if lower.contains("macmini") || ["Mac14,3", "Mac14,12", "Mac16,10", "Mac16,11"].contains(model) {
            return ("Mac mini", "macmini", .macMini)
        }
        if lower.contains("macstudio") || ["Mac13,1", "Mac13,2", "Mac14,13", "Mac14,14", "Mac15,14", "Mac16,9"].contains(model) {
            return ("Mac Studio", "macstudio", .macStudio)
        }
        if lower.contains("imac") || ["Mac15,4", "Mac15,5", "Mac16,2", "Mac16,3"].contains(model) {
            return ("iMac", "desktopcomputer", .iMac)
        }
        if lower.contains("macpro") || model == "Mac14,8" {
            return ("Mac Pro", "macpro.gen3", .macPro)
        }
        return (model.isEmpty ? "Mac" : model, "desktopcomputer", .macDesktop)
    }

    private func readMacIdentity(hasBattery: Bool) -> (label: String, symbol: String, formFactor: MacFormFactor) {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = ""
        if size > 1 {
            var buf = [CChar](repeating: 0, count: size)
            if sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 {
                model = String(cString: buf)
            }
        }
        return Self.resolveMacIdentity(model: model, hasBattery: hasBattery)
    }

    // MARK: - Displays (CoreGraphics + IOKit AppleCLCD2/EDID)

    private struct DisplayLinkInfo {
        let portID: String
        let productName: String?
        let edidData: Data?
        let linkSummary: String?
        let connectionDescription: String?
    }

    private struct CLCDDisplayMeta {
        let productName: String?
        let nativeWidth: Int?
        let nativeHeight: Int?
        let supportsHDR: Bool?
        let supportsVRR: Bool?
    }

    /// Identifies synthetic software-only dummy displays (e.g. BetterDisplay `0xf0f0` HiDPI dummies)
    /// that must not duplicate or impersonate a real physical monitor in hardware inspection.
    public static func isVirtualDummyDisplay(
        vendorNumber: UInt32,
        isBuiltIn: Bool,
        mirroredByOtherDisplay: Bool
    ) -> Bool {
        guard !isBuiltIn else { return false }
        if vendorNumber == 0xF0F0 {
            return true
        }
        if mirroredByOtherDisplay && (vendorNumber == 0x0000 || vendorNumber == 0x756E6B6E) {
            return true
        }
        return false
    }

    /// Only used to join the current CG and IOKit snapshots. Never persist or export serials.
    struct DisplayIdentity: Equatable {
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32

        static func fromEDID(_ data: Data) -> Self? {
            guard EDIDParser.parse(data)?.manufacturerID != nil else { return nil }
            return data.withUnsafeBytes { bytes in
                Self(vendor: UInt32(UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt16.self))),
                     model: UInt32(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 10, as: UInt16.self))),
                     serial: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
            }
        }

        func matches(_ other: Self?) -> Bool {
            guard let other, vendor != 0, model != 0, vendor == other.vendor, model == other.model else { return false }
            let unknown: [UInt32] = [0, .max, 0x01010101]
            return serial == other.serial || unknown.contains(serial) || unknown.contains(other.serial)
        }

        func uniqueDockIdentity(among displays: [Self], edid: Data?) -> Data? {
            // A numeric CG serial can be a model-wide default even for a single
            // attached panel. Require a serial descriptor from its one-to-one,
            // checksum-verified EDID. Names and connector IDs can change on replug.
            guard displays.filter({ matches($0) }).count == 1,
                  let edid, let panel = Self.fromEDID(edid), matches(panel) else { return nil }
            let bytes = [UInt8](edid.prefix(128))
            for offset in stride(from: 54, through: 108, by: 18) {
                guard bytes[offset..<(offset + 5)].elementsEqual([0, 0, 0, 0xff, 0]) else { continue }
                let field = bytes[(offset + 5)..<(offset + 18)].prefix { $0 != 0 && $0 != 10 }
                guard field.allSatisfy({ (32...126).contains($0) }),
                      let value = String(bytes: field, encoding: .ascii)?.trimmingCharacters(in: .whitespaces),
                      value.count >= 4, Set(value).count > 1,
                      !["serial", "serial number", "unknown", "12345678", "123456789", "1234567890"].contains(value.lowercased())
                else { return nil }
                return Data(SHA256.hash(data: Data("dock:\(vendor):\(model):\(panel.serial):\(value)".utf8)))
            }
            return nil
        }
    }

    static func matchDisplayLinks(_ displays: [DisplayIdentity], _ links: [DisplayIdentity?]) -> [Int?] {
        displays.map { display in
            let candidates = links.indices.filter { display.matches(links[$0]) }
            guard candidates.count == 1, let index = candidates.first,
                  displays.filter({ $0.matches(links[index]) }).count == 1 else { return nil }
            return index
        }
    }

    /// A scaled HiDPI framebuffer can be larger than the actual output timing.
    static func isPhysicalMode(pixels: (Int, Int), scaled: Bool, native: Bool, panel: (Int, Int)?) -> Bool {
        guard scaled else { return true }
        if let panel { return pixels == panel }
        return native
    }

    private func readDisplays(dpLinks: [DisplayLinkInfo]) -> [DisplayInspection] {
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return [] }
        var rawIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetOnlineDisplayList(displayCount, &rawIDs, &displayCount) == .success else { return [] }

        let onlineIDs = Array(rawIDs.prefix(Int(displayCount)))
        let ids = onlineIDs.filter { displayID in
            let isBuiltIn = CGDisplayIsBuiltin(displayID) != 0
            let vendor = CGDisplayVendorNumber(displayID)
            let mirroredByOther = onlineIDs.contains { other in
                other != displayID && CGDisplayMirrorsDisplay(other) == displayID
            }
            return !Self.isVirtualDummyDisplay(
                vendorNumber: vendor,
                isBuiltIn: isBuiltIn,
                mirroredByOtherDisplay: mirroredByOther
            )
        }

        let clcdMetas = readCLCDDisplayAttributes()
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let external = ids.indices.filter { CGDisplayIsBuiltin(ids[$0]) == 0 }
        let identities = external.map { index in
            let id = ids[index]
            return DisplayIdentity(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                                   serial: CGDisplaySerialNumber(id))
        }
        let linkIndices = Self.matchDisplayLinks(identities, dpLinks.map { $0.edidData.flatMap(DisplayIdentity.fromEDID) })
        var linksByDisplay: [Int: DisplayLinkInfo] = [:]
        for (i, linkIndex) in zip(external, linkIndices) {
            guard let linkIndex else { continue }
            let link = dpLinks[linkIndex]
            guard dpLinks.filter({ $0.portID == link.portID }).count == 1 else { continue }
            linksByDisplay[i] = link
        }
        // Legacy EDIDs can identify a panel but not a connector.
        let legacyEDIDs = linksByDisplay.count < external.count ? readIODisplayEDIDs() : []
        let legacyIndices = Self.matchDisplayLinks(identities, legacyEDIDs.map(DisplayIdentity.fromEDID))
        var legacyByDisplay: [Int: Data] = [:]
        for (index, match) in zip(external, legacyIndices) {
            if let match { legacyByDisplay[index] = legacyEDIDs[match] }
        }
        var results: [DisplayInspection] = []
        for (index, displayID) in ids.enumerated() {
            let isBuiltIn = CGDisplayIsBuiltin(displayID) != 0
            let matchedLink = linksByDisplay[index]
            let edid = matchedLink?.edidData ?? legacyByDisplay[index]
            let parsedEDID = edid.flatMap(EDIDParser.parse)
            let matchedCLCD: CLCDDisplayMeta? = {
                guard let name = matchedLink?.productName, !name.isEmpty,
                      dpLinks.filter({ $0.productName == name }).count == 1 else { return nil }
                let matches = clcdMetas.filter { $0.productName == name }
                return matches.count == 1 ? matches[0] : nil
            }()
            let panel = matchedCLCD.flatMap { meta -> (Int, Int)? in
                guard let width = meta.nativeWidth, let height = meta.nativeHeight else { return nil }
                return (width, height)
            }
            func physicalSize(_ mode: CGDisplayMode) -> (Int, Int)? {
                let pixels = (mode.pixelWidth, mode.pixelHeight)
                guard mode.ioFlags & UInt32(kDisplayModeInterlacedFlag | kDisplayModeStretchedFlag) == 0,
                      Self.isPhysicalMode(pixels: pixels, scaled: pixels != (mode.width, mode.height),
                                          native: mode.ioFlags & UInt32(kDisplayModeNativeFlag) != 0, panel: panel)
                else { return nil }
                return pixels
            }
            let currentMode = CGDisplayCopyDisplayMode(displayID)
            let size = currentMode.flatMap(physicalSize)
            let rawActiveHz = currentMode?.refreshRate ?? 0
            let activeHz: Double? = rawActiveHz > 0 ? (rawActiveHz * 100.0).rounded() / 100.0 : nil

            var maxOfferedHz: Double?
            if let size, let allModes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] {
                for mode in allModes {
                    guard let offeredSize = physicalSize(mode), offeredSize == size else { continue }
                    let hz = mode.refreshRate
                    if hz > 0 {
                        maxOfferedHz = max(maxOfferedHz ?? 0, (hz * 100.0).rounded() / 100.0)
                    }
                }
            }

            let edidMaxAtRes = size.flatMap { parsedEDID?.maxDeclaredHz(width: $0.0, height: $0.1) }

            let displayName = parsedEDID?.productName
                ?? matchedCLCD?.productName
                ?? matchedLink?.productName
                ?? (isBuiltIn ? "Built-in Display" : "External Display \(index + 1)")

            var display = DisplayInspection(
                id: "display-\(displayID)",
                displayID: displayID,
                name: displayName,
                isBuiltIn: isBuiltIn,
                physicalWidth: size?.0,
                physicalHeight: size?.1,
                activeHz: activeHz,
                macOSMaxOfferedHz: maxOfferedHz,
                edidMaxHz: edidMaxAtRes,
                edidRangeMaxHz: parsedEDID?.rangeMaxHz,
                linkSummary: matchedLink?.linkSummary,
                supportsHDR: matchedCLCD?.supportsHDR,
                supportsVRR: matchedCLCD?.supportsVRR,
                connectionDescription: matchedLink?.connectionDescription,
                matchedPortID: matchedLink?.portID
            )
            if let position = external.firstIndex(of: index) {
                display.dockIdentity = identities[position].uniqueDockIdentity(among: identities, edid: edid)
            }
            results.append(display)
        }
        return results
    }

    private func readCLCDDisplayAttributes() -> [CLCDDisplayMeta] {
        var metas: [CLCDDisplayMeta] = []
        for className in ["AppleCLCD2", "IOMobileFramebufferShim"] {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iterator) }
            var service = IOIteratorNext(iterator)
            while service != 0 {
                defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
                guard let props = readProperties(of: service),
                      let attrs = props["DisplayAttributes"] as? [String: Any]
                else { continue }

                let prodAttrs = attrs["ProductAttributes"] as? [String: Any]
                let name = prodAttrs?["ProductName"] as? String
                let nativeW = (attrs["NativeFormatHorizontalPixels"] as? NSNumber)?.intValue
                let nativeH = (attrs["NativeFormatVerticalPixels"] as? NSNumber)?.intValue
                let hdr = (attrs["SupportsPQEOTF"] as? Bool) ?? (attrs["SupportsHDRGammaEOTF"] as? Bool)
                let vrr = attrs["SupportsVariableRefreshRate"] as? Bool

                if name != nil || hdr != nil || vrr != nil {
                    let meta = CLCDDisplayMeta(
                        productName: name,
                        nativeWidth: nativeW,
                        nativeHeight: nativeH,
                        supportsHDR: hdr,
                        supportsVRR: vrr
                    )
                    metas.append(meta)
                }
            }
        }
        return metas
    }

    private func readIODisplayEDIDs() -> [Data] {
        var results: [Data] = []
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == KERN_SUCCESS else {
            return results
        }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            if let props = readProperties(of: service), let edid = props["IODisplayEDID"] as? Data {
                results.append(edid)
            }
        }
        return results
    }

    // MARK: - USB-C / Thunderbolt / HDMI Ports (`IOPort`)

    private func readPortsAndDisplayLinks() -> (ports: [USBCPortInspection], displayLinks: [DisplayLinkInfo]) {
        var ports: [USBCPortInspection] = []
        var displayLinks: [DisplayLinkInfo] = []

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPort"), &iterator) == KERN_SUCCESS else {
            return ([], [])
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            guard let props = readProperties(of: service) else { continue }
            guard (props["BuiltIn"] as? Bool) == true else { continue }

            var nameBuf = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(service, &nameBuf)
            let rawName = String(cString: nameBuf)

            let portTypeCode = (props["PortType"] as? NSNumber)?.intValue ?? 0
            let portNumber = (props["PortNumber"] as? NSNumber)?.intValue ?? 0
            let isConnected = (props["ConnectionActive"] as? Bool) == true
            let orientationRaw = (props["PlugOrientation"] as? NSNumber)?.intValue
            let orientation = orientationRaw.flatMap(PlugOrientation.init(rawValue:))
            let activeTransports = (props["TransportsActive"] as? [String]) ?? []
            let activeCable = props["ActiveCable"] as? Bool
            let opticalCable = props["OpticalCable"] as? Bool

            let portKind: HardwarePortKind
            if rawName.localizedCaseInsensitiveContains("HDMI") || portTypeCode == 6 {
                portKind = .hdmi
            } else if rawName.localizedCaseInsensitiveContains("USB-C") || portTypeCode == 2 {
                portKind = .usbC
            } else {
                portKind = .other
            }

            // Traverse immediate children for CC/SOP', DisplayPort, and USB device names.
            let portID = "\(rawName)-\(portNumber)"
            var emarker: EMarkerCapability?
            var dpLinkSummary: String?
            var dpDisplayName: String?
            var dpActive = false
            var usbNames: [String] = []

            var childIter: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(service, kIOServicePlane, &childIter) == KERN_SUCCESS {
                defer { IOObjectRelease(childIter) }
                var child = IOIteratorNext(childIter)
                while child != 0 {
                    defer { IOObjectRelease(child); child = IOIteratorNext(childIter) }
                    let childProps = readProperties(of: child) ?? [:]
                    let childClass = className(of: child)

                    if childClass.contains("DisplayPort") {
                        let isDPActive = (childProps["Active"] as? Bool) == true
                        let edidData = (childProps["EDID"] as? Data)
                            ?? ((childProps["Metadata"] as? [String: Any])?["EDID"] as? Data)
                        let meta = childProps["Metadata"] as? [String: Any]
                        let productName = meta?["ProductName"] as? String
                        let dfpDesc = meta?["DFP Type Description"] as? String
                        let lanes = (childProps["LaneCount"] as? NSNumber)?.intValue ?? 0
                        let linkRateCode = (childProps["LinkRate"] as? NSNumber)?.intValue ?? 0
                        let freqHz: Double? = {
                            if let arr = childProps["NominalSignalingFrequenciesHz"] as? [NSNumber] {
                                return arr.map(\.doubleValue).max()
                            }
                            if let set = childProps["NominalSignalingFrequenciesHz"] as? NSSet {
                                return set.compactMap { ($0 as? NSNumber)?.doubleValue }.max()
                            }
                            return nil
                        }()
                        let linkStr = formatDPLink(freqHz: freqHz, linkRateCode: linkRateCode, lanes: lanes)

                        if isDPActive || (childProps["Active"] == nil && isConnected && edidData != nil) {
                            dpActive = isDPActive
                            dpLinkSummary = linkStr
                            dpDisplayName = productName
                            displayLinks.append(DisplayLinkInfo(
                                portID: portID,
                                productName: productName ?? edidData.flatMap(EDIDParser.parse)?.productName,
                                edidData: edidData,
                                linkSummary: linkStr,
                                connectionDescription: dfpDesc ?? (portKind == .hdmi ? "HDMI" : "USB-C DisplayPort")
                            ))
                        }
                    } else if childClass.contains("IOPortTransportStateCC") {
                        // Look for SOP' (E-Marker) child component.
                        var ccIter: io_iterator_t = 0
                        if IORegistryEntryGetChildIterator(child, kIOServicePlane, &ccIter) == KERN_SUCCESS {
                            defer { IOObjectRelease(ccIter) }
                            var comp = IOIteratorNext(ccIter)
                            while comp != 0 {
                                defer { IOObjectRelease(comp); comp = IOIteratorNext(ccIter) }
                                if className(of: comp).contains("SOPp"),
                                   let compProps = readProperties(of: comp)
                                {
                                    let meta = compProps["Metadata"] as? [String: Any]
                                    let vdos = (meta?["VDOs"] as? [Data]) ?? []
                                    let desc = (compProps["Product Type Description"] as? String)
                                        ?? (meta?["Product Type Description"] as? String)
                                        ?? "E-Marker"
                                    let specRev = (compProps["Specification Revision"] as? NSNumber)?.intValue
                                    emarker = EMarkerCapability.parse(
                                        vdos: vdos,
                                        productTypeDescription: desc,
                                        specRevision: specRev
                                    )
                                }
                            }
                        }
                    }

                    // Collect readable USB device product names from active USB2/USB3/USB4 transport children.
                    let childActive = (childProps["Active"] as? Bool) ?? true
                    if childActive, !childClass.contains("DisplayPort") {
                        let meta = childProps["Metadata"] as? [String: Any]
                        let prod = (childProps["USB Product Name"] as? String)
                            ?? (childProps["Product"] as? String)
                            ?? (meta?["Product"] as? String)
                            ?? (meta?["ProductName"] as? String)
                        let mfg = (childProps["Manufacturer"] as? String)
                            ?? (meta?["Manufacturer"] as? String)
                        if let prod {
                            let cleanProd = prod.trimmingCharacters(in: .whitespacesAndNewlines)
                            let cleanMfg = (mfg ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            let formatted: String
                            if !cleanMfg.isEmpty,
                               cleanMfg.caseInsensitiveCompare("Apple Inc.") != .orderedSame,
                               !cleanProd.localizedCaseInsensitiveContains(cleanMfg)
                            {
                                formatted = "\(cleanMfg) \(cleanProd)"
                            } else {
                                formatted = cleanProd
                            }
                            if !formatted.isEmpty && !usbNames.contains(formatted) {
                                usbNames.append(formatted)
                            }
                        }
                    }
                }
            }

            let upperTransports = Set(activeTransports.map { $0.uppercased() })
            let dpMode: DisplayPortTransportMode
            if dpActive || upperTransports.contains("DISPLAYPORT") {
                if upperTransports.contains("USB4") || upperTransports.contains("THUNDERBOLT") || upperTransports.contains("TBT3") {
                    dpMode = .usb4Tunnel
                } else {
                    dpMode = .dpAltMode
                }
            } else {
                dpMode = .none
            }

            ports.append(USBCPortInspection(
                id: portID,
                name: rawName,
                portKind: portKind,
                portNumber: portNumber,
                isConnected: isConnected,
                plugOrientation: orientation,
                activeTransports: activeTransports,
                activeCable: activeCable,
                opticalCable: opticalCable,
                dpMode: dpMode,
                dpLinkSummary: dpLinkSummary,
                dpDisplayName: dpDisplayName,
                emarker: emarker,
                connectedDeviceNames: usbNames
            ))
        }

        ports.sort { lhs, rhs in
            if lhs.portKind != rhs.portKind {
                return lhs.portKind == .usbC && rhs.portKind != .usbC
            }
            return lhs.portNumber < rhs.portNumber
        }
        return (ports, displayLinks)
    }

    private func formatDPLink(freqHz: Double?, linkRateCode: Int = 0, lanes: Int) -> String? {
        let standard: String?
        if let freqHz, freqHz > 0 {
            let gbps = freqHz / 1_000_000_000.0
            switch gbps {
            case 19.0...: standard = "UHBR20"
            case 13.0..<19.0: standard = "UHBR13.5"
            case 9.5..<13.0: standard = "UHBR10"
            case 7.5..<9.5: standard = "HBR3"
            case 5.0..<7.5: standard = "HBR2"
            case 2.4..<5.0: standard = "HBR"
            default: standard = "RBR"
            }
        } else {
            switch linkRateCode {
            case 1: standard = "RBR"
            case 2: standard = "HBR"
            case 3: standard = "HBR2"
            case 4: standard = "HBR3"
            case 5: standard = "UHBR10"
            case 6: standard = "UHBR13.5"
            case 7: standard = "UHBR20"
            default: standard = nil
            }
        }
        guard let standard else { return nil }
        return lanes > 0 ? "\(standard) × \(lanes)" : standard
    }

    // MARK: - Peripheral Batteries (Zero-Root IOKit HID)

    private func readPeripherals(now: Date) -> [PeripheralBatteryItem] {
        var live: [String: PeripheralBatteryItem] = [:]

        for className in ["AppleDeviceManagementHIDEventService", "IOHIDDevice", "AppleBluetoothHIDKeyboard", "BNBMouseDevice"] {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iterator) }
            var service = IOIteratorNext(iterator)
            while service != 0 {
                defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
                guard let props = readProperties(of: service) else { continue }
                let transport = (props["Transport"] as? String) ?? ""
                let product = (props["Product"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let battery = (props["BatteryPercent"] as? NSNumber)?.intValue

                // Only include real external wireless/BT/HID peripherals (skip internal SPU/SPMI/Audio/wakehint stubs).
                let isWireless = transport.localizedCaseInsensitiveContains("Bluetooth")
                guard battery != nil || (isWireless && !product.isEmpty) else { continue }
                guard !product.isEmpty else { continue }
                if product.localizedCaseInsensitiveContains("wakehint") || product == "BTM" || product == "Headset" {
                    continue
                }

                let addr = (props["DeviceAddress"] as? String) ?? ""
                let vid = (props["VendorID"] as? NSNumber)?.intValue ?? 0
                let pid = (props["ProductID"] as? NSNumber)?.intValue ?? 0
                let key = !addr.isEmpty ? addr.lowercased() : "\(product.lowercased())-\(vid)-\(pid)"

                let validPercent: Int? = battery.flatMap { (0...100).contains($0) ? $0 : nil }
                if let existing = live[key] {
                    if existing.batteryPercent == nil && validPercent != nil {
                        live[key] = PeripheralBatteryItem(
                            id: key,
                            name: product,
                            transport: transport.isEmpty ? "HID" : transport,
                            batteryPercent: validPercent,
                            isConnected: true,
                            reportChangedAt: nil,
                            lastSeenAt: now
                        )
                    }
                } else {
                    live[key] = PeripheralBatteryItem(
                        id: key,
                        name: product,
                        transport: transport.isEmpty ? "HID" : transport,
                        batteryPercent: validPercent,
                        isConnected: true,
                        reportChangedAt: nil,
                        lastSeenAt: now
                    )
                }
            }
        }

        let devices = Array(live.values)
        return batteryCache?.merge(liveDevices: devices, now: now) ?? devices
    }

    // MARK: - Built-In Honest Power (Single-Snapshot AppleSmartBattery)

    private func readBuiltInPower() -> BuiltInPowerReading {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"), &iterator) == KERN_SUCCESS else {
            return .unavailableOnDesktop
        }
        defer { IOObjectRelease(iterator) }
        let service = IOIteratorNext(iterator)
        guard service != 0 else { return .unavailableOnDesktop }
        defer { IOObjectRelease(service) }

        guard let props = readProperties(of: service) else { return .unavailable }
        return Self.batteryReading(props)
    }

    static func batteryReading(_ props: [String: Any]) -> BuiltInPowerReading {
        let voltageMV = (props["Voltage"] as? NSNumber)?.intValue ?? 0
        guard voltageMV > 0 else {
            // Desktop Macs (Mac mini / Studio / Mac Pro) expose AppleSmartBattery stub with Voltage == 0.
            return .unavailableOnDesktop
        }

        let amperageMA = (props["InstantAmperage"] as? NSNumber)?.int64Value
            ?? (props["Amperage"] as? NSNumber)?.int64Value
        let adapterDetails = props["AdapterDetails"] as? [String: Any]
        let adapterWatts = (adapterDetails?["Watts"] as? NSNumber)?.intValue

        guard let amperageMA else { return .unavailable }
        // NSNumber.int64Value already reinterprets unsigned 64-bit two's complement.
        let current = UInt32(exactly: amperageMA).map { Int64(Int32(bitPattern: $0)) } ?? amperageMA
        let signedWatts = Double(voltageMV) * Double(current) / 1_000_000.0
        guard abs(signedWatts) <= 500 else { return .unavailable }
        let isCharging = signedWatts > BuiltInPowerReading.idleThreshold
        return .batteryFlow(
            watts: abs(signedWatts),
            isCharging: isCharging,
            adapterWatts: (adapterWatts ?? 0) > 0 ? adapterWatts : nil
        )
    }

    // MARK: - IOKit Helpers

    private func readProperties(of entry: io_registry_entry_t) -> [String: Any]? {
        autoreleasepool {
            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return nil }
            return props?.takeRetainedValue() as? [String: Any]
        }
    }

    private func className(of entry: io_registry_entry_t) -> String {
        var buf = [CChar](repeating: 0, count: 128)
        IOObjectGetClass(entry, &buf)
        return String(cString: buf)
    }
}
