import Darwin
import Foundation
import PurrCoreCore

private enum CLIError: Error, LocalizedError {
    case usage(String)

    var errorDescription: String? {
        switch self {
        case .usage(let message): message
        }
    }
}

private struct MarkerOptions {
    enum ReportFormat { case json, text }
    var source = "external"
    var taskID = ""
    var label = ""
    var reportOut: URL?
    var format: ReportFormat?
}

private struct LiveMemory: Encodable {
    var usedBytes: UInt64
    var totalBytes: UInt64
    var appBytes: UInt64
    var wiredBytes: UInt64
    var compressedBytes: UInt64
    var cachedBytes: UInt64
    var swapUsedBytes: UInt64
    var swapInBytesPerSecond, swapOutBytesPerSecond: Double?
    var pressure: String

    enum CodingKeys: String, CodingKey {
        case usedBytes = "used_bytes"
        case totalBytes = "total_bytes"
        case appBytes = "app_bytes"
        case wiredBytes = "wired_bytes"
        case compressedBytes = "compressed_bytes"
        case cachedBytes = "cached_bytes"
        case swapUsedBytes = "swap_used_bytes"
        case swapInBytesPerSecond = "swap_in_bytes_per_second"
        case swapOutBytesPerSecond = "swap_out_bytes_per_second"
        case pressure
    }
}

private struct LiveNetworkBps: Encodable {
    var download: Double
    var upload: Double
}

private struct LiveDiskBps: Encodable {
    var read: Double
    var write: Double
}

private struct LiveProcess: Encodable {
    var name: String
    var explanation: String
    var category: String
    var cpuPercent: Double
    var equivalentCores: Double
    var residentRSSBytes: UInt64?
    var physicalFootprintBytes: UInt64?
    var processCount: Int

    enum CodingKeys: String, CodingKey {
        case name
        case explanation
        case category
        case cpuPercent = "cpu_percent"
        case equivalentCores = "equivalent_cores"
        case residentRSSBytes = "resident_rss_bytes"
        case physicalFootprintBytes = "phys_footprint_bytes"
        case processCount = "process_count"
    }
}

private struct LiveReport: Encodable {
    var timestamp: Date
    var availability: MetricAvailability
    var cpuPercent: Double
    var gpuPercent: Double?
    var coreCount: Int
    var busyCores: Int
    var perCoreCPU: [Double]
    var efficiencyCoreCPU: [Double]
    var performanceCoreCPU: [Double]
    var memory: LiveMemory
    var networkBps: LiveNetworkBps
    var diskBps: LiveDiskBps
    var thermal: String
    var topProcesses: [LiveProcess]

    enum CodingKeys: String, CodingKey {
        case timestamp, availability
        case cpuPercent = "cpu_percent"
        case gpuPercent = "gpu_percent"
        case coreCount = "core_count"
        case busyCores = "busy_cores"
        case perCoreCPU = "per_core_cpu"
        case efficiencyCoreCPU = "efficiency_core_cpu"
        case performanceCoreCPU = "performance_core_cpu"
        case memory
        case networkBps = "network_bps"
        case diskBps = "disk_bps"
        case thermal
        case topProcesses = "top_processes"
    }
}

private struct TaskLoadReport: Encodable {
    let durationSeconds: Double
    let samples: Int
    let cpuPercent, memoryUsedBytes, swapUsedBytes, networkBps, diskBps: [String: Double?]
    let swapDeltaBytes: [String: UInt64?]?

    init(duration: TimeInterval, summary: TaskLoadSummary, swapDeltaBytes: [String: UInt64?]?) {
        // Optional dictionary values encode as explicit JSON null, not a fabricated zero.
        func stats(_ metric: TaskLoadSummary.Metric) -> [String: Double?] {
            ["avg": metric.avg, "max": metric.max]
        }
        durationSeconds = duration
        samples = summary.samples
        self.swapDeltaBytes = swapDeltaBytes
        cpuPercent = stats(summary.cpuPercent)
        memoryUsedBytes = stats(summary.memoryUsedBytes)
        swapUsedBytes = stats(summary.swapUsedBytes)
        networkBps = ["download_avg": summary.networkDownloadBps.avg, "download_max": summary.networkDownloadBps.max,
                      "upload_avg": summary.networkUploadBps.avg, "upload_max": summary.networkUploadBps.max]
        diskBps = ["read_avg": summary.diskReadBps.avg, "read_max": summary.diskReadBps.max,
                   "write_avg": summary.diskWriteBps.avg, "write_max": summary.diskWriteBps.max]
    }

