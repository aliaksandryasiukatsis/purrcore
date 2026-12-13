import XCTest
@testable import PurrCoreCore

final class SystemSamplerTests: XCTestCase {
    func testFailedCPUReadResetsBothTickSourcesAndPerCoreRecoversImmediately() async {
        let sampler = SystemSampler()
        func ticks(_ user: UInt64, _ idle: UInt64) -> SystemSampler.CPUTicks {
            .init(user: user, system: 0, idle: idle, nice: 0)
        }
        _ = await sampler.cpuUsage(perCore: [ticks(0, 0)], legacy: nil)
        let success = await sampler.cpuUsage(perCore: [ticks(1, 3)], legacy: nil)
        XCTAssertEqual(success?.total, 25)
        let failed = await sampler.cpuUsage(perCore: nil, legacy: nil)
        XCTAssertNil(failed)
        let recovered = await sampler.cpuUsage(perCore: [ticks(90_000, 10_000)], legacy: nil)
        XCTAssertNil(recovered)
        let normal = await sampler.cpuUsage(perCore: [ticks(90_003, 10_001)], legacy: nil)
        XCTAssertEqual(normal?.perCore, [75])
        XCTAssertEqual(normal?.total, 75)

        let legacy = await sampler.cpuUsage(perCore: nil, legacy: ticks(3, 3))
        XCTAssertNil(legacy)
        let legacyNormal = await sampler.cpuUsage(perCore: nil, legacy: ticks(5, 5))
        XCTAssertEqual(legacyNormal?.total, 50)
        _ = await sampler.cpuUsage(perCore: nil, legacy: nil)
        let legacyRecovery = await sampler.cpuUsage(perCore: nil, legacy: ticks(20_000, 5))
        XCTAssertNil(legacyRecovery)
        let idle = await sampler.cpuUsage(perCore: nil, legacy: ticks(20_000, 10))
        XCTAssertEqual(idle?.total, 0)
        let unchanged = await sampler.cpuUsage(perCore: nil, legacy: ticks(20_000, 10))
        XCTAssertNil(unchanged)
    }

    func testNetworkRecoveryAndLegacySwitchNeverMixCounterWidths() async {
        let sampler = SystemSampler()
        let zero = await sampler.networkUsage(totals: (0, 0), legacy: true, timestamp: 1)
        XCTAssertNil(zero)
        let failed = await sampler.networkUsage(totals: nil, legacy: true, timestamp: 2)
        XCTAssertNil(failed)
        let recovered = await sampler.networkUsage(totals: (40_000, 20_000), legacy: true, timestamp: 3)
        XCTAssertNil(recovered)
        let normal = await sampler.networkUsage(totals: (40_100, 20_200), legacy: true, timestamp: 4)
        XCTAssertEqual(normal, .init(downloadBytesPerSecond: 100, uploadBytesPerSecond: 200))
        let wide = await sampler.networkUsage(totals: (1 << 35, 1 << 36), legacy: false, timestamp: 5)
        XCTAssertNil(wide)
    }

    func testSustainedStreakCountsOnlyValidContinuousObservations() {
        var streak = SustainedLoadStreak()
        let start = Date(timeIntervalSince1970: 10_000)
        for second in stride(from: 0, through: 120, by: 5) {
            streak.observe(true, at: start.addingTimeInterval(Double(second)))
        }
        XCTAssertEqual(streak.duration, 120)
        streak.observe(true, at: start.addingTimeInterval(125.1))
        XCTAssertEqual(streak.duration, 0)
        streak.observe(true, at: start.addingTimeInterval(126.1))
        XCTAssertEqual(streak.duration, 1, accuracy: 0.001)
        streak.observe(false, at: start.addingTimeInterval(127))
        XCTAssertEqual(streak.duration, 0)
    }

