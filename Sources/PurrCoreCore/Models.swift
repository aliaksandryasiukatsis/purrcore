import Foundation

public enum ProcessCategory: String, Codable, CaseIterable, Sendable {
    case browser
    case ai
    case development
    case communication
    case media
    case system
    case other

    public var localizedName: String {
        switch self {
        case .browser: "Браузеры"
        case .ai: "AI‑инструменты"
        case .development: "Разработка"
        case .communication: "Общение"
        case .media: "Медиа"
        case .system: "macOS"
        case .other: "Другое"
        }
    }
}

public enum MemoryPressureLevel: String, Codable, Sendable {
    case normal
    case warning
    case critical

    public var severity: Int {
        switch self {
        case .normal: 0
        case .warning: 1
        case .critical: 2
        }
    }

    public static func fromSeverity(_ value: Int) -> MemoryPressureLevel {
        if value >= 2 { return .critical }
        if value == 1 { return .warning }
        return .normal
    }
}

public enum ThermalLevel: String, Codable, Sendable {
    case nominal
    case fair
    case serious
    case critical
    case unknown
}

public enum ProcessHistorySort: String, Codable, Sendable {
    case cpu
    case memory
}

public enum CoreClusterKind: String, Codable, Equatable, Sendable {
    case efficiency
    case performance
    case standard
}

public struct MemorySnapshot: Codable, Equatable, Sendable {
    public let totalBytes: UInt64
    public let usedBytes: UInt64
    public let appBytes: UInt64
    public let wiredBytes: UInt64
    public let compressedBytes: UInt64
    public let cachedBytes: UInt64
    public let swapUsedBytes: UInt64
    public let pressure: MemoryPressureLevel
    public internal(set) var swapInBytesPerSecond: Double
    public internal(set) var swapOutBytesPerSecond: Double
    /// Cumulative traffic across observed intervals since this sampler started, not allocated swap.
    public internal(set) var swapInBytes: UInt64
    public internal(set) var swapOutBytes: UInt64
    public internal(set) var hasSwapRate: Bool

    public init(
        totalBytes: UInt64,
        usedBytes: UInt64,
        appBytes: UInt64,
        wiredBytes: UInt64,
        compressedBytes: UInt64,
        cachedBytes: UInt64,
        swapUsedBytes: UInt64,
        pressure: MemoryPressureLevel,
        swapInBytesPerSecond: Double = 0,
        swapOutBytesPerSecond: Double = 0,
        swapInBytes: UInt64 = 0,
        swapOutBytes: UInt64 = 0,
        hasSwapRate: Bool = false
    ) {
        self.totalBytes = totalBytes
        self.usedBytes = usedBytes
        self.appBytes = appBytes
        self.wiredBytes = wiredBytes
        self.compressedBytes = compressedBytes
        self.cachedBytes = cachedBytes
        self.swapUsedBytes = swapUsedBytes
        self.pressure = pressure
        self.swapInBytesPerSecond = swapInBytesPerSecond
        self.swapOutBytesPerSecond = swapOutBytesPerSecond
        self.swapInBytes = swapInBytes
        self.swapOutBytes = swapOutBytes
        self.hasSwapRate = hasSwapRate
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            totalBytes: try values.decode(UInt64.self, forKey: .totalBytes),
            usedBytes: try values.decode(UInt64.self, forKey: .usedBytes),
            appBytes: try values.decode(UInt64.self, forKey: .appBytes),
            wiredBytes: try values.decode(UInt64.self, forKey: .wiredBytes),
            compressedBytes: try values.decode(UInt64.self, forKey: .compressedBytes),
            cachedBytes: try values.decode(UInt64.self, forKey: .cachedBytes),
            swapUsedBytes: try values.decode(UInt64.self, forKey: .swapUsedBytes),
            pressure: try values.decode(MemoryPressureLevel.self, forKey: .pressure),
            swapInBytesPerSecond: try values.decodeIfPresent(Double.self, forKey: .swapInBytesPerSecond) ?? 0,
            swapOutBytesPerSecond: try values.decodeIfPresent(Double.self, forKey: .swapOutBytesPerSecond) ?? 0,
            swapInBytes: try values.decodeIfPresent(UInt64.self, forKey: .swapInBytes) ?? 0,
            swapOutBytes: try values.decodeIfPresent(UInt64.self, forKey: .swapOutBytes) ?? 0,
            hasSwapRate: try values.decodeIfPresent(Bool.self, forKey: .hasSwapRate) ?? false
        )
    }

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(usedBytes) / Double(totalBytes), 0), 1)
    }
}