    enum CodingKeys: String, CodingKey {
        case durationSeconds = "duration_seconds"
        case samples
        case cpuPercent = "cpu_percent"
        case memoryUsedBytes = "memory_used_bytes"
        case swapUsedBytes = "swap_used_bytes"
        case swapDeltaBytes = "swap_delta_bytes"
        case networkBps = "network_bps"
        case diskBps = "disk_bps"
    }
}

private struct SSDCLIReport: Encodable {
    var internalSSD: SSDHealthSnapshot?
    var internalError: String?
    var externalSSDs: [ExternalSSDHealthReport]
    var externalError: String?

    enum CodingKeys: String, CodingKey {
        case internalSSD = "internal"
        case internalError = "internal_error"
        case externalSSDs = "external"
        case externalError = "external_error"
    }
}

@main
struct PurrCoreCLI {
    static func main() async {
        do {
            let status = try await run(Array(CommandLine.arguments.dropFirst()))
            exit(status)
        } catch {
            FileHandle.standardError.write(Data("purrcorectl: \(error.localizedDescription)\n".utf8))
            printUsage()
            exit(2)
        }
    }

    private static func openStore() throws -> HistoryStore {
        try HistoryStore(url: RuntimePaths.historyDatabaseURL())
    }

    private static func run(_ arguments: [String]) async throws -> Int32 {
        guard let command = arguments.first else { throw CLIError.usage("не указана команда") }

        switch command {
        case "under-load":
            return await MacUnderLoad.run(Array(arguments.dropFirst()))

        case "live":
            let sampler = SystemSampler()
            _ = await sampler.sample(includeProcesses: true)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let snapshot = await sampler.sample(includeProcesses: true)
            try printJSON(Self.liveReport(from: snapshot))
            return 0

        case "services":
            let flags = Array(arguments.dropFirst())
            guard flags == ["--json"] || flags == ["--json", "--traffic"] || flags == ["--traffic", "--json"] else {
                throw CLIError.usage("ожидалось: services --json [--traffic]")
            }
            guard let snapshot = await NetworkServicesCollector.collect(includeTraffic: flags.contains("--traffic")) else {
                throw CancellationError()
            }
            try printInspection(servicesReport(snapshot))
            return 0

        case "hardware":
            guard arguments.dropFirst().elementsEqual(["--json"]) else {
                throw CLIError.usage("ожидалось: hardware --json")
            }
            try printInspection(hardwareReport(HardwareInspector(batteryCache: nil).sample()))
            return 0

        case "ssd":
            let reader = SSDHealthReader()
            var internalSSD: SSDHealthSnapshot?
            var internalError: String?
            do {
                internalSSD = try reader.read()
            } catch {
                internalError = error.localizedDescription
            }
            var externalSSDs: [ExternalSSDHealthReport] = []
            var externalError: String?
            do {
                externalSSDs = try reader.readExternalDisks()
            } catch {
                externalError = error.localizedDescription
            }
            try printJSON(SSDCLIReport(
                internalSSD: internalSSD,
                internalError: internalError,
                externalSSDs: externalSSDs,
                externalError: externalError
            ))
            return 0

        case "history":
            let store = try openStore()
            let (rangeSeconds, maxPoints) = try parseHistoryOptions(Array(arguments.dropFirst()))
            let now = Date()
            let since = now.addingTimeInterval(-rangeSeconds)
            let points = try await store.loadSystemHistory(since: since, until: now, maxPoints: maxPoints)
            try printJSON(points)
            return 0

        case "top":
            let store = try openStore()
            let (sortBy, rangeSeconds, limit) = try parseTopOptions(Array(arguments.dropFirst()))
            let now = Date()
            let since = now.addingTimeInterval(-rangeSeconds)
            let groups = try await store.loadTopProcessGroups(since: since, until: now, sortBy: sortBy, limit: limit)
            // Historical ranking bytes may be footprint or RSS; only named measurements
            // recorded separately since v0.9 can be exported as either of those.
            try printInspection(groups.map { group -> [String: Any] in
                ["groupKey": group.groupKey, "displayName": group.displayName, "explanation": group.explanation,
                 "category": group.category.rawValue, "cpuPercent": group.cpuPercent, "processCount": group.processCount,
                 "canTerminate": group.canTerminate, "memoryBytes": group.residentBytes,
                 "resident_rss_bytes": group.residentRSSBytes as Any,
                 "phys_footprint_bytes": group.physicalFootprintBytes as Any]
            })
            return 0

        case "usage":
            let store = try openStore()
            let now = Date()
            let calendar = Calendar.autoupdatingCurrent
            let since = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now))
                ?? now.addingTimeInterval(-6 * 86_400)
            let report = try await store.loadUsageReport(since: since, until: now, calendar: calendar)
            try printJSON(report)
            return 0

