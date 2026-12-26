import Foundation
import IOKit.pwr_mgt
import notify

public enum CPUPowerLimitInspector {
    public static func read() -> Int? {
        var status: Unmanaged<CFDictionary>?
        guard IOPMCopyCPUPowerStatus(&status) == kIOReturnSuccess, let status else { return nil }
        return limit(in: status.takeRetainedValue() as NSDictionary)
    }

    /// Yields the current CPU power limit immediately, then refreshes only when macOS
    /// posts `kIOPMCPUPowerNotificationKey` (zero polling).
    public static func updates() -> AsyncStream<Int?> {
        AsyncStream { continuation in
            continuation.yield(read())
            var token: Int32 = NOTIFY_TOKEN_INVALID
            let queue = DispatchQueue(label: "io.github.purrcore.cpu-power-limit", qos: .utility)
            let status = notify_register_dispatch(kIOPMCPUPowerNotificationKey, &token, queue) { _ in
                continuation.yield(read())
            }
            let registeredToken = (status == NOTIFY_STATUS_OK) ? token : NOTIFY_TOKEN_INVALID
            continuation.onTermination = { _ in
                if registeredToken != NOTIFY_TOKEN_INVALID {
                    notify_cancel(registeredToken)
                }
            }
        }
    }

    static func limit(in status: NSDictionary) -> Int? {
        [kIOPMCPUPowerLimitProcessorSpeedKey, kIOPMCPUPowerLimitSchedulerTimeKey]
            .compactMap { status[$0] as? Int }
            .filter { (0..<100).contains($0) }
            .min()
    }
}