public struct ThroughputSnapshot: Codable, Equatable, Sendable {
    public let downloadBytesPerSecond: Double
    public let uploadBytesPerSecond: Double

    public init(downloadBytesPerSecond: Double, uploadBytesPerSecond: Double) {
        self.downloadBytesPerSecond = max(downloadBytesPerSecond, 0)
        self.uploadBytesPerSecond = max(uploadBytesPerSecond, 0)
    }

    public static let zero = ThroughputSnapshot(downloadBytesPerSecond: 0, uploadBytesPerSecond: 0)
}

public struct ProcessGroupSample: Identifiable, Codable, Equatable, Sendable {
    public var id: String { groupKey }

    public let groupKey: String
    public let displayName: String
    public let explanation: String
    public let category: ProcessCategory
    public let cpuPercent: Double
    /// Historical UI ranking value: footprint when complete, otherwise the group's RSS.
    /// Pre-0.9 database rows have no reliable provenance; never export this as RSS.
    public let residentBytes: UInt64
    public let residentRSSBytes: UInt64?
    public let physicalFootprintBytes: UInt64?
    public let processCount: Int
    public let representativePID: Int32?
    public let representativeStartSeconds: UInt64?
    public let representativeStartMicroseconds: UInt64?
    public let bundlePath: String?
    public let canTerminate: Bool

    public init(
        groupKey: String,
        displayName: String,
        explanation: String,
        category: ProcessCategory,
        cpuPercent: Double,
        residentBytes: UInt64,
        processCount: Int,
        residentRSSBytes: UInt64? = nil,
        physicalFootprintBytes: UInt64? = nil,
        representativePID: Int32? = nil,
        representativeStartSeconds: UInt64? = nil,
        representativeStartMicroseconds: UInt64? = nil,
        bundlePath: String? = nil,
        canTerminate: Bool = false
    ) {
        self.groupKey = groupKey
        self.displayName = displayName
        self.explanation = explanation
        self.category = category
        self.cpuPercent = max(cpuPercent, 0)
        self.residentBytes = residentBytes
        self.residentRSSBytes = residentRSSBytes
        self.physicalFootprintBytes = physicalFootprintBytes
        self.processCount = max(processCount, 1)
        self.representativePID = representativePID
        self.representativeStartSeconds = representativeStartSeconds
        self.representativeStartMicroseconds = representativeStartMicroseconds
        self.bundlePath = bundlePath
        self.canTerminate = canTerminate
    }

    public func equivalentCores(totalCores: Int) -> Double {
        cpuPercent / 100.0 * Double(max(totalCores, 1))
    }
}

/// A failed read must never be rendered as a real zero.
public struct MetricAvailability: Codable, Equatable, Sendable {
    public var cpu: Bool
    public var memory: Bool
    public var network: Bool
    public var disk: Bool
    // Old snapshots only recorded one memory flag. The swap sysctl can fail independently.
    public var swap: Bool

    public init(cpu: Bool = true, memory: Bool = true, network: Bool = true, disk: Bool = true, swap: Bool? = nil) {
        self.cpu = cpu
        self.memory = memory
        self.network = network
        self.disk = disk
        self.swap = swap ?? memory
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(cpu: c.decode(Bool.self, forKey: .cpu), memory: c.decode(Bool.self, forKey: .memory),
                      network: c.decode(Bool.self, forKey: .network), disk: c.decode(Bool.self, forKey: .disk),
                      swap: c.decodeIfPresent(Bool.self, forKey: .swap))
    }
}