        case "task":
            guard arguments.count >= 2, let kind = TaskEventKind(rawValue: arguments[1]) else {
                throw CLIError.usage("ожидалось: task begin|end")
            }
            let options = try parseMarkerOptions(Array(arguments.dropFirst(2)))
            let store = try openStore()
            let event = marker(kind: kind, options: options)
            if kind == .end {
                let markers = try await store.loadTaskMarkers(since: event.timestamp.addingTimeInterval(-604_800),
                                                              until: event.timestamp)
                guard let begin = markers.last(where: { $0.taskID == event.taskID && $0.source == event.source }),
                      begin.kind == .begin else {
                    throw CLIError.usage("не найдено начало задачи")
                }
                try await store.addTaskMarker(event)
                try await writeTaskReport(store: store, begin: begin, end: event, to: .standardOutput)
            } else {
                try await store.addTaskMarker(event)
                print("\(kind.rawValue) \(options.taskID) \(options.label)")
            }
            return 0

        case "run":
            guard let separator = arguments.firstIndex(of: "--") else {
                throw CLIError.usage("для run нужен разделитель -- перед командой")
            }
            let options = try parseMarkerOptions(Array(arguments[1..<separator]), allowReportOut: true)
            let childArguments = Array(arguments[(separator + 1)...])
            guard let command = childArguments.first, !command.isEmpty else { throw CLIError.usage("после -- нет команды") }

