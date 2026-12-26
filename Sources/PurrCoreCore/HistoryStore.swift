import Foundation
import SQLite3

public enum HistoryStoreError: Error, LocalizedError {
    case openFailed(String)
    case sqlite(message: String)
    case unsupportedSchema(Int)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let message): "Не удалось открыть историю: \(message)"
        case .sqlite(let message): "Ошибка SQLite: \(message)"
        case .unsupportedSchema(let version): "Версия базы PurrCore \(version) новее поддерживаемой"
        }
    }
}

public struct TaskLoadSummary: Sendable {
    public struct Metric: Equatable, Sendable {
        public let avg: Double?
        public let max: Double?
    }

    public let samples: Int
    public let cpuPercent, memoryUsedBytes, swapUsedBytes: Metric
    public let networkDownloadBps, networkUploadBps, diskReadBps, diskWriteBps: Metric
}

public actor HistoryStore {
    private let database: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let currentSchemaVersion = 4

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "неизвестная ошибка"
            if let handle { sqlite3_close(handle) }
            throw HistoryStoreError.openFailed(message)
        }
        database = handle

        try Self.execute(on: handle, sql: "PRAGMA journal_mode=WAL;")
        try Self.execute(on: handle, sql: "PRAGMA synchronous=NORMAL;")
        try Self.execute(on: handle, sql: "PRAGMA temp_store=MEMORY;")
        try Self.execute(on: handle, sql: "PRAGMA cache_size=-512;")
        try Self.execute(on: handle, sql: "PRAGMA busy_timeout=3000;")
        try Self.migrateSchema(on: handle)
    }

    deinit {
        sqlite3_close(database)
    }

    /// Return unused pages after browsing history without disturbing WAL readers.
    public func releaseCachedPages() throws {
        try execute("PRAGMA shrink_memory;")
    }

    public func addSystemSample(_ sample: SystemSnapshot) throws {
        let sql = """
        INSERT OR REPLACE INTO system_samples (
            timestamp, cpu_percent, gpu_percent, memory_used_bytes,
            swap_used_bytes, memory_pressure,
            network_download_bps, network_upload_bps,
            disk_read_bps, disk_write_bps, thermal_state,
            cpu_valid, memory_valid, swap_valid, network_valid, disk_valid
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_double(statement, 1, sample.timestamp.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, sample.cpuPercent)
        if let gpu = sample.gpuPercent {
            sqlite3_bind_double(statement, 3, gpu)
        } else {
            sqlite3_bind_null(statement, 3)
        }
        sqlite3_bind_int64(statement, 4, Int64(clamping: sample.memory.usedBytes))
        sqlite3_bind_int64(statement, 5, Int64(clamping: sample.memory.swapUsedBytes))
        bind(sample.memory.pressure.rawValue, to: 6, in: statement)
        sqlite3_bind_double(statement, 7, sample.network.downloadBytesPerSecond)
        sqlite3_bind_double(statement, 8, sample.network.uploadBytesPerSecond)
        sqlite3_bind_double(statement, 9, sample.disk.downloadBytesPerSecond)
        sqlite3_bind_double(statement, 10, sample.disk.uploadBytesPerSecond)
        bind(sample.thermalState.rawValue, to: 11, in: statement)
        let available = sample.availability
        sqlite3_bind_int(statement, 12, available.cpu ? 1 : 0)
        sqlite3_bind_int(statement, 13, available.memory ? 1 : 0)
        sqlite3_bind_int(statement, 14, available.swap ? 1 : 0)
        sqlite3_bind_int(statement, 15, available.network ? 1 : 0)
        sqlite3_bind_int(statement, 16, available.disk ? 1 : 0)
        try stepDone(statement)
    }

    public func addProcessSamples(_ samples: [ProcessGroupSample], at timestamp: Date) throws {
        guard !samples.isEmpty else { return }
        try execute("BEGIN IMMEDIATE;")
        do {
            let sql = """
            INSERT OR REPLACE INTO process_samples (
                timestamp, group_key, display_name, explanation, category,
                cpu_percent, resident_bytes, process_count, resident_rss_bytes, phys_footprint_bytes
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            let statement = try prepare(sql)
            defer { sqlite3_finalize(statement) }

            for sample in samples {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_double(statement, 1, timestamp.timeIntervalSince1970)
                bind(sample.groupKey, to: 2, in: statement)
                bind(sample.displayName, to: 3, in: statement)
                bind(sample.explanation, to: 4, in: statement)
                bind(sample.category.rawValue, to: 5, in: statement)
                sqlite3_bind_double(statement, 6, sample.cpuPercent)
                sqlite3_bind_int64(statement, 7, Int64(clamping: sample.residentBytes))
                sqlite3_bind_int(statement, 8, Int32(sample.processCount))
                if let rss = sample.residentRSSBytes {
                    sqlite3_bind_int64(statement, 9, Int64(clamping: rss))
                }
                if let footprint = sample.physicalFootprintBytes {
                    sqlite3_bind_int64(statement, 10, Int64(clamping: footprint))
                }
                try stepDone(statement)
            }
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    /// Serialize competing CLI connections, including an older request that acquired the lock last.
    public func endTask(_ end: TaskMarker) throws -> TaskMarker? {
        guard end.kind == .end else { return nil }
        try execute("BEGIN IMMEDIATE;")
        do {
            let markers = try loadTaskMarkers(since: end.timestamp.addingTimeInterval(-604_800), until: .distantFuture)
            let latest = markers.last { $0.taskID == end.taskID && $0.source == end.source }
            guard let begin = latest, begin.kind == .begin, begin.timestamp <= end.timestamp else {
                try execute("ROLLBACK;")
                return nil
            }
            try addTaskMarker(end)
            try execute("COMMIT;")
            return begin
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    public func addTaskMarker(_ marker: TaskMarker) throws {
        let sql = """
        INSERT OR REPLACE INTO task_markers (id, source, task_id, label, kind, timestamp)
        VALUES (?, ?, ?, ?, ?, ?);
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }

        bind(marker.id, to: 1, in: statement)
        bind(marker.source, to: 2, in: statement)
        bind(marker.taskID, to: 3, in: statement)
        bind(marker.label, to: 4, in: statement)
        bind(marker.kind.rawValue, to: 5, in: statement)
        sqlite3_bind_double(statement, 6, marker.timestamp.timeIntervalSince1970)
        try stepDone(statement)
    }

    public func saveUsageBatch(_ batch: UsagePersistenceBatch) throws {
        guard !batch.isEmpty else { return }
        try execute("BEGIN IMMEDIATE;")
        do {
            let usageSQL = """
            INSERT INTO usage_sessions (
                id, started_at, ended_at, awake_seconds, battery_awake_seconds
            ) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                ended_at = MAX(usage_sessions.ended_at, excluded.ended_at),
                awake_seconds = MAX(usage_sessions.awake_seconds, excluded.awake_seconds),
                battery_awake_seconds = MAX(usage_sessions.battery_awake_seconds, excluded.battery_awake_seconds);
            """
            let usageStatement = try prepare(usageSQL)
            defer { sqlite3_finalize(usageStatement) }

            let usageRecords = batch.completedUsageSegments + [batch.currentUsageSegment].compactMap { $0 }
            for record in usageRecords {
                sqlite3_reset(usageStatement)
                sqlite3_clear_bindings(usageStatement)
                bind(record.id, to: 1, in: usageStatement)
                sqlite3_bind_double(usageStatement, 2, record.startedAt.timeIntervalSince1970)
                sqlite3_bind_double(usageStatement, 3, record.endedAt.timeIntervalSince1970)
                sqlite3_bind_double(usageStatement, 4, record.awakeSeconds)
                sqlite3_bind_double(usageStatement, 5, record.batteryAwakeSeconds)
                try stepDone(usageStatement)
            }

            let batterySQL = """
            INSERT INTO battery_sessions (
                id, started_at, ended_at, last_observed_at,
                start_percent, end_percent, awake_seconds,
                start_boundary_known, end_boundary_known
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                ended_at = CASE
                    WHEN excluded.last_observed_at >= battery_sessions.last_observed_at THEN excluded.ended_at
                    ELSE battery_sessions.ended_at
                END,
                last_observed_at = MAX(battery_sessions.last_observed_at, excluded.last_observed_at),
                end_percent = CASE
                    WHEN excluded.last_observed_at >= battery_sessions.last_observed_at THEN excluded.end_percent
                    ELSE battery_sessions.end_percent
                END,
                awake_seconds = MAX(battery_sessions.awake_seconds, excluded.awake_seconds),
                start_boundary_known = MIN(
                    battery_sessions.start_boundary_known,
                    excluded.start_boundary_known
                ),
                end_boundary_known = CASE
                    WHEN excluded.last_observed_at >= battery_sessions.last_observed_at THEN excluded.end_boundary_known
                    ELSE battery_sessions.end_boundary_known
                END;
            """
            let batteryStatement = try prepare(batterySQL)
            defer { sqlite3_finalize(batteryStatement) }

            let batteryRecords = batch.completedBatterySessions + [batch.activeBatterySession].compactMap { $0 }
            for record in batteryRecords {
                sqlite3_reset(batteryStatement)
                sqlite3_clear_bindings(batteryStatement)
                bind(record.id, to: 1, in: batteryStatement)
                sqlite3_bind_double(batteryStatement, 2, record.startedAt.timeIntervalSince1970)
                bind(record.endedAt, to: 3, in: batteryStatement)
                sqlite3_bind_double(batteryStatement, 4, record.lastObservedAt.timeIntervalSince1970)
                sqlite3_bind_double(batteryStatement, 5, record.startPercent)
                sqlite3_bind_double(batteryStatement, 6, record.endPercent)
                sqlite3_bind_double(batteryStatement, 7, record.awakeSeconds)
                sqlite3_bind_int(batteryStatement, 8, record.startBoundaryKnown ? 1 : 0)
                sqlite3_bind_int(batteryStatement, 9, record.endBoundaryKnown ? 1 : 0)
                try stepDone(batteryStatement)
            }

            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    public func loadActiveBatterySession() throws -> BatterySessionRecord? {
        let statement = try prepare("""
        SELECT id, started_at, ended_at, last_observed_at,
               start_percent, end_percent, awake_seconds,
               start_boundary_known, end_boundary_known
        FROM battery_sessions
        WHERE ended_at IS NULL
        ORDER BY last_observed_at DESC
        LIMIT 1;
        """)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return batterySession(from: statement)
    }

    public func loadUsageReport(
        since: Date,
        until: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) throws -> UsageReport {
        try Task.checkCancellation()
        let usageStatement = try prepare("""
        SELECT started_at, awake_seconds, battery_awake_seconds
        FROM usage_sessions
        WHERE ended_at >= ? AND started_at <= ?
        ORDER BY started_at ASC;
        """)
        defer { sqlite3_finalize(usageStatement) }
        sqlite3_bind_double(usageStatement, 1, since.timeIntervalSince1970)
        sqlite3_bind_double(usageStatement, 2, until.timeIntervalSince1970)

        var totals: [Date: (awake: TimeInterval, battery: TimeInterval)] = [:]
        while try nextRow(usageStatement) {
            let startedAt = Date(timeIntervalSince1970: sqlite3_column_double(usageStatement, 0))
            let day = calendar.startOfDay(for: startedAt)
            let current = totals[day] ?? (0, 0)
            totals[day] = (
                current.awake + max(sqlite3_column_double(usageStatement, 1), 0),
                current.battery + max(sqlite3_column_double(usageStatement, 2), 0)
            )
        }

        let firstDay = calendar.startOfDay(for: since)
        let finalDay = calendar.startOfDay(for: until)
        var daily: [DailyUsagePoint] = []
        var day = firstDay
        while day <= finalDay {
            try Task.checkCancellation()
            let values = totals[day] ?? (0, 0)
            daily.append(
                DailyUsagePoint(
                    day: day,
                    awakeSeconds: values.awake,
                    batteryAwakeSeconds: values.battery
                )
            )
            guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
            day = next
        }

        let batteryStatement = try prepare("""
        SELECT id, started_at, ended_at, last_observed_at,
               start_percent, end_percent, awake_seconds,
               start_boundary_known, end_boundary_known
        FROM battery_sessions
        WHERE started_at <= ?
        ORDER BY last_observed_at DESC;
        """)
        defer { sqlite3_finalize(batteryStatement) }
        sqlite3_bind_double(batteryStatement, 1, until.timeIntervalSince1970)

        var batterySessions: [BatterySessionRecord] = []
        while try nextRow(batteryStatement) {
            if let session = batterySession(from: batteryStatement) {
                batterySessions.append(session)
            }
        }

        let today = daily.last(where: { calendar.isDate($0.day, inSameDayAs: until) })
        let active = batterySessions.first(where: { $0.endedAt == nil })
        return UsageReport(
            daily: daily,
            todayAwakeSeconds: today?.awakeSeconds ?? 0,
            todayBatteryAwakeSeconds: today?.batteryAwakeSeconds ?? 0,
            currentBatterySession: active,
            latestBatterySession: active ?? batterySessions.first,
            fullChargeEstimate: UsageEstimator.fullChargeEstimate(from: batterySessions)
        )
    }

    public func purge(olderThan cutoff: Date) throws {
        var expired = false
        for (table, column) in [("system_samples", "timestamp"), ("process_samples", "timestamp"),
                                ("task_markers", "timestamp"), ("usage_sessions", "ended_at")] {
            let statement = try prepare("DELETE FROM \(table) WHERE \(column) < ?;")
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
            try stepDone(statement)
            if sqlite3_changes(database) > 0 { expired = true }
        }
        // Checkpoint deletions opportunistically. Never wait for a reader or another
        // checkpointer at startup; termination still performs a checked TRUNCATE.
        if expired {
            let result = sqlite3_wal_checkpoint_v2(database, "main", SQLITE_CHECKPOINT_PASSIVE, nil, nil)
            guard result == SQLITE_OK || result == SQLITE_BUSY else {
                throw HistoryStoreError.sqlite(message: String(cString: sqlite3_errmsg(database)))
            }
        }
    }

    public func checkpointAndTruncate() throws {
        // PRAGMA wal_checkpoint returns (busy, log, checkpointed). A busy checkpoint still
        // returns SQLITE_OK, so sqlite3_exec would silently report success.
        let statement = try prepare("PRAGMA wal_checkpoint(TRUNCATE);")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw HistoryStoreError.sqlite(message: "WAL checkpoint did not return a result row")
        }
        guard sqlite3_column_int(statement, 0) == 0 else {
            throw HistoryStoreError.sqlite(message: "WAL checkpoint is busy")
        }
    }

    /// Only completed sessions expire. The active discharge is always preserved.
    public func purgeBatterySessions(endedBefore cutoff: Date) throws {
        let statement = try prepare("DELETE FROM battery_sessions WHERE ended_at IS NOT NULL AND ended_at < ?;")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
        try stepDone(statement)
    }

    // Both chart buckets and raw task reports aggregate the same nullable inputs.
    // COUNT(*) still counts observations, including intervals with no usable metrics.
    private static let measuredSamples = """
        WITH measured AS (
            SELECT timestamp, gpu_percent,
                CASE WHEN cpu_valid THEN cpu_percent END AS cpu_percent,
                CASE WHEN memory_valid THEN memory_used_bytes END AS memory_used_bytes,
                CASE WHEN memory_valid THEN memory_pressure END AS memory_pressure,
                CASE WHEN swap_valid THEN swap_used_bytes END AS swap_used_bytes,
                CASE WHEN network_valid THEN network_download_bps END AS network_download_bps,
                CASE WHEN network_valid THEN network_upload_bps END AS network_upload_bps,
                CASE WHEN disk_valid THEN disk_read_bps END AS disk_read_bps,
                CASE WHEN disk_valid THEN disk_write_bps END AS disk_write_bps
            FROM system_samples
        )
        """

    public func loadSystemHistory(since: Date, until: Date, maxPoints: Int) throws -> [HistoryPoint] {
        try Task.checkCancellation()
        let safeMaxPoints = max(maxPoints, 1)
        let span = max(until.timeIntervalSince(since), 1)
        let bucketWidth = max(span / Double(safeMaxPoints), 1)
        let sql = """
        \(Self.measuredSamples)
        SELECT
            MIN(CAST((timestamp - ?) / ? AS INTEGER), ? - 1) AS bucket,
            AVG(cpu_percent), AVG(gpu_percent), AVG(memory_used_bytes),
            AVG(swap_used_bytes),
            MAX(CASE memory_pressure WHEN 'critical' THEN 2 WHEN 'warning' THEN 1 ELSE 0 END),
            AVG(network_download_bps), AVG(network_upload_bps),
            AVG(disk_read_bps), AVG(disk_write_bps)
        FROM measured
        WHERE timestamp >= ? AND timestamp <= ?
        GROUP BY bucket
        ORDER BY bucket ASC;
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_double(statement, 1, since.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, bucketWidth)
        sqlite3_bind_int64(statement, 3, Int64(safeMaxPoints))
        sqlite3_bind_double(statement, 4, since.timeIntervalSince1970)
        sqlite3_bind_double(statement, 5, until.timeIntervalSince1970)

        var points: [HistoryPoint] = []
        while try nextRow(statement) {
            let bucketTimestamp = since.timeIntervalSince1970
                + Double(sqlite3_column_int64(statement, 0)) * bucketWidth
            let gpuPercent = sqlite3_column_type(statement, 2) == SQLITE_NULL
                ? nil
                : sqlite3_column_double(statement, 2)
            points.append(
                HistoryPoint(
                    timestamp: Date(timeIntervalSince1970: min(max(bucketTimestamp, since.timeIntervalSince1970), until.timeIntervalSince1970)),
                    cpuPercent: sqlite3_column_double(statement, 1),
                    gpuPercent: gpuPercent,
                    memoryUsedBytes: UInt64(max(sqlite3_column_int64(statement, 3), 0)),
                    swapUsedBytes: UInt64(max(sqlite3_column_int64(statement, 4), 0)),
                    memoryPressure: .fromSeverity(Int(sqlite3_column_int(statement, 5))),
                    networkDownloadBytesPerSecond: sqlite3_column_double(statement, 6),
                    networkUploadBytesPerSecond: sqlite3_column_double(statement, 7),
                    diskReadBytesPerSecond: sqlite3_column_double(statement, 8),
                    diskWriteBytesPerSecond: sqlite3_column_double(statement, 9),
                    availability: .init(cpu: sqlite3_column_type(statement, 1) != SQLITE_NULL,
                                        memory: sqlite3_column_type(statement, 3) != SQLITE_NULL,
                                        network: sqlite3_column_type(statement, 6) != SQLITE_NULL,
                                        disk: sqlite3_column_type(statement, 8) != SQLITE_NULL,
                                        swap: sqlite3_column_type(statement, 4) != SQLITE_NULL)
                )
            )
        }
        return points
    }

    /// Chart buckets average away short peaks. Task reports aggregate the raw rows instead.
    public func loadTaskSummary(since: Date, until: Date) throws -> TaskLoadSummary {
        let statement = try prepare("""
        \(Self.measuredSamples)
        SELECT COUNT(*), AVG(cpu_percent), MAX(cpu_percent),
            AVG(memory_used_bytes), MAX(memory_used_bytes), AVG(swap_used_bytes), MAX(swap_used_bytes),
            AVG(network_download_bps), MAX(network_download_bps), AVG(network_upload_bps), MAX(network_upload_bps),
            AVG(disk_read_bps), MAX(disk_read_bps), AVG(disk_write_bps), MAX(disk_write_bps)
        FROM measured WHERE timestamp >= ? AND timestamp <= ?;
        """)
        defer { sqlite3_finalize(statement) }
        bind(since, to: 1, in: statement)
        bind(until, to: 2, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw HistoryStoreError.sqlite(message: String(cString: sqlite3_errmsg(database)))
        }
        func value(_ index: Int32) -> Double? {
            sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
        }
        func metric(_ index: Int32) -> TaskLoadSummary.Metric {
            .init(avg: value(index), max: value(index + 1))
        }
        return TaskLoadSummary(samples: Int(sqlite3_column_int64(statement, 0)),
            cpuPercent: metric(1), memoryUsedBytes: metric(3), swapUsedBytes: metric(5),
            networkDownloadBps: metric(7), networkUploadBps: metric(9), diskReadBps: metric(11), diskWriteBps: metric(13))
    }

    public func loadTaskMarkers(since: Date, until: Date) throws -> [TaskMarker] {
        try Task.checkCancellation()
        let sql = """
        SELECT id, source, task_id, label, kind, timestamp
        FROM task_markers
        WHERE timestamp >= ? AND timestamp <= ?
        ORDER BY timestamp ASC, rowid ASC;
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_double(statement, 1, since.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, until.timeIntervalSince1970)

        var markers: [TaskMarker] = []
        while try nextRow(statement) {
            guard
                let id = text(at: 0, in: statement),
                let source = text(at: 1, in: statement),
                let taskID = text(at: 2, in: statement),
                let label = text(at: 3, in: statement),
                let kindRaw = text(at: 4, in: statement),
                let kind = TaskEventKind(rawValue: kindRaw)
            else { continue }

            markers.append(
                TaskMarker(
                    id: id,
                    source: source,
                    taskID: taskID,
                    label: label,
                    kind: kind,
                    timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5))
                )
            )
        }
        return markers
    }

    public func loadTopProcessGroups(
        since: Date,
        until: Date = .now,
        sortBy: ProcessHistorySort = .cpu,
        limit: Int = 12
    ) throws -> [ProcessGroupSample] {
        try Task.checkCancellation()
        // The timestamp index supplies ordered rows. Keep one accumulator per
        // group, not the entire range in a SQLite GROUP BY temporary B-tree.
        let statement = try prepare("""
        SELECT timestamp, group_key, display_name, explanation, category,
               cpu_percent, resident_bytes, process_count, resident_rss_bytes, phys_footprint_bytes
        FROM process_samples
        WHERE timestamp >= ? AND timestamp <= ?
        ORDER BY timestamp;
        """)
        defer { sqlite3_finalize(statement) }
        bind(since, to: 1, in: statement)
        bind(until, to: 2, in: statement)

        // SQLite BINARY grouping distinguishes canonically equivalent UTF-8 keys.
        var groups: [Data: ProcessAggregate] = [:]
        var previousTimestamp: Double?
        var slots = 0
        while try nextRow(statement) {
            let timestamp = sqlite3_column_double(statement, 0)
            if previousTimestamp != timestamp {
                slots += 1
                previousTimestamp = timestamp
            }
            guard let key = sqlite3_column_text(statement, 1) else { continue }
            let bytes = Data(bytes: key, count: Int(sqlite3_column_bytes(statement, 1)))
            groups[bytes, default: ProcessAggregate()].include(statement)
        }

        try Task.checkCancellation()
        let ranked = groups.sorted { lhs, rhs in
            let a = lhs.value, b = rhs.value
            if sortBy == .memory, a.resident != b.resident { return a.resident > b.resident }
            if a.cpu != b.cpu { return a.cpu > b.cpu }
            if a.resident != b.resident { return a.resident > b.resident }
            return lhs.key.lexicographicallyPrecedes(rhs.key)
        }
        return ranked.prefix(max(limit, 1)).compactMap { key, group in
            guard let name = group.name, let explanation = group.explanation,
                  let category = group.category.flatMap(ProcessCategory.init(rawValue:)) else { return nil }
            return ProcessGroupSample(
                groupKey: String(decoding: key, as: UTF8.self), displayName: name,
                explanation: explanation, category: category,
                cpuPercent: group.cpu / Double(slots), residentBytes: UInt64(clamping: group.resident),
                processCount: group.count, residentRSSBytes: group.rss, physicalFootprintBytes: group.footprint
            )
        }
    }

    private struct ProcessAggregate {
        private static let compensatedSum = sqlite3_libversion_number() >= 3_043_000
        var name, explanation, category: String?
        var resident: Int64 = .min
        var count = 0
        var rss, footprint: UInt64?
        private var sum = 0.0, correction = 0.0
        var cpu: Double { sum + correction }

        mutating func include(_ row: OpaquePointer) {
            // Each MAX is independent; metadata need not come from the same row.
            Self.updateTextMaximum(&name, row, 2)
            Self.updateTextMaximum(&explanation, row, 3)
            Self.updateTextMaximum(&category, row, 4)

            // Match SQLite's compensated SUM of REAL inputs since SQLite 3.43.
            let value = sqlite3_column_double(row, 5)
            let next = sum + value
            if Self.compensatedSum, next.isFinite {
                correction += abs(sum) > abs(value) ? (sum - next) + value : (value - next) + sum
            }
            sum = next
            resident = max(resident, sqlite3_column_int64(row, 6))
            count = max(count, Int(sqlite3_column_int(row, 7)))
            if sqlite3_column_type(row, 8) != SQLITE_NULL {
                rss = max(rss ?? 0, UInt64(clamping: sqlite3_column_int64(row, 8)))
            }
            if sqlite3_column_type(row, 9) != SQLITE_NULL {
                footprint = max(footprint ?? 0, UInt64(clamping: sqlite3_column_int64(row, 9)))
            }
        }

        private static func updateTextMaximum(_ current: inout String?, _ row: OpaquePointer, _ column: Int32) {
            guard let text = sqlite3_column_text(row, column) else { return }
            let bytes = UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(row, column)))
            // BINARY collation, copying only when the maximum changes.
            if current?.utf8.lexicographicallyPrecedes(bytes) != false {
                current = String(decoding: bytes, as: UTF8.self)
            }
        }
    }

    public func databaseSizeBytes() -> UInt64 {
        let pageCount = scalarInt64("PRAGMA page_count;")
        let pageSize = scalarInt64("PRAGMA page_size;")
        return UInt64(max(pageCount * pageSize, 0))
    }

    public func schemaVersion() -> Int {
        Int(scalarInt64("PRAGMA user_version;"))
    }

    private static func migrateSchema(on database: OpaquePointer) throws {
        let version = Int(scalarInt64(on: database, sql: "PRAGMA user_version;"))
        guard version <= currentSchemaVersion else {
            throw HistoryStoreError.unsupportedSchema(version)
        }

        try execute(on: database, sql: "BEGIN IMMEDIATE;")
        do {
            try execute(on: database, sql: """
        CREATE TABLE IF NOT EXISTS system_samples (
            timestamp REAL PRIMARY KEY,
            cpu_percent REAL NOT NULL,
            gpu_percent REAL,
            memory_used_bytes INTEGER NOT NULL,
            swap_used_bytes INTEGER NOT NULL DEFAULT 0,
            memory_pressure TEXT NOT NULL DEFAULT 'normal',
            network_download_bps REAL NOT NULL,
            network_upload_bps REAL NOT NULL,
            disk_read_bps REAL NOT NULL,
            disk_write_bps REAL NOT NULL,
            thermal_state TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS process_samples (
            timestamp REAL NOT NULL,
            group_key TEXT NOT NULL,
            display_name TEXT NOT NULL,
            explanation TEXT NOT NULL,
            category TEXT NOT NULL,
            cpu_percent REAL NOT NULL,
            resident_bytes INTEGER NOT NULL,
            process_count INTEGER NOT NULL,
            PRIMARY KEY (timestamp, group_key)
        );
        CREATE INDEX IF NOT EXISTS process_samples_timestamp_idx ON process_samples(timestamp);
        CREATE TABLE IF NOT EXISTS task_markers (
            id TEXT PRIMARY KEY,
            source TEXT NOT NULL,
            task_id TEXT NOT NULL,
            label TEXT NOT NULL,
            kind TEXT NOT NULL,
            timestamp REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS task_markers_timestamp_idx ON task_markers(timestamp);
        CREATE TABLE IF NOT EXISTS usage_sessions (
            id TEXT PRIMARY KEY,
            started_at REAL NOT NULL,
            ended_at REAL NOT NULL,
            awake_seconds REAL NOT NULL,
            battery_awake_seconds REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS usage_sessions_ended_at_idx ON usage_sessions(ended_at);
        CREATE TABLE IF NOT EXISTS battery_sessions (
            id TEXT PRIMARY KEY,
            started_at REAL NOT NULL,
            ended_at REAL,
            last_observed_at REAL NOT NULL,
            start_percent REAL NOT NULL,
            end_percent REAL NOT NULL,
            awake_seconds REAL NOT NULL,
            start_boundary_known INTEGER NOT NULL,
            end_boundary_known INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS battery_sessions_last_observed_idx ON battery_sessions(last_observed_at);
        """)
            let columns = tableColumns(on: database, table: "system_samples")
            if !columns.contains("swap_used_bytes") {
                try execute(on: database, sql: "ALTER TABLE system_samples ADD COLUMN swap_used_bytes INTEGER NOT NULL DEFAULT 0;")
            }
            if !columns.contains("memory_pressure") {
                try execute(on: database, sql: "ALTER TABLE system_samples ADD COLUMN memory_pressure TEXT NOT NULL DEFAULT 'normal';")
            }
            if !columns.contains("gpu_percent") {
                try execute(on: database, sql: "ALTER TABLE system_samples ADD COLUMN gpu_percent REAL;")
            }
            // Earlier versions did not record validity. Preserve their existing values, including
            // genuine zeros. A legacy process ranking value, however, cannot be labeled RSS.
            for name in ["cpu_valid", "memory_valid", "swap_valid", "network_valid", "disk_valid"]
                where !columns.contains(name) {
                try execute(on: database, sql: "ALTER TABLE system_samples ADD COLUMN \(name) INTEGER NOT NULL DEFAULT 1;")
            }
            if !columns.contains("swap_used_bytes") {
                // A direct pre-v2 upgrade had no swap measurement at all.
                try execute(on: database, sql: "UPDATE system_samples SET swap_valid = 0;")
            }
            let processColumns = tableColumns(on: database, table: "process_samples")
            for name in ["resident_rss_bytes", "phys_footprint_bytes"] where !processColumns.contains(name) {
                try execute(on: database, sql: "ALTER TABLE process_samples ADD COLUMN \(name) INTEGER;")
            }
            if version < currentSchemaVersion {
                try execute(on: database, sql: "PRAGMA user_version = \(currentSchemaVersion);")
            }
            try execute(on: database, sql: "COMMIT;")
        } catch {
            try? execute(on: database, sql: "ROLLBACK;")
            throw error
        }
    }

    private static func tableColumns(on database: OpaquePointer, table: String) -> Set<String> {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK,
              let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        var columns: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1).map({ String(cString: $0) }) {
                columns.insert(name)
            }
        }
        return columns
    }

    private static func execute(on database: OpaquePointer, sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(errorMessage)
            throw HistoryStoreError.sqlite(message: message)
        }
    }

    private func execute(_ sql: String) throws {
        try Self.execute(on: database, sql: sql)
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw HistoryStoreError.sqlite(message: String(cString: sqlite3_errmsg(database)))
        }
        return statement
    }

    private func bind(_ value: String, to index: Int32, in statement: OpaquePointer) {
        sqlite3_bind_text(statement, index, value, -1, Self.transient)
    }

    private func bind(_ value: Date?, to index: Int32, in statement: OpaquePointer) {
        if let value {
            sqlite3_bind_double(statement, index, value.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw HistoryStoreError.sqlite(message: String(cString: sqlite3_errmsg(database)))
        }
    }

    private func nextRow(_ statement: OpaquePointer) throws -> Bool {
        try Task.checkCancellation()
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw HistoryStoreError.sqlite(message: String(cString: sqlite3_errmsg(database)))
        }
    }

    private func text(at index: Int32, in statement: OpaquePointer) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    private func scalarInt64(_ sql: String) -> Int64 {
        guard let statement = try? prepare(sql) else { return 0 }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(statement, 0)
    }

    private static func scalarInt64(on database: OpaquePointer, sql: String) -> Int64 {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return 0
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(statement, 0)
    }

    private func batterySession(from statement: OpaquePointer) -> BatterySessionRecord? {
        guard let id = text(at: 0, in: statement) else { return nil }
        let endedAt = sqlite3_column_type(statement, 2) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
        return BatterySessionRecord(
            id: id,
            startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
            endedAt: endedAt,
            lastObservedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
            startPercent: sqlite3_column_double(statement, 4),
            endPercent: sqlite3_column_double(statement, 5),
            awakeSeconds: sqlite3_column_double(statement, 6),
            startBoundaryKnown: sqlite3_column_int(statement, 7) != 0,
            endBoundaryKnown: sqlite3_column_int(statement, 8) != 0
        )
    }
}