public struct SystemSnapshot: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let cpuPercent: Double
    /// Logical processors used for load normalization.
    public let coreCount: Int
    public let physicalCoreCount: Int?
    public var hasMultipleThreadsPerCore: Bool {
        guard let physicalCoreCount else { return false }
        return physicalCoreCount > 0 && physicalCoreCount < coreCount
    }
    public let perCoreCPU: [Double]
    public let coreClusters: [CoreClusterKind]
    public let gpuPercent: Double?
    public let memory: MemorySnapshot
    public let network: ThroughputSnapshot
    public let disk: ThroughputSnapshot
    public let thermalState: ThermalLevel
    public let processes: [ProcessGroupSample]
    public let availability: MetricAvailability

    public init(
        timestamp: Date,
        cpuPercent: Double,
        coreCount: Int = max(ProcessInfo.processInfo.activeProcessorCount, 1),
        physicalCoreCount: Int? = nil,
        perCoreCPU: [Double] = [],
        coreClusters: [CoreClusterKind] = [],
        gpuPercent: Double? = nil,
        memory: MemorySnapshot,
        network: ThroughputSnapshot,
        disk: ThroughputSnapshot,
        thermalState: ThermalLevel,
        processes: [ProcessGroupSample],
        availability: MetricAvailability = MetricAvailability()
    ) {
        self.timestamp = timestamp
        self.cpuPercent = min(max(cpuPercent, 0), 100)
        self.coreCount = max(coreCount, max(perCoreCPU.count, 1))
        self.physicalCoreCount = physicalCoreCount
        self.perCoreCPU = perCoreCPU.map { min(max($0, 0), 100) }
        self.coreClusters = coreClusters
        self.gpuPercent = gpuPercent.map { min(max($0, 0), 100) }
        self.memory = memory
        self.network = network
        self.disk = disk
        self.thermalState = thermalState
        self.processes = processes
        self.availability = availability
    }

    public var hasHeterogeneousCores: Bool {
        coreClusters.count == perCoreCPU.count
            && coreClusters.contains(.efficiency)
            && coreClusters.contains(.performance)
    }

    public var efficiencyCoreLoads: [Double] {
        guard hasHeterogeneousCores else { return [] }
        return zip(coreClusters, perCoreCPU).compactMap { $0 == .efficiency ? $1 : nil }
    }

    public var performanceCoreLoads: [Double] {
        guard hasHeterogeneousCores else { return [] }
        return zip(coreClusters, perCoreCPU).compactMap { $0 == .performance ? $1 : nil }
    }

    public func busyCoreCount(threshold: Double = 35) -> Int {
        if !perCoreCPU.isEmpty {
            return perCoreCPU.filter { $0 >= threshold }.count
        }
        return Int((cpuPercent / 100.0 * Double(coreCount)).rounded())
    }

    public static let empty = SystemSnapshot(
        timestamp: .now,
        cpuPercent: 0,
        coreCount: max(ProcessInfo.processInfo.activeProcessorCount, 1),
        perCoreCPU: [],
        coreClusters: [],
        gpuPercent: nil,
        memory: MemorySnapshot(
            totalBytes: ProcessInfo.processInfo.physicalMemory,
            usedBytes: 0,
            appBytes: 0,
            wiredBytes: 0,
            compressedBytes: 0,
            cachedBytes: 0,
            swapUsedBytes: 0,
            pressure: .normal
        ),
        network: .zero,
        disk: .zero,
        thermalState: .unknown,
        processes: [],
        availability: .init(cpu: false, memory: false, network: false, disk: false)
    )
}

public struct HistoryPoint: Identifiable, Codable, Equatable, Sendable {
    public var id: TimeInterval { timestamp.timeIntervalSince1970 }

    public let timestamp: Date
    public let cpuPercent: Double
    public let gpuPercent: Double?
    public let memoryUsedBytes: UInt64
    public let swapUsedBytes: UInt64
    public let memoryPressure: MemoryPressureLevel
    public let networkDownloadBytesPerSecond: Double
    public let networkUploadBytesPerSecond: Double
    public let diskReadBytesPerSecond: Double
    public let diskWriteBytesPerSecond: Double
    public let availability: MetricAvailability

