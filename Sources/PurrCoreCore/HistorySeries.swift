import Foundation

/// Project the bounded, merged history once, not on every unrelated UI publication.
package struct HistorySeries {
    package enum Metric: String, CaseIterable {
        case cpu = "Загрузка процессора"
        case gpu = "Загрузка GPU"
        case memory = "Занято памяти"
        case swap = "Занято в Swap"
        case network = "Сеть: приём и передача"
        case disk = "Диск: чтение и запись"

        package enum Unit { case percent, bytes, rate }
        package var unit: Unit {
            switch self {
            case .cpu, .gpu: .percent
            case .memory, .swap: .bytes
            case .network, .disk: .rate
            }
        }
    }

    package struct Point: Identifiable, Equatable {
        package let timestamp: Date
        package let value: Double
        package let segment: Int
        package var id: Date { timestamp }
    }

    package struct Trace: Equatable {
        package let metric: Metric
        package private(set) var points: [Point] = []
        private var nextSegment = 0

        fileprivate init(_ metric: Metric) { self.metric = metric }

        fileprivate mutating func append(_ value: Double?, at time: Date, gap: Bool) {
            if gap || value == nil { nextSegment = points.count }
            guard let value else { return }
            points.append(Point(timestamp: time, value: value, segment: nextSegment))
        }

        /// A one-point segment has no line or area of its own.
        package var isolatedPoints: [Point] {
            points.indices.compactMap { i in
                let point = points[i]
                if i > 0 && points[i - 1].segment == point.segment { return nil }
                if i + 1 < points.count && points[i + 1].segment == point.segment { return nil }
                return point
            }
        }
    }

    package private(set) var cpu = Trace(.cpu)
    package private(set) var gpu = Trace(.gpu)
    package private(set) var memory = Trace(.memory)
    package private(set) var swap = Trace(.swap)
    package private(set) var network = Trace(.network)
    package private(set) var disk = Trace(.disk)

    package init(_ history: [HistoryPoint] = [], bucketWidth: TimeInterval = 1) {
        // SQLite omits wholly empty buckets. Allow normal 15-tick persistence
        // jitter as well as the wider buckets used for day and week charts.
        let maximumSpacing = max(16, bucketWidth) * 1.5
        var previous: Date?
        for sample in history {
            let time = sample.timestamp
            let gap = previous.map { time.timeIntervalSince($0) > maximumSpacing } ?? false
            previous = time
            let valid = sample.availability
            cpu.append(valid.cpu ? sample.cpuPercent : nil, at: time, gap: gap)
            gpu.append(sample.gpuPercent, at: time, gap: gap)
            memory.append(valid.memory ? Double(sample.memoryUsedBytes) : nil, at: time, gap: gap)
            swap.append(valid.swap ? Double(sample.swapUsedBytes) : nil, at: time, gap: gap)
            network.append(valid.network ? sample.networkDownloadBytesPerSecond + sample.networkUploadBytesPerSecond : nil,
                           at: time, gap: gap)
            disk.append(valid.disk ? sample.diskReadBytesPerSecond + sample.diskWriteBytesPerSecond : nil, at: time, gap: gap)
        }
    }
}
