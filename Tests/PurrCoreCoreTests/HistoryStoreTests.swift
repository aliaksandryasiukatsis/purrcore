import Foundation
import SQLite3
import XCTest
@testable import PurrCoreCore

final class HistoryStoreTests: XCTestCase {
    func testTaskAndChartAveragesUseIndependentValidSamplesIncludingRealZero() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let end = start.addingTimeInterval(2)
        try await store.addSystemSample(.fixture(at: start, cpu: 60, memory: 0, pressure: .critical,
            download: 20, upload: 50, diskRead: 0, diskWrite: 0, availability: .init(memory: false, disk: false)))
        try await store.addSystemSample(.fixture(at: start.addingTimeInterval(1), cpu: 0, memory: 600, swap: 20,
            download: 0, upload: 0, diskRead: 4, diskWrite: 8, availability: .init(cpu: false, network: false)))
        try await store.addSystemSample(.fixture(at: end, cpu: 0, memory: 400, swap: 0, download: 0, upload: 10,
            diskRead: 0, diskWrite: 0))
        let summary = try await store.loadTaskSummary(since: start, until: end)
        XCTAssertEqual(summary.samples, 3)
        XCTAssertEqual(summary.cpuPercent, .init(avg: 30, max: 60))
        XCTAssertEqual(summary.memoryUsedBytes, .init(avg: 500, max: 600))
        XCTAssertEqual(summary.swapUsedBytes, .init(avg: 10, max: 20))
        XCTAssertEqual(summary.networkDownloadBps, .init(avg: 10, max: 20))
        XCTAssertEqual(summary.networkUploadBps, .init(avg: 30, max: 50))
        XCTAssertEqual(summary.diskReadBps, .init(avg: 2, max: 4))
        XCTAssertEqual(summary.diskWriteBps, .init(avg: 4, max: 8))
        let bucket = try await store.loadSystemHistory(since: start, until: end, maxPoints: 1)
        XCTAssertEqual(bucket.first?.cpuPercent, 30)
        XCTAssertEqual(bucket.first?.memoryUsedBytes, 500)
        XCTAssertEqual(bucket.first?.memoryPressure, .normal)
        XCTAssertEqual(bucket.first?.networkDownloadBytesPerSecond, 10)
        XCTAssertEqual(bucket.first?.diskWriteBytesPerSecond, 4)
    }

    func testAllUnavailableRowsCountButHaveNoAveragesOrPeaksAfterReopen() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let time = Date(timeIntervalSince1970: 2_000_000_000)
        let missing = MetricAvailability(cpu: false, memory: false, network: false, disk: false)
        let writer = try HistoryStore(url: fixture.databaseURL)
        try await writer.addSystemSample(.fixture(at: time, cpu: 87, memory: 0, availability: missing))
        let reader = try HistoryStore(url: fixture.databaseURL)
        let summary = try await reader.loadTaskSummary(since: time, until: time)
        XCTAssertEqual(summary.samples, 1)
        let history = try await reader.loadSystemHistory(since: time, until: time, maxPoints: 1)
        XCTAssertEqual(history.first?.availability, missing)
        for metric in [summary.cpuPercent, summary.memoryUsedBytes, summary.swapUsedBytes,
                       summary.networkDownloadBps, summary.networkUploadBps, summary.diskReadBps, summary.diskWriteBps] {
            XCTAssertEqual(metric, .init(avg: nil, max: nil))
        }
    }

    func testSamplerBaselineIsNotAZeroObservationInHistory() async throws {
        XCTAssertEqual(SystemSnapshot.empty.availability, .init(cpu: false, memory: false, network: false, disk: false))
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let first = await SystemSampler().sample(includeProcesses: false)
        XCTAssertFalse(first.availability.cpu)
        XCTAssertFalse(first.availability.network)
        XCTAssertFalse(first.availability.disk)
        try await store.addSystemSample(first)
        let end = first.timestamp.addingTimeInterval(1)
        try await store.addSystemSample(.fixture(at: end, cpu: 60, download: 45, diskRead: 5))
        let task = try await store.loadTaskSummary(since: first.timestamp, until: end)
        XCTAssertEqual(task.samples, 2)
        XCTAssertEqual(task.cpuPercent.avg, 60)
        XCTAssertEqual(task.networkDownloadBps.avg, 45)
        XCTAssertEqual(task.diskReadBps.avg, 5)
    }

    func testDownsamplingAndOldJSONKeepIndependentValidity() throws {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let end = start.addingTimeInterval(3)
        let live = [
            HistoryPoint(snapshot: .fixture(at: start, cpu: 10)),
            HistoryPoint(snapshot: .fixture(at: start.addingTimeInterval(1), cpu: 80, memory: 900, swap: 0,
                availability: .init(disk: false, swap: false))),
            HistoryPoint(snapshot: .fixture(at: start.addingTimeInterval(2), cpu: 0, memory: 0, swap: 300,
                pressure: .critical, availability: .init(cpu: false, memory: false, disk: false, swap: true))),
            HistoryPoint(snapshot: .fixture(at: end, cpu: 90))
        ]
        let points = HistoryPoint.mergedAndDownsampled(stored: [], live: live, since: start, until: end, maximumCount: 3)
        let bucket = try XCTUnwrap(points.dropFirst().first)
        XCTAssertEqual(bucket.cpuPercent, 80)
        XCTAssertEqual(bucket.memoryUsedBytes, 900)
        XCTAssertEqual(bucket.memoryPressure, .normal)
        XCTAssertEqual(bucket.swapUsedBytes, 300)
        XCTAssertEqual(bucket.availability, .init(disk: false))
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(HistoryPoint.self, from: encoder.encode(bucket)), bucket)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(bucket)) as? [String: Any])
        old.removeValue(forKey: "availability")
        let restored = try decoder.decode(HistoryPoint.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(restored.availability, .init())
        let flags = Data(#"{"cpu":true,"memory":false,"network":true,"disk":true}"#.utf8)
        XCTAssertFalse(try decoder.decode(MetricAvailability.self, from: flags).swap)
    }

    func testTaskSummaryAggregatesRawPeaksAndInclusiveBoundsWithoutChartBuckets() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let end = start.addingTimeInterval(0.5)
        let empty = try await store.loadTaskSummary(since: start, until: end)
        XCTAssertEqual(empty.samples, 0)
        for metric in [empty.cpuPercent, empty.memoryUsedBytes, empty.swapUsedBytes,
                       empty.networkDownloadBps, empty.networkUploadBps, empty.diskReadBps, empty.diskWriteBps] {
            XCTAssertNil(metric.avg)
            XCTAssertNil(metric.max)
        }
        try await store.addSystemSample(.fixture(at: start.addingTimeInterval(-0.125), cpu: 100))
        try await store.addSystemSample(.fixture(at: start, cpu: 3, memory: 100, swap: 0,
                                                download: 10, upload: 240, diskRead: 70, diskWrite: 0))
        try await store.addSystemSample(.fixture(at: end, cpu: 97, memory: 900, swap: 200,
                                                download: 50, upload: 0, diskRead: 10, diskWrite: 30))
        try await store.addSystemSample(.fixture(at: end.addingTimeInterval(0.125), cpu: 101))
        let chart = try await store.loadSystemHistory(since: start, until: end, maxPoints: 4096)
        XCTAssertEqual(chart.map(\.cpuPercent), [50])
        let raw = try await store.loadTaskSummary(since: start, until: end)
        XCTAssertEqual(raw.samples, 2)
        XCTAssertEqual(raw.cpuPercent, .init(avg: 50, max: 97))
        XCTAssertEqual(raw.memoryUsedBytes, .init(avg: 500, max: 900))
        XCTAssertEqual(raw.swapUsedBytes, .init(avg: 100, max: 200))
        XCTAssertEqual(raw.networkDownloadBps, .init(avg: 30, max: 50))
        XCTAssertEqual(raw.networkUploadBps, .init(avg: 120, max: 240))
        XCTAssertEqual(raw.diskReadBps, .init(avg: 40, max: 70))
        XCTAssertEqual(raw.diskWriteBps, .init(avg: 15, max: 30))
    }

    func testBatteryExpiryPreservesActiveAndBoundarySessionsAndDefaultResourcePurgeKeepsBatteryHistory() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let cutoff = Date(timeIntervalSince1970: 2_000_000_000)
        func session(_ id: String, end: Date?) -> BatterySessionRecord {
            BatterySessionRecord(id: id, startedAt: cutoff.addingTimeInterval(-1_000_000),
                endedAt: end, lastObservedAt: end ?? cutoff, startPercent: 100, endPercent: 80,
                awakeSeconds: 7_200, startBoundaryKnown: true, endBoundaryKnown: end != nil)
        }
        try await store.saveUsageBatch(UsagePersistenceBatch(completedUsageSegments: [], currentUsageSegment: nil,
            completedBatterySessions: [session("old", end: cutoff.addingTimeInterval(-1)),
                session("boundary", end: cutoff), session("new", end: cutoff.addingTimeInterval(1))],
            activeBatterySession: session("active", end: nil)))
        try await store.purge(olderThan: cutoff)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(fixture.databaseURL.path, &database, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        let db = try XCTUnwrap(database)
        defer { sqlite3_close(db) }
        func ids() throws -> [String] {
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT id FROM battery_sessions ORDER BY id;", -1, &statement, nil), SQLITE_OK)
            let query = try XCTUnwrap(statement)
            defer { sqlite3_finalize(query) }
            var values: [String] = []
            while sqlite3_step(query) == SQLITE_ROW { values.append(String(cString: sqlite3_column_text(query, 0))) }
            return values
        }
        XCTAssertEqual(try ids(), ["active", "boundary", "new", "old"])
        try await store.purgeBatterySessions(endedBefore: cutoff)
        XCTAssertEqual(try ids(), ["active", "boundary", "new"])
        let active = try await store.loadActiveBatterySession()
        XCTAssertEqual(active?.id, "active")
    }

    func testPurgesSamplesOlderThanSevenDays() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let now = Date(timeIntervalSince1970: 2_000_000_000)

        try await store.addSystemSample(.fixture(at: now.addingTimeInterval(-8 * 86_400), cpu: 90))
        try await store.addSystemSample(.fixture(at: now.addingTimeInterval(-6 * 86_400), cpu: 30))
        try await store.purge(olderThan: now.addingTimeInterval(-7 * 86_400))

        let points = try await store.loadSystemHistory(
            since: now.addingTimeInterval(-9 * 86_400),
            until: now,
            maxPoints: 100
        )

        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(points.first?.cpuPercent, 30)
    }

    func testDownsamplesLongHistoryToBoundedPointCount() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let start = Date(timeIntervalSince1970: 2_000_000_000)

        for offset in 0..<600 {
            try await store.addSystemSample(.fixture(at: start.addingTimeInterval(Double(offset)), cpu: Double(offset % 100)))
        }

        let points = try await store.loadSystemHistory(
            since: start,
            until: start.addingTimeInterval(600),
            maxPoints: 60
        )

        XCTAssertLessThanOrEqual(points.count, 60)
        XCTAssertGreaterThan(points.count, 50)
    }

    func testHistoryBucketsStayWithinRequestedRangeAndPointLimit() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let since = Date(timeIntervalSince1970: 2_000_000_003)
        let until = since.addingTimeInterval(600)

        for offset in stride(from: 0, through: 600, by: 10) {
            try await store.addSystemSample(.fixture(at: since.addingTimeInterval(Double(offset)), cpu: Double(offset) / 10))
        }

        let points = try await store.loadSystemHistory(since: since, until: until, maxPoints: 60)

        XCTAssertLessThanOrEqual(points.count, 60)
        XCTAssertTrue(points.allSatisfy { $0.timestamp >= since && $0.timestamp <= until })
        XCTAssertEqual(try XCTUnwrap(points.last).cpuPercent, 59.5, accuracy: 0.001)
    }

    func testHistoryBucketsAggregateInclusiveBoundarySamples() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let since = Date(timeIntervalSince1970: 2_000_000_123)
        let samples: [(Int, Double, UInt64, Double, Double, Double, Double)] = [
            (0, 10, 100, 10, 20, 30, 40),
            (5, 30, 300, 30, 40, 50, 60),
            (10, 50, 500, 50, 60, 70, 80)
        ]
        for (offset, cpu, memory, download, upload, diskRead, diskWrite) in samples {
            try await store.addSystemSample(
                .fixture(
                    at: since.addingTimeInterval(Double(offset)),
                    cpu: cpu,
                    memory: memory,
                    download: download,
                    upload: upload,
                    diskRead: diskRead,
                    diskWrite: diskWrite
                )
            )
        }

        let points = try await store.loadSystemHistory(
            since: since,
            until: since.addingTimeInterval(10),
            maxPoints: 2
        )

        XCTAssertEqual(points.count, 2)
        XCTAssertTrue(points.allSatisfy { $0.timestamp >= since && $0.timestamp <= since.addingTimeInterval(10) })
        XCTAssertEqual(points[0].cpuPercent, 10, accuracy: 0.001)
        XCTAssertEqual(points[1].cpuPercent, 40, accuracy: 0.001)
        XCTAssertEqual(points[1].memoryUsedBytes, 400)
        XCTAssertEqual(points[1].networkDownloadBytesPerSecond, 40, accuracy: 0.001)
        XCTAssertEqual(points[1].networkUploadBytesPerSecond, 50, accuracy: 0.001)
        XCTAssertEqual(points[1].diskReadBytesPerSecond, 60, accuracy: 0.001)
        XCTAssertEqual(points[1].diskWriteBytesPerSecond, 70, accuracy: 0.001)

        let singlePoint = try await store.loadSystemHistory(
            since: since,
            until: since.addingTimeInterval(10),
            maxPoints: 0
        )
        XCTAssertEqual(singlePoint.count, 1)
        XCTAssertEqual(singlePoint[0].timestamp, since)
        XCTAssertEqual(singlePoint[0].cpuPercent, 30, accuracy: 0.001)
        XCTAssertEqual(singlePoint[0].memoryUsedBytes, 300)
    }

    func testStoredHistoryStopsBeforeNonalignedLiveSample() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let since = Date(timeIntervalSince1970: 2_000_000_000)
        let firstLive = since.addingTimeInterval(3.5)
        try await store.addSystemSample(.fixture(at: since.addingTimeInterval(1), cpu: 10))
        try await store.addSystemSample(.fixture(at: firstLive, cpu: 90))
        try await store.addSystemSample(.fixture(at: since.addingTimeInterval(5), cpu: 90))

        let stored = try await store.loadSystemHistory(
            since: since,
            until: Date(timeIntervalSince1970: firstLive.timeIntervalSince1970.nextDown),
            maxPoints: 1
        )
        let live = [HistoryPoint(snapshot: .fixture(at: firstLive, cpu: 90))]
        let merged = HistoryPoint.mergedAndDownsampled(
            stored: stored,
            live: live,
            since: since,
            until: since.addingTimeInterval(10),
            maximumCount: 720
        )

        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0].cpuPercent, 10)
        XCTAssertEqual(merged.map(\.cpuPercent), [10, 90])
        XCTAssertEqual(merged.last?.timestamp, firstLive)
    }

    func testMergesOverlappingHistoryAndBoundsRepresentativeSeries() throws {
        let since = Date(timeIntervalSince1970: 2_000_000_000)
        let until = since.addingTimeInterval(1_800)
        func point(at offset: Int, cpu: Double) -> HistoryPoint {
            HistoryPoint(
                timestamp: since.addingTimeInterval(Double(offset)),
                cpuPercent: cpu,
                memoryUsedBytes: UInt64(cpu * 100),
                networkDownloadBytesPerSecond: cpu,
                networkUploadBytesPerSecond: cpu + 1,
                diskReadBytesPerSecond: cpu + 2,
                diskWriteBytesPerSecond: cpu + 3
            )
        }
        let stored = (-1...1_000).map { point(at: $0, cpu: 10) }
        let live = (902...1_801).map { point(at: $0, cpu: 20) }

        let merged = HistoryPoint.mergedAndDownsampled(
            stored: stored,
            live: live,
            since: since,
            until: until,
            maximumCount: 2_000
        )

        XCTAssertEqual(merged.count, 1_801)
        XCTAssertEqual(merged[902].timestamp, since.addingTimeInterval(902))
        XCTAssertEqual(merged[902].cpuPercent, 20)

        let bounded = HistoryPoint.mergedAndDownsampled(
            stored: stored,
            live: live,
            since: since,
            until: until,
            maximumCount: 720
        )

        XCTAssertEqual(bounded.count, 720)
        XCTAssertEqual(bounded.first?.timestamp, since)
        XCTAssertEqual(bounded.first?.cpuPercent, 10)
        XCTAssertEqual(bounded.last?.timestamp, until)
        XCTAssertEqual(bounded.last?.cpuPercent, 20)
        XCTAssertTrue(bounded.allSatisfy { $0.timestamp >= since && $0.timestamp <= until })
        XCTAssertTrue(zip(bounded, bounded.dropFirst()).allSatisfy { $0.timestamp < $1.timestamp })
        let averagedPoint = try XCTUnwrap(bounded.dropFirst().dropLast().first { $0.cpuPercent > 10 && $0.cpuPercent < 20 })
        XCTAssertEqual(Double(averagedPoint.memoryUsedBytes), averagedPoint.cpuPercent * 100, accuracy: 1)
        XCTAssertEqual(averagedPoint.networkDownloadBytesPerSecond, averagedPoint.cpuPercent, accuracy: 0.001)
        XCTAssertEqual(averagedPoint.networkUploadBytesPerSecond, averagedPoint.cpuPercent + 1, accuracy: 0.001)
        XCTAssertEqual(averagedPoint.diskReadBytesPerSecond, averagedPoint.cpuPercent + 2, accuracy: 0.001)
        XCTAssertEqual(averagedPoint.diskWriteBytesPerSecond, averagedPoint.cpuPercent + 3, accuracy: 0.001)
    }

    func testStoresTaskMarkersForOptionalExternalIntegration() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let timestamp = Date(timeIntervalSince1970: 2_000_000_000)
        let marker = TaskMarker(
            id: "marker-1",
            source: "mempalace",
            taskID: "task-42",
            label: "Индексация памяти",
            kind: .begin,
            timestamp: timestamp
        )

        try await store.addTaskMarker(marker)
        let markers = try await store.loadTaskMarkers(since: timestamp.addingTimeInterval(-1), until: timestamp.addingTimeInterval(1))

        XCTAssertEqual(markers, [marker])
    }

    func testMigratesLegacyDatabaseWithoutLosingSystemHistory() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let timestamp = Date(timeIntervalSince1970: 2_000_000_000)
        try createLegacyDatabase(at: fixture.databaseURL, timestamp: timestamp)

        let store = try HistoryStore(url: fixture.databaseURL)
        let points = try await store.loadSystemHistory(
            since: timestamp.addingTimeInterval(-1),
            until: timestamp.addingTimeInterval(1),
            maxPoints: 10
        )

        let schemaVersion = await store.schemaVersion()
        XCTAssertEqual(schemaVersion, 4)
        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(points.first?.cpuPercent, 42)
        XCTAssertEqual(points.first?.swapUsedBytes, 0)
        XCTAssertEqual(points.first?.memoryPressure, .normal)
    }

    func testMigratesV1DatabaseToV2AndPersistsSwapAndMemoryPressure() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let v1Timestamp = Date(timeIntervalSince1970: 2_000_000_000)
        try createV1Database(at: fixture.databaseURL, timestamp: v1Timestamp)

        let store = try HistoryStore(url: fixture.databaseURL)
        let schemaVersion = await store.schemaVersion()
        XCTAssertEqual(schemaVersion, 4)

        let v2Timestamp = v1Timestamp.addingTimeInterval(15)
        try await store.addSystemSample(
            .fixture(at: v2Timestamp, cpu: 65, memory: 12_000, swap: 4_500_000_000, pressure: .warning)
        )

        let points = try await store.loadSystemHistory(
            since: v1Timestamp.addingTimeInterval(-1),
            until: v2Timestamp.addingTimeInterval(1),
            maxPoints: 10
        )
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(points[0].swapUsedBytes, 0)
        XCTAssertFalse(points[0].availability.swap)
        XCTAssertEqual(points[0].memoryPressure, .normal)
        XCTAssertEqual(points[1].swapUsedBytes, 4_500_000_000)
        XCTAssertEqual(points[1].memoryPressure, .warning)
        let summary = try await store.loadTaskSummary(since: v1Timestamp, until: v2Timestamp)
        XCTAssertEqual(summary.swapUsedBytes.avg, 4_500_000_000)
    }

    func testV3MigrationKeepsOldMetricsWithoutInventingRSSOrFootprint() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let timestamp = Date(timeIntervalSince1970: 2_000_000_000)
        try createV1Database(at: fixture.databaseURL, timestamp: timestamp)
        do {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(fixture.databaseURL.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
            ALTER TABLE system_samples ADD COLUMN swap_used_bytes INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE system_samples ADD COLUMN memory_pressure TEXT NOT NULL DEFAULT 'normal';
            ALTER TABLE system_samples ADD COLUMN gpu_percent REAL;
            CREATE TABLE process_samples (timestamp REAL, group_key TEXT, display_name TEXT, explanation TEXT,
                category TEXT, cpu_percent REAL, resident_bytes INTEGER, process_count INTEGER,
                PRIMARY KEY(timestamp,group_key));
            INSERT INTO process_samples VALUES (2000000000,'legacy','Legacy','','other',5,750,1);
            PRAGMA user_version = 3;
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        let store = try HistoryStore(url: fixture.databaseURL)
        let version = await store.schemaVersion()
        XCTAssertEqual(version, 4)
        let summary = try await store.loadTaskSummary(since: timestamp, until: timestamp)
        XCTAssertEqual(summary.cpuPercent.avg, 33)
        XCTAssertEqual(summary.swapUsedBytes.avg, 0)
        let groups = try await store.loadTopProcessGroups(since: timestamp, until: timestamp)
        let legacy = try XCTUnwrap(groups.first)
        XCTAssertEqual(legacy.residentBytes, 750)
        XCTAssertNil(legacy.residentRSSBytes)
        XCTAssertNil(legacy.physicalFootprintBytes)
    }

    func testTimeBucketedDownsamplingPreservesDistributionAcrossNonUniformDensity() throws {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let sixDays: TimeInterval = 6 * 86_400
        let end = start.addingTimeInterval(sixDays + 3_600)

        var stored: [HistoryPoint] = []
        var offset: TimeInterval = 0
        while offset < sixDays {
            stored.append(HistoryPoint(
                timestamp: start.addingTimeInterval(offset),
                cpuPercent: 20,
                memoryUsedBytes: 4_000,
                swapUsedBytes: 1_000,
                memoryPressure: .normal,
                networkDownloadBytesPerSecond: 0,
                networkUploadBytesPerSecond: 0,
                diskReadBytesPerSecond: 0,
                diskWriteBytesPerSecond: 0
            ))
            offset += 900 // every 15 minutes over 6 days = 576 points
        }

        // Dense 1-second live points for the final 1 hour = 3601 points
        let live: [HistoryPoint] = (0...3_600).map { sec in
            HistoryPoint(
                timestamp: start.addingTimeInterval(sixDays + Double(sec)),
                cpuPercent: 80,
                memoryUsedBytes: 8_000,
                swapUsedBytes: 2_000,
                memoryPressure: .warning,
                networkDownloadBytesPerSecond: 0,
                networkUploadBytesPerSecond: 0,
                diskReadBytesPerSecond: 0,
                diskWriteBytesPerSecond: 0
            )
        }

        let downsampled = HistoryPoint.mergedAndDownsampled(
            stored: stored,
            live: live,
            since: start,
            until: end,
            maximumCount: 720
        )

        XCTAssertLessThanOrEqual(downsampled.count, 720)
        let pointsInFirstSixDays = downsampled.filter { $0.timestamp < start.addingTimeInterval(sixDays) }.count
        // Time-bucketed downsampling allocates ~99% of buckets to the first 6 days, not ~13% like index slicing did.
        XCTAssertGreaterThan(pointsInFirstSixDays, 400)
        XCTAssertEqual(downsampled.first?.timestamp, start)
        XCTAssertEqual(downsampled.last?.timestamp, end)
    }

    func testLoadTopProcessGroupsRanksCPUByTimeWeightedShareAndMemoryByPeak() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let start = Date(timeIntervalSince1970: 2_000_000_000)

        for slot in 0..<10 {
            let ts = start.addingTimeInterval(Double(slot * 60))
            var samples = [
                ProcessGroupSample(
                    groupKey: "app:steady",
                    displayName: "Steady",
                    explanation: "основной процесс",
                    category: .development,
                    cpuPercent: 15,
                    residentBytes: 500_000_000,
                    processCount: 2
                )
            ]
            if slot == 0 {
                samples.append(ProcessGroupSample(
                    groupKey: "app:transient",
                    displayName: "Transient",
                    explanation: "основной процесс",
                    category: .other,
                    cpuPercent: 80,
                    residentBytes: 100_000_000,
                    processCount: 1
                ))
            }
            if slot == 3 || slot == 4 {
                samples.append(ProcessGroupSample(
                    groupKey: "app:heavy-ram",
                    displayName: "HeavyRAM",
                    explanation: "основной процесс",
                    category: .browser,
                    cpuPercent: 1,
                    residentBytes: slot == 4 ? 4_000_000_000 : 2_000_000_000,
                    processCount: 5
                ))
            }
            try await store.addProcessSamples(samples, at: ts)
        }

        let byCPU = try await store.loadTopProcessGroups(
            since: start.addingTimeInterval(-1),
            until: start.addingTimeInterval(1_000),
            sortBy: .cpu,
            limit: 10
        )
        XCTAssertEqual(byCPU.map(\.groupKey), ["app:steady", "app:transient", "app:heavy-ram"])
        XCTAssertEqual(byCPU[0].cpuPercent, 15.0, accuracy: 0.01)
        XCTAssertEqual(byCPU[1].cpuPercent, 8.0, accuracy: 0.01)

        let byMemory = try await store.loadTopProcessGroups(
            since: start.addingTimeInterval(-1),
            until: start.addingTimeInterval(1_000),
            sortBy: .memory,
            limit: 10
        )
        XCTAssertEqual(byMemory.map(\.groupKey), ["app:heavy-ram", "app:steady", "app:transient"])
        XCTAssertEqual(byMemory[0].residentBytes, 4_000_000_000)
    }

    func testStreamingRankingsMatchSQLiteAggregatesAcrossGapsTiesAndLegacyRows() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(fixture.databaseURL.path, &connection), SQLITE_OK)
        let db = try XCTUnwrap(connection)
        defer { sqlite3_close(db) }

        // Out-of-order writes, inclusive bounds, fractional slots, independent metadata
        // maxima, canonically equivalent (but byte-distinct) keys, and missing metrics.
        let rows = """
        INSERT INTO process_samples VALUES
          (99,     'outside','Outside','','other',999,9999,99,999,999),
          (104,    'a','A','Z','ai',2.75,400,1,NULL,123),
          (100,    'a','Z','B','other',1.25,200,5,555,NULL),
          (100.25, 'a','C','C','browser',1,100,2,0,100),
          (100,    'b','B','','other',5,300,3,NULL,NULL),
          (102,    'c','C','','other',3,400,1,0,NULL),
          (102,    'e\u{301}','D','','media',1,101,2,NULL,0),
          (102,    'é','E','','system',1,101,1,1,NULL),
          (105,    'a','Outside','','system',999,9999,99,999,999);
        WITH RECURSIVE slots(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM slots WHERE i<99)
        INSERT INTO process_samples
          SELECT 101+i/100.0, 'fraction', 'Fraction', '', 'system', 0.1, 99, 1, NULL, NULL FROM slots;
        """
        XCTAssertEqual(sqlite3_exec(db, rows, nil, nil, nil), SQLITE_OK)

        func reference(_ sort: ProcessHistorySort, limit: Int) throws -> [ProcessGroupSample] {
            let order = sort == .cpu ? "SUM(cpu_percent) DESC, MAX(resident_bytes) DESC"
                : "MAX(resident_bytes) DESC, SUM(cpu_percent) DESC"
            let sql = """
            SELECT group_key, MAX(display_name), MAX(explanation), MAX(category),
                   SUM(cpu_percent) / (SELECT CAST(COUNT(DISTINCT timestamp) AS REAL)
                                       FROM process_samples WHERE timestamp BETWEEN 100 AND 104),
                   MAX(resident_bytes), MAX(process_count), MAX(resident_rss_bytes), MAX(phys_footprint_bytes)
            FROM process_samples WHERE timestamp BETWEEN 100 AND 104
            GROUP BY group_key ORDER BY \(order), group_key LIMIT \(max(limit, 1));
            """
            var prepared: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &prepared, nil), SQLITE_OK)
            let statement = try XCTUnwrap(prepared)
            defer { sqlite3_finalize(statement) }
            var expected: [ProcessGroupSample] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                func text(_ column: Int32) -> String { String(cString: sqlite3_column_text(statement, column)) }
                func bytes(_ column: Int32) -> UInt64? {
                    sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : UInt64(sqlite3_column_int64(statement, column))
                }
                expected.append(.init(groupKey: text(0), displayName: text(1), explanation: text(2),
                    category: try XCTUnwrap(ProcessCategory(rawValue: text(3))),
                    cpuPercent: sqlite3_column_double(statement, 4), residentBytes: try XCTUnwrap(bytes(5)),
                    processCount: Int(sqlite3_column_int(statement, 6)), residentRSSBytes: bytes(7),
                    physicalFootprintBytes: bytes(8)))
            }
            return expected
        }

        let start = Date(timeIntervalSince1970: 100), end = Date(timeIntervalSince1970: 104)
        for order in [ProcessHistorySort.cpu, .memory] {
            for limit in [0, 3, 16] {
                let actual = try await store.loadTopProcessGroups(since: start, until: end, sortBy: order, limit: limit)
                let expected = try reference(order, limit: limit)
                XCTAssertEqual(actual, expected)
                XCTAssertEqual(actual.map { Data($0.groupKey.utf8) }, expected.map { Data($0.groupKey.utf8) })
            }
        }
        let empty = try await store.loadTopProcessGroups(since: end, until: start)
        XCTAssertTrue(empty.isEmpty)
    }

    func testCancelledDashboardReadsLeaveWriterAndFutureReadsUsable() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let checks: [() async throws -> Void] = [
            { _ = try await store.loadTopProcessGroups(since: now, until: now) },
            { _ = try await store.loadTaskMarkers(since: now, until: now) },
            { _ = try await store.loadSystemHistory(since: now, until: now, maxPoints: 720) },
            { _ = try await store.loadUsageReport(since: now, until: now) }
        ]
        for check in checks {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await check()
            }
            do {
                try await task.value
                XCTFail("Expected cancellation even when the query would have no results")
            } catch is CancellationError {}
        }
        try await store.addSystemSample(.fixture(at: now, cpu: 77))
        let points = try await store.loadSystemHistory(since: now, until: now, maxPoints: 1)
        XCTAssertEqual(points.first?.cpuPercent, 77)
    }

    func testPurgeAndCacheReleasePreserveWALReadersAndSkipEmptyTruncate() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        try await store.addSystemSample(.fixture(at: now, cpu: 33))
        let wal = fixture.databaseURL.path + "-wal"
        func walSize() throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: wal)[.size] as? NSNumber).intValue
        }
        let initial = try walSize()
        XCTAssertGreaterThan(initial, 0)
        try await store.purge(olderThan: now)
        XCTAssertEqual(try walSize(), initial)

        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(fixture.databaseURL.path, &connection, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        let reader = try XCTUnwrap(connection)
        defer { sqlite3_close(reader) }
        XCTAssertEqual(sqlite3_exec(reader, "BEGIN; SELECT * FROM system_samples;", nil, nil, nil), SQLITE_OK)
        try await store.purge(olderThan: now.addingTimeInterval(1))
        try await store.releaseCachedPages()
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(reader, "SELECT COUNT(*) FROM system_samples;", -1, &statement, nil), SQLITE_OK)
        let rows = try XCTUnwrap(statement)
        defer { sqlite3_finalize(rows) }
        XCTAssertEqual(sqlite3_step(rows), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(rows, 0), 1, "existing reader retains its snapshot")
        XCTAssertEqual(sqlite3_step(rows), SQLITE_DONE)
        XCTAssertEqual(sqlite3_exec(reader, "COMMIT;", nil, nil, nil), SQLITE_OK)
        try await store.checkpointAndTruncate()
        XCTAssertEqual(try walSize(), 0)
        let remaining = try await store.loadSystemHistory(since: now, until: now, maxPoints: 1)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testStoresUsageAndBuildsDailyBatteryReport() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = Date(timeIntervalSince1970: 2_000_073_600)
        let yesterday = today.addingTimeInterval(-86_400)

        let active = BatterySessionRecord(
            id: "battery-active",
            startedAt: today,
            endedAt: nil,
            lastObservedAt: today.addingTimeInterval(7_200),
            startPercent: 100,
            endPercent: 80,
            awakeSeconds: 7_200,
            startBoundaryKnown: true,
            endBoundaryKnown: false
        )
        let completed = BatterySessionRecord(
            id: "battery-completed",
            startedAt: yesterday,
            endedAt: yesterday.addingTimeInterval(18_000),
            lastObservedAt: yesterday.addingTimeInterval(18_000),
            startPercent: 100,
            endPercent: 50,
            awakeSeconds: 18_000,
            startBoundaryKnown: true,
            endBoundaryKnown: true
        )
        let batch = UsagePersistenceBatch(
            completedUsageSegments: [
                UsageSegmentRecord(
                    id: "usage-yesterday",
                    startedAt: yesterday,
                    endedAt: yesterday.addingTimeInterval(3_600),
                    awakeSeconds: 3_600,
                    batteryAwakeSeconds: 1_800
                )
            ],
            currentUsageSegment: UsageSegmentRecord(
                id: "usage-today",
                startedAt: today,
                endedAt: today.addingTimeInterval(7_200),
                awakeSeconds: 7_200,
                batteryAwakeSeconds: 7_200
            ),
            completedBatterySessions: [completed],
            activeBatterySession: active
        )

        try await store.saveUsageBatch(batch)
        let report = try await store.loadUsageReport(
            since: yesterday,
            until: today.addingTimeInterval(8_000),
            calendar: calendar
        )

        XCTAssertEqual(report.daily.count, 2)
        XCTAssertEqual(report.daily[0].awakeSeconds, 3_600, accuracy: 0.001)
        XCTAssertEqual(report.daily[1].awakeSeconds, 7_200, accuracy: 0.001)
        XCTAssertEqual(report.todayBatteryAwakeSeconds, 7_200, accuracy: 0.001)
        XCTAssertEqual(report.currentBatterySession?.id, "battery-active")
        XCTAssertEqual(report.latestBatterySession?.id, "battery-active")
        XCTAssertEqual(report.fullChargeEstimate?.sessionCount, 2)
        XCTAssertEqual(report.fullChargeEstimate?.seconds ?? 0, 36_000, accuracy: 0.001)
    }

    func testRecentInvalidBatterySessionsDoNotHideOlderEstimateCandidates() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let validSessions = [
            BatterySessionRecord(
                id: "valid-1",
                startedAt: start,
                endedAt: start.addingTimeInterval(18_000),
                lastObservedAt: start.addingTimeInterval(18_000),
                startPercent: 100,
                endPercent: 50,
                awakeSeconds: 18_000,
                startBoundaryKnown: true,
                endBoundaryKnown: true
            ),
            BatterySessionRecord(
                id: "valid-2",
                startedAt: start.addingTimeInterval(86_400),
                endedAt: start.addingTimeInterval(86_400 + 10_800),
                lastObservedAt: start.addingTimeInterval(86_400 + 10_800),
                startPercent: 90,
                endPercent: 60,
                awakeSeconds: 10_800,
                startBoundaryKnown: true,
                endBoundaryKnown: true
            )
        ]
        let invalidSessions = (0..<13).map { index in
            let sessionStart = start.addingTimeInterval(Double(index + 2) * 86_400)
            return BatterySessionRecord(
                id: "invalid-\(index)",
                startedAt: sessionStart,
                endedAt: sessionStart.addingTimeInterval(1_800),
                lastObservedAt: sessionStart.addingTimeInterval(1_800),
                startPercent: 80,
                endPercent: 75,
                awakeSeconds: 1_800,
                startBoundaryKnown: true,
                endBoundaryKnown: true
            )
        }
        let batch = UsagePersistenceBatch(
            completedUsageSegments: [],
            currentUsageSegment: nil,
            completedBatterySessions: validSessions + invalidSessions,
            activeBatterySession: nil
        )

        try await store.saveUsageBatch(batch)
        let report = try await store.loadUsageReport(
            since: start,
            until: start.addingTimeInterval(20 * 86_400)
        )

        XCTAssertEqual(report.fullChargeEstimate?.sessionCount, 2)
        XCTAssertEqual(report.fullChargeEstimate?.seconds ?? 0, 36_000, accuracy: 0.001)
    }

    func testBatteryStartBoundaryInvalidationPersistsAcrossReload() async throws {
        let fixture = try TemporaryHistoryFixture(self)
        let store = try HistoryStore(url: fixture.databaseURL)
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let known = BatterySessionRecord(
            id: "restored-session",
            startedAt: start,
            endedAt: nil,
            lastObservedAt: start.addingTimeInterval(3_600),
            startPercent: 100,
            endPercent: 90,
            awakeSeconds: 3_600,
            startBoundaryKnown: true,
            endBoundaryKnown: false
        )
        let invalidated = BatterySessionRecord(
            id: known.id,
            startedAt: known.startedAt,
            endedAt: nil,
            lastObservedAt: start.addingTimeInterval(3_700),
            startPercent: known.startPercent,
            endPercent: 89,
            awakeSeconds: 3_601,
            startBoundaryKnown: false,
            endBoundaryKnown: false
        )

        try await store.saveUsageBatch(
            UsagePersistenceBatch(
                completedUsageSegments: [],
                currentUsageSegment: nil,
                completedBatterySessions: [],
                activeBatterySession: known
            )
        )
        try await store.saveUsageBatch(
            UsagePersistenceBatch(
                completedUsageSegments: [],
                currentUsageSegment: nil,
                completedBatterySessions: [],
                activeBatterySession: invalidated
            )
        )

        let restored = try await store.loadActiveBatterySession()
        XCTAssertFalse(try XCTUnwrap(restored).startBoundaryKnown)
    }
}

