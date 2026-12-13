import Darwin
import Foundation

/// Kernel lifetime page counters. Subtract as integers before converting pages to bytes.
public struct SwapPageCounters: Sendable {
    let swapins: UInt64
    let swapouts: UInt64

    public static func read() -> Self? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        guard let stats = SystemSampler.vmStatistics(hostPort: host) else { return nil }
        return Self(swapins: stats.swapins, swapouts: stats.swapouts)
    }

    public func delta(since before: Self, pageSize: UInt64 = UInt64(vm_page_size)) -> (inBytes: UInt64, outBytes: UInt64)? {
        guard pageSize > 0, swapins >= before.swapins, swapouts >= before.swapouts else { return nil }
        let input = (swapins - before.swapins).multipliedReportingOverflow(by: pageSize)
        let output = (swapouts - before.swapouts).multipliedReportingOverflow(by: pageSize)
        guard !input.overflow, !output.overflow else { return nil }
        return (input.partialValue, output.partialValue)
    }
}

struct SwapActivityTracker {
    private var previous: SwapPageCounters?
    private var rateStart: TimeInterval?
    private var input: UInt64 = 0
    private var output: UInt64 = 0

    mutating func update(_ memory: inout MemorySnapshot, counters: SwapPageCounters?,
                         timestamp: TimeInterval, pageSize: UInt64) {
        defer {
            // A missed sample invalidates the rate, but the next counter still spans the gap.
            if let counters { previous = counters }
            rateStart = counters == nil ? nil : timestamp
            memory.swapInBytes = input
            memory.swapOutBytes = output
        }
        memory.hasSwapRate = false
        memory.swapInBytesPerSecond = 0
        memory.swapOutBytesPerSecond = 0
        guard let previous, let counters,
              let bytes = counters.delta(since: previous, pageSize: pageSize),
              input <= .max - bytes.inBytes, output <= .max - bytes.outBytes else { return }
        input += bytes.inBytes
        output += bytes.outBytes
        // A sleep or long sampler pause is not a live activity interval.
        guard let rateStart, timestamp > rateStart, timestamp - rateStart <= 5 else { return }
        let seconds = timestamp - rateStart
        memory.swapInBytesPerSecond = Double(bytes.inBytes) / seconds
        memory.swapOutBytesPerSecond = Double(bytes.outBytes) / seconds
        memory.hasSwapRate = true
    }
}