    public init(
        timestamp: Date,
        cpuPercent: Double,
        gpuPercent: Double? = nil,
        memoryUsedBytes: UInt64,
        swapUsedBytes: UInt64 = 0,
        memoryPressure: MemoryPressureLevel = .normal,
        networkDownloadBytesPerSecond: Double,
        networkUploadBytesPerSecond: Double,
        diskReadBytesPerSecond: Double,
        diskWriteBytesPerSecond: Double,
        availability: MetricAvailability = .init()
    ) {
        self.timestamp = timestamp
        self.cpuPercent = cpuPercent
        self.gpuPercent = gpuPercent.map { min(max($0, 0), 100) }
        self.memoryUsedBytes = memoryUsedBytes
        self.swapUsedBytes = swapUsedBytes
        self.memoryPressure = memoryPressure
        self.networkDownloadBytesPerSecond = networkDownloadBytesPerSecond
        self.networkUploadBytesPerSecond = networkUploadBytesPerSecond
        self.diskReadBytesPerSecond = diskReadBytesPerSecond
        self.diskWriteBytesPerSecond = diskWriteBytesPerSecond
        self.availability = availability
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            timestamp: c.decode(Date.self, forKey: .timestamp),
            cpuPercent: c.decode(Double.self, forKey: .cpuPercent),
            gpuPercent: c.decodeIfPresent(Double.self, forKey: .gpuPercent),
            memoryUsedBytes: c.decode(UInt64.self, forKey: .memoryUsedBytes),
            swapUsedBytes: c.decode(UInt64.self, forKey: .swapUsedBytes),
            memoryPressure: c.decode(MemoryPressureLevel.self, forKey: .memoryPressure),
            networkDownloadBytesPerSecond: c.decode(Double.self, forKey: .networkDownloadBytesPerSecond),
            networkUploadBytesPerSecond: c.decode(Double.self, forKey: .networkUploadBytesPerSecond),
            diskReadBytesPerSecond: c.decode(Double.self, forKey: .diskReadBytesPerSecond),
            diskWriteBytesPerSecond: c.decode(Double.self, forKey: .diskWriteBytesPerSecond),
            availability: c.decodeIfPresent(MetricAvailability.self, forKey: .availability) ?? .init()
        )
    }

    public init(snapshot: SystemSnapshot) {
        self.init(
            timestamp: snapshot.timestamp,
            cpuPercent: snapshot.cpuPercent,
            gpuPercent: snapshot.gpuPercent,
            memoryUsedBytes: snapshot.memory.usedBytes,
            swapUsedBytes: snapshot.memory.swapUsedBytes,
            memoryPressure: snapshot.memory.pressure,
            networkDownloadBytesPerSecond: snapshot.network.downloadBytesPerSecond,
            networkUploadBytesPerSecond: snapshot.network.uploadBytesPerSecond,
            diskReadBytesPerSecond: snapshot.disk.downloadBytesPerSecond,
            diskWriteBytesPerSecond: snapshot.disk.uploadBytesPerSecond,
            availability: snapshot.availability
        )
    }

    /// Merges stored and live readings, preferring live values at overlapping periods,
    /// then time-buckets interior readings into a bounded, uniformly distributed series.
    public static func mergedAndDownsampled(
        stored: [HistoryPoint],
        live: [HistoryPoint],
        since: Date,
        until: Date,
        maximumCount: Int
    ) -> [HistoryPoint] {
        guard until >= since else { return [] }

        let limit = max(maximumCount, 1)
        let firstLiveTimestamp = live.map(\.timestamp).filter { $0 >= since && $0 <= until }.min()
        var pointsByTimestamp: [TimeInterval: HistoryPoint] = [:]
        pointsByTimestamp.reserveCapacity(stored.count + live.count)
        for point in stored where point.timestamp >= since && point.timestamp <= until
            && (firstLiveTimestamp.map { point.timestamp < $0 } ?? true) {
            pointsByTimestamp[point.timestamp.timeIntervalSince1970] = point
        }
        for point in live where point.timestamp >= since && point.timestamp <= until {
            pointsByTimestamp[point.timestamp.timeIntervalSince1970] = point
        }

        let points = pointsByTimestamp.keys.sorted().compactMap { pointsByTimestamp[$0] }
        guard points.count > limit else { return points }
        guard limit > 1 else { return [points[points.count - 1]] }

        let first = points[0]
        let last = points[points.count - 1]
        let bucketCount = limit - 2
        var result = [first]
        result.reserveCapacity(limit)

        if bucketCount > 0 {
            let firstTime = first.timestamp.timeIntervalSince1970
            let lastTime = last.timestamp.timeIntervalSince1970
            let totalSpan = lastTime - firstTime

            if totalSpan > 0 {
                var buckets: [[HistoryPoint]] = Array(repeating: [], count: bucketCount)
                let bucketSpan = totalSpan / Double(bucketCount)
                for index in 1..<(points.count - 1) {
                    let point = points[index]
                    let rawBucket = Int((point.timestamp.timeIntervalSince1970 - firstTime) / bucketSpan)
                    let bucket = min(max(rawBucket, 0), bucketCount - 1)
                    buckets[bucket].append(point)
                }
                for readings in buckets where !readings.isEmpty {
                    result.append(averagePoint(readings))
                }
            } else {
                let interiorCount = points.count - 2
                for bucket in 0..<bucketCount {
                    let start = 1 + bucket * interiorCount / bucketCount
                    let end = 1 + (bucket + 1) * interiorCount / bucketCount
                    if start < end {
                        result.append(averagePoint(Array(points[start..<end])))
                    }
                }
            }
        }

        result.append(last)
        return result
    }

    private static func averagePoint(_ readings: [HistoryPoint]) -> HistoryPoint {
        if readings.count == 1 { return readings[0] }
        func average(_ points: [HistoryPoint], _ value: (HistoryPoint) -> Double) -> Double {
            guard !points.isEmpty else { return 0 }
            return points.reduce(0) { $0 + value($1) } / Double(points.count)
        }
        let complete = readings.allSatisfy { $0.availability == MetricAvailability() }
        let cpu = complete ? readings : readings.filter(\.availability.cpu)
        let memory = complete ? readings : readings.filter(\.availability.memory)
        let swap = complete ? readings : readings.filter(\.availability.swap)
        let network = complete ? readings : readings.filter(\.availability.network)
        let disk = complete ? readings : readings.filter(\.availability.disk)
        let maxSeverity = memory.map(\.memoryPressure.severity).max() ?? 0
        let gpuReadings = readings.compactMap(\.gpuPercent)
        let averageGPU = gpuReadings.isEmpty ? nil : (gpuReadings.reduce(0, +) / Double(gpuReadings.count))
        return HistoryPoint(
            timestamp: Date(timeIntervalSince1970: average(readings) { $0.timestamp.timeIntervalSince1970 }),
            cpuPercent: average(cpu, \.cpuPercent),
            gpuPercent: averageGPU,
            memoryUsedBytes: UInt64(max(average(memory) { Double($0.memoryUsedBytes) }, 0)),
            swapUsedBytes: UInt64(max(average(swap) { Double($0.swapUsedBytes) }, 0)),
            memoryPressure: .fromSeverity(maxSeverity),
            networkDownloadBytesPerSecond: average(network, \.networkDownloadBytesPerSecond),
            networkUploadBytesPerSecond: average(network, \.networkUploadBytesPerSecond),
            diskReadBytesPerSecond: average(disk, \.diskReadBytesPerSecond),
            diskWriteBytesPerSecond: average(disk, \.diskWriteBytesPerSecond),
            availability: .init(cpu: !cpu.isEmpty, memory: !memory.isEmpty, network: !network.isEmpty,
                                disk: !disk.isEmpty, swap: !swap.isEmpty)
        )
    }
}

public enum TaskEventKind: String, Codable, Sendable {
    case begin
    case end
}

public struct TaskMarker: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let source: String
    public let taskID: String
    public let label: String
    public let kind: TaskEventKind
    public let timestamp: Date

    public init(id: String, source: String, taskID: String, label: String, kind: TaskEventKind, timestamp: Date) {
        self.id = id
        self.source = source
        self.taskID = taskID
        self.label = label
        self.kind = kind
        self.timestamp = timestamp
    }
}

public struct ProcessDescriptor: Equatable, Sendable {
    public let groupKey: String
    public let displayName: String
    public let explanation: String
    public let category: ProcessCategory
    public let explanationPriority: Int

    public init(
        groupKey: String,
        displayName: String,
        explanation: String,
        category: ProcessCategory,
        explanationPriority: Int = 0
    ) {
        self.groupKey = groupKey
        self.displayName = displayName
        self.explanation = explanation
        self.category = category
        self.explanationPriority = explanationPriority
    }
}
