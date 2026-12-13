import CoreFoundation
import Foundation
import IOKit
import IOKit.pwr_mgt

public enum SleepAssertionKind: String, Codable, CaseIterable, Sendable {
    case preventsSystemSleep
    case preventsDisplaySleep
}

public struct SleepAssertionOwner: Equatable, Sendable {
    public let processID: Int32
    public let displayName: String
    public let kinds: Set<SleepAssertionKind>
}

enum PowerAssertionClassification {
    static func classify(_ assertionTypes: [String]) -> Set<SleepAssertionKind> {
        Set(assertionTypes.compactMap { type in
            switch type {
            case "PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion", "NetworkClientActive":
                .preventsSystemSleep
            case "PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion":
                .preventsDisplaySleep
            default:
                nil
            }
        })
    }
}

public enum PowerAssertionsInspector {
    /// These are current requests, not guarantees: macOS may ignore them on battery.
    /// Only the Time view calls this, on opening or manual refresh.
    public static func inspect() -> [SleepAssertionOwner]? {
        let observedAt = Date()
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
              let processes = result?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return nil }
        return owners(processes) { ProcessIdentity.displayName(pid: $0, uid: nil, observedAt: observedAt) }
    }

    static func owners(_ processes: [NSNumber: [[String: Any]]],
                       displayName: (Int32) -> String?) -> [SleepAssertionOwner] {
        processes.compactMap { number, assertions -> SleepAssertionOwner? in
            guard let pid = Int32(exactly: number), pid > 0 else { return nil }
            let kinds = PowerAssertionClassification.classify(assertions.compactMap { assertion in
                guard let level = assertion[kIOPMAssertionLevelKey as String] as? NSNumber,
                      level == NSNumber(value: kIOPMAssertionLevelOn) else { return nil }
                return assertion[kIOPMAssertionTypeKey as String] as? String
            })
            guard !kinds.isEmpty else { return nil }
            let name = displayName(pid) ?? "PID \(pid)"
            return SleepAssertionOwner(processID: pid, displayName: name, kinds: kinds)
        }.sorted { ($0.displayName, $0.processID) < ($1.displayName, $1.processID) }
    }
}