    func testSamplingGapAndSleepResetCPUContinuityButKeepAlertCooldowns() {
        let start = Date(timeIntervalSince1970: 1_000)
        var tracker = SmartAlertTracker()
        func evaluate(_ second: Int, valid: Bool = true) -> [SmartAlertKind] {
            let now = start.addingTimeInterval(Double(second))
            let sample = SystemSnapshot(
                timestamp: now, cpuPercent: 95, memory: .init(
                    totalBytes: 100, usedBytes: 90, appBytes: 70, wiredBytes: 10, compressedBytes: 10,
                    cachedBytes: 0, swapUsedBytes: 0, pressure: .critical
                ),
                network: .zero, disk: .zero, thermalState: .nominal, processes: [],
                availability: .init(cpu: valid, memory: valid)
            )
            return tracker.evaluate(snapshot: sample, ssd: nil, now: now).map(\.kind)
        }
        XCTAssertTrue(evaluate(0, valid: false).isEmpty)
        XCTAssertEqual(evaluate(1), [.criticalMemory])
        for second in stride(from: 6, through: 176, by: 5) { XCTAssertTrue(evaluate(second).isEmpty) }
        // Six seconds unobserved: the previous 175 seconds do not count.
        for second in stride(from: 182, through: 357, by: 5) { XCTAssertTrue(evaluate(second).isEmpty) }
        tracker.resetSustainedStreaks()
        for second in stride(from: 358, through: 533, by: 5) { XCTAssertTrue(evaluate(second).isEmpty) }
        XCTAssertEqual(evaluate(538), [.sustainedHighCPU])
        tracker.resetSustainedStreaks()
        for second in stride(from: 539, through: 719, by: 5) { XCTAssertTrue(evaluate(second).isEmpty) }
    }

    func testMixedProcessCountersNeverAddFootprintToRSS() {
        var group = SystemSampler.ProcessMemory(rss: 100, footprint: 50)
        group.add(.init(rss: 90, footprint: 30))
        XCTAssertEqual(group.rss, 190)
        XCTAssertEqual(group.footprint, 80)
        XCTAssertEqual(group.rankingBytes, 80)
        group.add(.init(rss: 60, footprint: nil))
        group.add(.init(rss: 20, footprint: 5))
        XCTAssertEqual(group.rss, 270)
        XCTAssertNil(group.footprint)
        XCTAssertEqual(group.rankingBytes, 270)
    }

    func testSamplesLiveMacMetricsAndProcesses() async {
        let sampler = SystemSampler()
        let baseline = await sampler.sample(includeProcesses: true, processBaselineOnly: true)
        XCTAssertTrue(baseline.processes.isEmpty)
        try? await Task.sleep(nanoseconds: 1_100_000_000)

        let sample = await sampler.sample(includeProcesses: true)

        XCTAssertGreaterThan(sample.memory.totalBytes, 0)
        XCTAssertLessThanOrEqual(sample.memory.usedBytes, sample.memory.totalBytes)
        XCTAssertTrue((0...100).contains(sample.cpuPercent))
        XCTAssertGreaterThanOrEqual(sample.coreCount, 1)
        XCTAssertEqual(sample.perCoreCPU.count, sample.coreCount)
        XCTAssertTrue(sample.perCoreCPU.allSatisfy { (0...100).contains($0) })
        XCTAssertGreaterThan(sample.processes.count, 0)
        XCTAssertGreaterThan(sample.processes.map(\.residentBytes).max() ?? 0, 0)
        // Even the test runner has accumulated work since its counter was read.
        // A missing baseline would instead force all first full samples to zero.
        XCTAssertTrue(sample.processes.contains { $0.cpuPercent > 0 })
    }