private struct TemporaryHistoryFixture {
    let databaseURL: URL

    init(_ test: XCTestCase) throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PurrCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        test.addTeardownBlock { try FileManager.default.removeItem(at: directoryURL) }
        databaseURL = directoryURL.appendingPathComponent("history.sqlite3")
    }
}

private extension SystemSnapshot {
    static func fixture(
        at date: Date,
        cpu: Double,
        memory: UInt64 = 8_000,
        swap: UInt64 = 0,
        pressure: MemoryPressureLevel = .normal,
        download: Double = 100,
        upload: Double = 50,
        diskRead: Double = 200,
        diskWrite: Double = 75,
        availability: MetricAvailability = .init()
    ) -> SystemSnapshot {
        SystemSnapshot(
            timestamp: date,
            cpuPercent: cpu,
            memory: MemorySnapshot(totalBytes: 16_000, usedBytes: memory, appBytes: 4_000, wiredBytes: 1_000, compressedBytes: 1_000, cachedBytes: 2_000, swapUsedBytes: swap, pressure: pressure),
            network: ThroughputSnapshot(downloadBytesPerSecond: download, uploadBytesPerSecond: upload),
            disk: ThroughputSnapshot(downloadBytesPerSecond: diskRead, uploadBytesPerSecond: diskWrite),
            thermalState: .nominal,
            processes: [],
            availability: availability
        )
    }
}