            let store = try openStore()
            let begin = marker(kind: .begin, options: options)
            try await store.addTaskMarker(begin)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = childArguments
            process.standardInput = FileHandle.standardInput
            process.standardOutput = FileHandle.standardOutput
            process.standardError = FileHandle.standardError
            let before = SwapPageCounters.read()
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                try? await store.addTaskMarker(marker(kind: .end, options: options))
                throw error
            }
            let after = SwapPageCounters.read()
            let delta = before.flatMap { after?.delta(since: $0) }
            let end = marker(kind: .end, options: options)
            let status = process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
            do {
                try await store.addTaskMarker(end)
                let format = options.format ?? (isatty(STDERR_FILENO) == 1 ? .text : .json)
                try await writeTaskReport(store: store, begin: begin, end: end, to: .standardError, file: options.reportOut,
                                          format: format, swapDelta: ["in": delta?.inBytes, "out": delta?.outBytes])
            } catch {
                FileHandle.standardError.write(Data("purrcorectl: \(error.localizedDescription)\n".utf8))
                return status == 0 ? 2 : status
            }
            return status

        case "purge":
            let store = try openStore()
            try await store.purge(olderThan: Date().addingTimeInterval(-604_800))
            print("история старше 7 дней удалена")
            return 0

        case "status":
            let store = try openStore()
            let url = try RuntimePaths.historyDatabaseURL()
            let size = await store.databaseSizeBytes()
            print("database=\(url.path)")
            print("bytes=\(size)")
            return 0

        default:
            throw CLIError.usage("неизвестная команда: \(command)")
        }
    }

    private static func parseRange(_ raw: String) throws -> TimeInterval {
        switch raw.lowercased() {
        case "1h", "hour": return 3_600
        case "24h", "1d", "day": return 86_400
        case "7d", "week": return 604_800
        default:
            throw CLIError.usage("неподдерживаемый период: \(raw) (ожидалось 1h, 24h или 7d)")
        }
    }

    private static func parseHistoryOptions(_ arguments: [String]) throws -> (TimeInterval, Int) {
        var range: TimeInterval = 3_600
        var points = 240
        var index = 0
        while index < arguments.count {
            guard index + 1 < arguments.count else {
                throw CLIError.usage("для \(arguments[index]) не указано значение")
            }
            switch arguments[index] {
            case "--range":
                range = try parseRange(arguments[index + 1])
            case "--points":
                guard let parsed = Int(arguments[index + 1]), parsed > 0 else {
                    throw CLIError.usage("некорректное число точек: \(arguments[index + 1])")
                }
                points = min(parsed, 4_096)
            default:
                throw CLIError.usage("неизвестный параметр: \(arguments[index])")
            }
            index += 2
        }
        return (range, points)
    }

    private static func parseTopOptions(_ arguments: [String]) throws -> (ProcessHistorySort, TimeInterval, Int) {
        var sortBy: ProcessHistorySort = .cpu
        var range: TimeInterval = 3_600
        var limit = 10
        var index = 0
        while index < arguments.count {
            guard index + 1 < arguments.count else {
                throw CLIError.usage("для \(arguments[index]) не указано значение")
            }
            switch arguments[index] {
            case "--by":
                guard let parsed = ProcessHistorySort(rawValue: arguments[index + 1].lowercased()) else {
                    throw CLIError.usage("неподдерживаемая сортировка: \(arguments[index + 1]) (ожидалось cpu или memory)")
                }
                sortBy = parsed
            case "--range":
                range = try parseRange(arguments[index + 1])
            case "--limit":
                guard let parsed = Int(arguments[index + 1]), parsed > 0 else {
                    throw CLIError.usage("некорректный лимит: \(arguments[index + 1])")
                }
                limit = min(parsed, 100)
            default:
                throw CLIError.usage("неизвестный параметр: \(arguments[index])")
            }
            index += 2
        }
        return (sortBy, range, limit)
    }

    private static func parseMarkerOptions(_ arguments: [String], allowReportOut: Bool = false) throws -> MarkerOptions {
        var options = MarkerOptions()
        var index = 0
        while index < arguments.count {
            if allowReportOut, ["--json", "--text"].contains(arguments[index]) {
                guard options.format == nil else { throw CLIError.usage("укажите только один формат отчёта") }
                options.format = arguments[index] == "--json" ? .json : .text
                index += 1
                continue
            }
            guard index + 1 < arguments.count else {
                throw CLIError.usage("для \(arguments[index]) не указано значение")
            }
            switch arguments[index] {
            case "--source": options.source = arguments[index + 1]
            case "--task-id", "--id": options.taskID = arguments[index + 1]
            case "--label": options.label = arguments[index + 1]
            case "--report-out" where allowReportOut:
                let path = arguments[index + 1]
                guard options.reportOut == nil, !path.isEmpty, !path.hasPrefix("--") else {
                    throw CLIError.usage("ожидался один путь для --report-out")
                }
                options.reportOut = try validatedReportURL(URL(fileURLWithPath: path))
            default: throw CLIError.usage("неизвестный параметр: \(arguments[index])")
            }
            index += 2
        }

        if options.taskID.isEmpty { options.taskID = UUID().uuidString }
        if options.label.isEmpty { options.label = options.taskID }
        return options
    }

    private static func validatedReportURL(_ destination: URL) throws -> URL {
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let file = parent.appendingPathComponent(destination.lastPathComponent)
        let database = try RuntimePaths.historyDatabaseURL().resolvingSymlinksInPath().standardizedFileURL
        guard !["", "-wal", "-shm", "-journal"].contains(where: {
            file.path.caseInsensitiveCompare(database.path + $0) == .orderedSame
        }) else { throw CLIError.usage("--report-out не может заменить файлы истории PurrCore") }
        return file
    }

    private static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static func printJSON<T: Encodable>(_ value: T) throws {
        let data = try Self.jsonEncoder.encode(value)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func liveReport(from snapshot: SystemSnapshot) -> LiveReport {
        LiveReport(
            timestamp: snapshot.timestamp,
            availability: snapshot.availability,
            cpuPercent: snapshot.cpuPercent,
            gpuPercent: snapshot.gpuPercent,
            coreCount: snapshot.coreCount,
            busyCores: snapshot.busyCoreCount(),
            perCoreCPU: snapshot.perCoreCPU,
            efficiencyCoreCPU: snapshot.efficiencyCoreLoads,
            performanceCoreCPU: snapshot.performanceCoreLoads,
            memory: LiveMemory(
                usedBytes: snapshot.memory.usedBytes,
                totalBytes: snapshot.memory.totalBytes,
                appBytes: snapshot.memory.appBytes,
                wiredBytes: snapshot.memory.wiredBytes,
                compressedBytes: snapshot.memory.compressedBytes,
                cachedBytes: snapshot.memory.cachedBytes,
                swapUsedBytes: snapshot.memory.swapUsedBytes,
                swapInBytesPerSecond: snapshot.memory.hasSwapRate ? snapshot.memory.swapInBytesPerSecond : nil,
                swapOutBytesPerSecond: snapshot.memory.hasSwapRate ? snapshot.memory.swapOutBytesPerSecond : nil,
                pressure: snapshot.memory.pressure.rawValue
            ),
            networkBps: LiveNetworkBps(
                download: snapshot.network.downloadBytesPerSecond,
                upload: snapshot.network.uploadBytesPerSecond
            ),
            diskBps: LiveDiskBps(
                read: snapshot.disk.downloadBytesPerSecond,
                write: snapshot.disk.uploadBytesPerSecond
            ),
            thermal: snapshot.thermalState.rawValue,
            topProcesses: snapshot.processes
                .sorted { $0.cpuPercent > $1.cpuPercent }
                .prefix(8)
                .map { sample in
                    LiveProcess(
                        name: sample.displayName,
                        explanation: sample.explanation,
                        category: sample.category.rawValue,
                        cpuPercent: sample.cpuPercent,
                        equivalentCores: sample.equivalentCores(totalCores: snapshot.coreCount),
                        residentRSSBytes: sample.residentRSSBytes,
                        physicalFootprintBytes: sample.physicalFootprintBytes,
                        processCount: sample.processCount
                    )
                }
        )
    }

    private static func writeTaskReport(store: HistoryStore, begin: TaskMarker, end: TaskMarker,
                                        to stream: FileHandle, file: URL? = nil, format: MarkerOptions.ReportFormat = .json,
                                        swapDelta: [String: UInt64?]? = nil) async throws {
        let summary = try await store.loadTaskSummary(since: begin.timestamp, until: end.timestamp)
        let report = TaskLoadReport(duration: end.timestamp.timeIntervalSince(begin.timestamp), summary: summary,
                                    swapDeltaBytes: swapDelta)
        var data = try jsonEncoder.encode(report)
        data.append(0x0A)
        if format == .text {
            func bytes(_ key: String) -> String {
                guard let value = swapDelta?[key] ?? nil else { return "—" }
                return "\(value) B"
            }
            let duration = String(format: "%.3f", report.durationSeconds)
            var lines = ["Mac · \(duration) s · samples: \(report.samples) · Swap in: \(bytes("in")) · Swap out: \(bytes("out"))"]
            if report.samples > 0 {
                func pair(_ metric: TaskLoadSummary.Metric) -> String {
                    guard let avg = metric.avg, let max = metric.max else { return "—" }
                    return String(format: "%.1f / %.1f", avg, max)
                }
                lines += [
                    "Avg / peak · CPU (%): \(pair(summary.cpuPercent)) · RAM (B): \(pair(summary.memoryUsedBytes)) · Swap (B): \(pair(summary.swapUsedBytes))",
                    "Network (B/s) · down: \(pair(summary.networkDownloadBps)) · up: \(pair(summary.networkUploadBps))",
                    "Disk (B/s) · read: \(pair(summary.diskReadBps)) · write: \(pair(summary.diskWriteBps))"
                ]
            }
            try stream.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
        } else {
            try stream.write(contentsOf: data)
        }
        // A child can change a report directory after argument parsing.
        if let file { try data.write(to: validatedReportURL(file), options: .atomic) }
    }

    // The only directory hint allowed is the pre-redacted same-user checkout suffix.
    private static func servicesReport(_ snapshot: NetworkServicesSnapshot) -> [String: Any] {
        func details(_ process: ServiceProcess, _ routes: [ServiceRoute]) -> [String: Any] {
            var row: [String: Any] = [
                "pid": process.pid as Any, "memory_bytes": process.memoryBytes as Any,
                "established_connections": process.establishedConnections as Any,
                "routes": routes.map { ["kind": $0.kind.rawValue, "ambiguous": $0.ambiguousLocalTarget] as [String: Any] }
            ]
            if let suffix = process.cwdSuffix { row["cwd_suffix"] = suffix }
            if snapshot.trafficState == .available, let traffic = process.traffic {
                row["traffic"] = ["bytes_in": traffic.bytesIn, "bytes_out": traffic.bytesOut]
            }
            return row
        }
        let listeners = snapshot.listeners.map { listener in
            var row = details(listener.process, listener.routes)
            row["port"] = listener.endpoint.port
            row["kind"] = listener.kind.rawValue
            row["family"] = listener.family.rawValue
            let binding: String = switch listener.binding {
            case .loopback: "loopback"
            case .all: "all"
            case .interface: "interface"
            case .tailscale: "tailscale"
            case .address: "address"
            }
            row["binding"] = binding
            return row
        }
        return [
            "tcp_state": String(describing: snapshot.tcpState), "traffic_state": String(describing: snapshot.trafficState),
            "passive_state": String(describing: snapshot.passiveState), "firewall": String(describing: snapshot.firewall),
            "serve_state": String(describing: snapshot.serveState), "funnel_state": String(describing: snapshot.funnelState),
            "listeners": listeners, "tunnels": snapshot.tunnels.map { details($0.process, $0.routes) }
        ]
    }

    private static func hardwareReport(_ snapshot: HardwareSnapshot) -> [String: Any] {
        [
            "form_factor": snapshot.macFormFactor.rawValue,
            "displays": snapshot.displays.map { display -> [String: Any] in
                ["built_in": display.isBuiltIn, "physical_width": display.physicalWidth as Any, "physical_height": display.physicalHeight as Any,
                 "active_hz": display.activeHz as Any, "macos_max_offered_hz": display.macOSMaxOfferedHz as Any,
                 "edid_max_hz": display.edidMaxHz as Any, "port_matched": display.matchedPortID != nil]
            },
            "ports": snapshot.ports.map { ["kind": $0.portKind.rawValue, "connected": $0.isConnected] as [String: Any] },
            "peripherals": snapshot.peripherals.map {
                ["connected": $0.isConnected, "battery_percent": $0.batteryPercent as Any] as [String: Any]
            }
        ]
    }

    private static func printInspection(_ object: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func marker(kind: TaskEventKind, options: MarkerOptions) -> TaskMarker {
        TaskMarker(
            id: UUID().uuidString,
            source: options.source,
            taskID: options.taskID,
            label: options.label,
            kind: kind,
            timestamp: Date()
        )
    }

    private static func printUsage() {
        let usage = """
        Использование:
          purrcorectl under-load --pairs 1…10 [--png NEW.png] -- /absolute/executable [args…]
          purrcorectl live
          purrcorectl history [--range 1h|24h|7d] [--points N]
          purrcorectl top [--by cpu|memory] [--range 1h|24h|7d] [--limit N]
          purrcorectl usage
          purrcorectl ssd
          purrcorectl services --json [--traffic]
          purrcorectl hardware --json
          purrcorectl task begin --source mempalace --task-id ID --label "Название"
          purrcorectl task end   --source mempalace --task-id ID --label "Название"
          purrcorectl run [--text | --json] [--report-out PATH] --source mempalace --task-id ID --label "Название" -- команда аргументы
          purrcorectl status
          purrcorectl purge
        """
        FileHandle.standardError.write(Data((usage + "\n").utf8))
    }
}
