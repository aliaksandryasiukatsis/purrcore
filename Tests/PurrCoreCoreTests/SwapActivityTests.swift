import Darwin
import XCTest
@testable import PurrCoreCore

final class SwapActivityTests: XCTestCase {
    func testExactDeltaHandlesLargeCountersPageSizesAndRollback() throws {
        let base = UInt64(1) << 54
        let before = SwapPageCounters(swapins: base, swapouts: base + 1)
        let after = SwapPageCounters(swapins: base + 3, swapouts: base + 8)
        for size: UInt64 in [4096, 16384] {
            let bytes = try XCTUnwrap(after.delta(since: before, pageSize: size))
            XCTAssertEqual(bytes.inBytes, 3 * size)
            XCTAssertEqual(bytes.outBytes, 7 * size)
        }
        XCTAssertNil(before.delta(since: after))
        XCTAssertNil(after.delta(since: before, pageSize: 0))
        XCTAssertNil(SwapPageCounters(swapins: .max, swapouts: .max).delta(since: before))
        XCTAssertNil(SwapPageCounters(swapins: base + 3, swapouts: base).delta(since: before))
    }

    func testLiveRatesCumulativeTrafficAndIdleAllocatedSwap() {
        var tracker = SwapActivityTracker()
        var memory = MemorySnapshot(totalBytes: 8000, usedBytes: 6000, appBytes: 100, wiredBytes: 100,
                                    compressedBytes: 50, cachedBytes: 1000, swapUsedBytes: 4096, pressure: .normal)
        tracker.update(&memory, counters: .init(swapins: 20, swapouts: 41), timestamp: 1, pageSize: 4096)
        XCTAssertFalse(memory.hasSwapRate)
        XCTAssertEqual(memory.swapInBytes, 0)
        tracker.update(&memory, counters: .init(swapins: 23, swapouts: 46), timestamp: 3, pageSize: 4096)
        XCTAssertTrue(memory.hasSwapRate)
        XCTAssertEqual(memory.swapInBytesPerSecond, 6144)
        XCTAssertEqual(memory.swapOutBytesPerSecond, 10240)
        tracker.update(&memory, counters: .init(swapins: 24, swapouts: 46), timestamp: 3.5, pageSize: 4096)
        XCTAssertEqual(memory.swapInBytesPerSecond, 8192)
        tracker.update(&memory, counters: .init(swapins: 24, swapouts: 46), timestamp: 5, pageSize: 4096)
        XCTAssertTrue(memory.hasSwapRate)
        XCTAssertEqual(memory.swapInBytesPerSecond, 0)
        XCTAssertEqual(memory.swapOutBytesPerSecond, 0)
        XCTAssertEqual(memory.swapInBytes, 16384)
        XCTAssertEqual(memory.swapOutBytes, 20480)
        XCTAssertEqual(memory.swapUsedBytes, 4096)
    }

    func testFailureResetAndNonPositiveIntervalNeverProduceSpikes() {
        var tracker = SwapActivityTracker(), memory = SystemSnapshot.empty.memory
        func observe(_ time: Double, _ pages: UInt64?) {
            tracker.update(&memory, counters: pages.map { .init(swapins: $0, swapouts: $0) }, timestamp: time, pageSize: 4096)
        }
        observe(1, 3); observe(2, 5); observe(3, nil)
        XCTAssertFalse(memory.hasSwapRate)
        XCTAssertEqual(memory.swapInBytesPerSecond, 0)
        observe(4, 400)
        XCTAssertFalse(memory.hasSwapRate)
        XCTAssertEqual(memory.swapInBytes, 397 * 4096)
        observe(5, 401)
        XCTAssertEqual(memory.swapOutBytesPerSecond, 4096)
        XCTAssertEqual(memory.swapOutBytes, 398 * 4096)
        observe(6, 10)
        XCTAssertFalse(memory.hasSwapRate)
        observe(6, 12)
        XCTAssertFalse(memory.hasSwapRate)
        observe(7, 14)
        XCTAssertEqual(memory.swapInBytesPerSecond, 8192)
        XCTAssertEqual(memory.swapInBytes, 402 * 4096)
    }

    func testSleepGapKeepsCumulativeDeltaWithoutPretendingItIsLive() {
        var tracker = SwapActivityTracker(), memory = SystemSnapshot.empty.memory
        tracker.update(&memory, counters: .init(swapins: 20, swapouts: 8), timestamp: 1, pageSize: 4096)
        tracker.update(&memory, counters: .init(swapins: 40, swapouts: 15), timestamp: 600, pageSize: 4096)
        XCTAssertFalse(memory.hasSwapRate)
        XCTAssertEqual(memory.swapInBytes, 20 * 4096)
        XCTAssertEqual(memory.swapOutBytes, 7 * 4096)
        tracker.update(&memory, counters: .init(swapins: 41, swapouts: 15), timestamp: 601, pageSize: 4096)
        XCTAssertTrue(memory.hasSwapRate)
        XCTAssertEqual(memory.swapInBytesPerSecond, 4096)
        XCTAssertEqual(memory.swapOutBytesPerSecond, 0)
    }

    func testLegacySnapshotDecodingAndRoundTrip() throws {
        let legacy = Data(#"{"totalBytes":10,"usedBytes":6,"appBytes":1,"wiredBytes":2,"compressedBytes":3,"cachedBytes":4,"swapUsedBytes":5,"pressure":"warning"}"#.utf8)
        let decoded = try JSONDecoder().decode(MemorySnapshot.self, from: legacy)
        XCTAssertEqual(decoded, MemorySnapshot(totalBytes: 10, usedBytes: 6, appBytes: 1, wiredBytes: 2,
            compressedBytes: 3, cachedBytes: 4, swapUsedBytes: 5, pressure: .warning))
        XCTAssertFalse(decoded.hasSwapRate)
        XCTAssertEqual(decoded.swapOutBytesPerSecond, 0)
        XCTAssertEqual(decoded.swapInBytes, 0)
        let current = MemorySnapshot(totalBytes: 10, usedBytes: 6, appBytes: 1, wiredBytes: 2, compressedBytes: 3,
            cachedBytes: 4, swapUsedBytes: 5, pressure: .warning, swapInBytesPerSecond: 32.5,
            swapOutBytesPerSecond: 79, swapInBytes: 1000, swapOutBytes: 2000, hasSwapRate: true)
        XCTAssertEqual(try JSONDecoder().decode(MemorySnapshot.self, from: JSONEncoder().encode(current)), current)
        XCTAssertThrowsError(try JSONDecoder().decode(MemorySnapshot.self, from: Data("{}".utf8)))
    }

    func testKernelSamplingPrimesThenMeasuresWithoutProcessDetail() async throws {
        let sampler = SystemSampler()
        let before = try XCTUnwrap(SwapPageCounters.read())
        let first = await sampler.sample(includeProcesses: false)
        let next = await sampler.sample(includeProcesses: false)
        XCTAssertTrue(first.availability.memory)
        XCTAssertFalse(first.memory.hasSwapRate)
        XCTAssertTrue(next.memory.hasSwapRate)
        let after = try XCTUnwrap(SwapPageCounters.read())
        let enclosing = try XCTUnwrap(after.delta(since: before))
        XCTAssertLessThanOrEqual(next.memory.swapInBytes, enclosing.inBytes)
        XCTAssertLessThanOrEqual(next.memory.swapOutBytes, enclosing.outBytes)
    }
}