private func createLegacyDatabase(at url: URL, timestamp: Date) throws {
    var database: OpaquePointer?
    guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
        throw NSError(domain: "HistoryStoreTests", code: 1)
    }
    defer { sqlite3_close(database) }

    let sql = """
    CREATE TABLE system_samples (
        timestamp REAL PRIMARY KEY,
        cpu_percent REAL NOT NULL,
        memory_used_bytes INTEGER NOT NULL,
        network_download_bps REAL NOT NULL,
        network_upload_bps REAL NOT NULL,
        disk_read_bps REAL NOT NULL,
        disk_write_bps REAL NOT NULL,
        thermal_state TEXT NOT NULL
    );
    INSERT INTO system_samples VALUES (
        \(timestamp.timeIntervalSince1970), 42, 8000, 100, 50, 200, 75, 'nominal'
    );
    PRAGMA user_version = 0;
    """

    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(
            domain: "HistoryStoreTests",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))]
        )
    }
}

private func createV1Database(at url: URL, timestamp: Date) throws {
    var database: OpaquePointer?
    guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
        throw NSError(domain: "HistoryStoreTests", code: 3)
    }
    defer { sqlite3_close(database) }

    let sql = """
    CREATE TABLE system_samples (
        timestamp REAL PRIMARY KEY,
        cpu_percent REAL NOT NULL,
        memory_used_bytes INTEGER NOT NULL,
        network_download_bps REAL NOT NULL,
        network_upload_bps REAL NOT NULL,
        disk_read_bps REAL NOT NULL,
        disk_write_bps REAL NOT NULL,
        thermal_state TEXT NOT NULL
    );
    INSERT INTO system_samples VALUES (
        \(timestamp.timeIntervalSince1970), 33, 9000, 100, 50, 200, 75, 'nominal'
    );
    PRAGMA user_version = 1;
    """

    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(
            domain: "HistoryStoreTests",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))]
        )
    }
}