    func testProcessCPUShareConvertsMachTimebaseAndNormalizesAcrossCores() {
        // Apple Silicon 24 MHz clock: numer = 125, denom = 3 => 24_000_000 ticks = 1.0 CPU second.
        let appleSiliconOneCoreOfTen = SystemSampler.cpuSharePercent(
            deltaMachTicks: 24_000_000,
            elapsedSeconds: 1.0,
            timebaseNumer: 125,
            timebaseDenom: 3,
            coreCount: 10
        )
        XCTAssertEqual(appleSiliconOneCoreOfTen, 10.0, accuracy: 0.001)

        let appleSiliconFiveCoresOfTen = SystemSampler.cpuSharePercent(
            deltaMachTicks: 120_000_000,
            elapsedSeconds: 1.0,
            timebaseNumer: 125,
            timebaseDenom: 3,
            coreCount: 10
        )
        XCTAssertEqual(appleSiliconFiveCoresOfTen, 50.0, accuracy: 0.001)

        // Intel 1 GHz clock: numer = 1, denom = 1 => 1_000_000_000 ticks = 1.0 CPU second.
        let intelOneCoreOfEight = SystemSampler.cpuSharePercent(
            deltaMachTicks: 1_000_000_000,
            elapsedSeconds: 1.0,
            timebaseNumer: 1,
            timebaseDenom: 1,
            coreCount: 8
        )
        XCTAssertEqual(intelOneCoreOfEight, 12.5, accuracy: 0.001)

        let group = ProcessGroupSample(
            groupKey: "app:test",
            displayName: "Test",
            explanation: "основной процесс",
            category: .development,
            cpuPercent: 50.0,
            residentBytes: 1_000,
            processCount: 1
        )
        XCTAssertEqual(group.equivalentCores(totalCores: 10), 5.0, accuracy: 0.001)
    }

    func testActivityMonitorMemoryBreakdownAndKernelPressure() {
        let pageSize: UInt64 = 16_384
        let gb: UInt64 = 1_073_741_824
        let total = 16 * gb
        let internalPages = (8 * gb) / pageSize
        let purgeablePages = (1 * gb) / pageSize
        let externalPages = (3 * gb) / pageSize
        let wiredPages = (2 * gb) / pageSize
        let compressedPages = (3 * gb) / pageSize
        let freePages = (1 * gb) / pageSize
        let inactivePages = (2 * gb) / pageSize

        let warning = SystemSampler.memoryBreakdown(
            totalBytes: total,
            pageSize: pageSize,
            internalPages: internalPages,
            externalPages: externalPages,
            purgeablePages: purgeablePages,
            wiredPages: wiredPages,
            compressedPages: compressedPages,
            freePages: freePages,
            inactivePages: inactivePages,
            kernelPressureLevel: 2,
            swapUsedBytes: 8 * gb
        )
        XCTAssertEqual(warning.appBytes, 7 * gb)
        XCTAssertEqual(warning.wiredBytes, 2 * gb)
        XCTAssertEqual(warning.compressedBytes, 3 * gb)
        XCTAssertEqual(warning.usedBytes, 12 * gb)
        XCTAssertEqual(warning.cachedBytes, 4 * gb)
        XCTAssertEqual(warning.pressure, .warning)

        let critical = SystemSampler.memoryBreakdown(
            totalBytes: total,
            pageSize: pageSize,
            internalPages: internalPages,
            externalPages: externalPages,
            purgeablePages: purgeablePages,
            wiredPages: wiredPages,
            compressedPages: compressedPages,
            freePages: freePages,
            inactivePages: inactivePages,
            kernelPressureLevel: 4,
            swapUsedBytes: 0
        )
        XCTAssertEqual(critical.pressure, .critical)

        let normal = SystemSampler.memoryBreakdown(
            totalBytes: total,
            pageSize: pageSize,
            internalPages: internalPages,
            externalPages: externalPages,
            purgeablePages: purgeablePages,
            wiredPages: wiredPages,
            compressedPages: compressedPages,
            freePages: freePages,
            inactivePages: inactivePages,
            kernelPressureLevel: 1,
            swapUsedBytes: 0
        )
        XCTAssertEqual(normal.pressure, .normal)
    }
}
