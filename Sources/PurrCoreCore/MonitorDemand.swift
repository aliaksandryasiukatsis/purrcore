/// A selected section is not necessarily visible (e.g. a minimized Dashboard).
package enum DashboardSection: String, CaseIterable, Identifiable, Sendable {
    case overview, hardware, services, cpu, memory, network, disk, usage, tasks

    package var id: String { rawValue }
}

package struct MonitorDemand {
    package enum Read: CaseIterable, Hashable {
        case usage, charts, historicalCPU, historicalMemory, taskMarkers, databaseSize
    }

    package var popover = false
    package var settings = false
    package var dashboardVisible = false
    package var section: DashboardSection? {
        didSet { if section != oldValue { historical = false } }
    }
    package var historical = false

    package init() {}

    package var hardwareVisible: Bool { dashboardVisible && section == .hardware }

    package var reads: Set<Read> {
        var result: Set<Read> = []
        if popover { result.insert(.usage) }
        if settings { result.insert(.databaseSize) }
        guard dashboardVisible, let section else { return result }
        switch section {
        case .overview: result.formUnion([.usage, .charts])
        case .usage: result.insert(.usage)
        case .tasks: result.formUnion([.charts, .taskMarkers])
        case .cpu, .memory:
            result.insert(.charts)
            if historical { result.insert(section == .cpu ? .historicalCPU : .historicalMemory) }
        case .disk, .network: result.insert(.charts)
        case .hardware, .services: break
        }
        return result
    }
}

/// Independent reads may outlive a view, range or even a complete presentation.
/// A new request for one consumer never supersedes another consumer's result.
package struct HistoryRequests {
    package typealias Read = MonitorDemand.Read
    package private(set) var active: Set<Read> = []
    private var generation: [Read: UInt64] = [:]
    private var errors: [Read: String] = [:]

    package init() {}

    package mutating func update(_ next: Set<Read>, refresh: Set<Read> = []) -> Set<Read> {
        let changed = next.symmetricDifference(active).union(next.intersection(refresh))
        for read in changed { generation[read, default: 0] &+= 1 }
        for read in active.subtracting(next) { errors[read] = nil }
        active = next
        return changed
    }

    package subscript(errorFor read: Read) -> String? {
        get { errors[read] }
        set { if active.contains(read) { errors[read] = newValue } }
    }

    package func revision(_ read: Read) -> UInt64? {
        active.contains(read) ? generation[read] : nil
    }
}

/// Repeated appearances share one probe. A hot-plug invalidates in-flight data;
/// an explicit refresh queues one follow-up without discarding valid results.
package struct SSDRefreshGate {
    private var running = false
    private var pending = false
    private var invalidated = false
    package init() {}

    package mutating func invalidate() { invalidated = true }

    package mutating func start(stale: Bool, manual: Bool) -> Bool {
        guard !running else {
            if manual { pending = true }
            return false
        }
        guard stale || manual || invalidated else { return false }
        running = true
        invalidated = false
        pending = false
        return true
    }

    package mutating func finish() -> (publish: Bool, refresh: Bool) {
        running = false
        let publish = !invalidated
        invalidated = invalidated || pending
        return (publish, invalidated)
    }
}

package struct ProcessSamplingSchedule {
    package let includeProcesses: Bool
    package let baselineOnly: Bool

    package init(tick: Int, interval: Int, needsLeaders: Bool, forced: Bool) {
        let cadence = min(max(interval, 5), 15)
        includeProcesses = tick <= 1 || forced || (needsLeaders && tick.isMultiple(of: cadence))
        baselineOnly = tick == 0 && !needsLeaders && !forced
    }
}

package enum HardwareFocusArea: Equatable, Sendable {
    case displays
    case display(String)
    case ports
    case peripherals
    case power
}

package enum HardwareSelection: Equatable {
    case display(String)
    case port(String)

    package static func initial(in hardware: HardwareSnapshot, consuming pending: inout HardwareFocusArea?) -> Self? {
        guard let selection = initial(in: hardware, focus: pending) else { return nil }
        pending = nil
        return selection
    }

    package static func initial(in hardware: HardwareSnapshot, focus: HardwareFocusArea?) -> Self? {
        guard hardware.capturedAt != .distantPast else { return nil }
        if case let .display(id) = focus, hardware.displays.contains(where: { $0.id == id }) {
            return .display(id)
        }
        let connected = hardware.ports.first(where: { $0.isConnected }) ?? hardware.ports.first
        if focus == .ports,
           let port = hardware.ports.first(where: { $0.portKind == .usbC && $0.isConnected }) ?? connected {
            return .port(port.id)
        }
        if let external = hardware.displays.first(where: { !$0.isBuiltIn }) {
            if let id = external.matchedPortID, hardware.ports.contains(where: { $0.id == id }) {
                return .port(id)
            }
            return .display(external.id)
        }
        if let connected { return .port(connected.id) }
        return hardware.displays.first.map { .display($0.id) }
    }

    package func isPresent(in hardware: HardwareSnapshot) -> Bool {
        switch self {
        case let .display(id): hardware.displays.contains { $0.id == id }
        case let .port(id): hardware.ports.contains { $0.id == id }
        }
    }
}
