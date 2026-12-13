import XCTest
@testable import PurrCoreCore

final class MonitorDemandTests: XCTestCase {
    func testOnlyVisibleConsumersRequestHistory() {
        var demand = MonitorDemand()
        XCTAssertTrue(demand.reads.isEmpty)
        demand.section = .overview
        XCTAssertTrue(demand.reads.isEmpty)
        demand.dashboardVisible = true
        XCTAssertEqual(demand.reads, [.charts, .usage])
        demand.section = .cpu
        XCTAssertEqual(demand.reads, [.charts])
        demand.historical = true
        XCTAssertEqual(demand.reads, [.charts, .historicalCPU])
        demand.section = .memory
        XCTAssertEqual(demand.reads, [.charts])
        demand.historical = true
        XCTAssertEqual(demand.reads, [.charts, .historicalMemory])
        demand.section = .tasks
        XCTAssertEqual(demand.reads, [.charts, .taskMarkers])
        demand.section = .usage
        XCTAssertEqual(demand.reads, [.usage])
        for section in [DashboardSection.disk, .network] {
            demand.section = section
            XCTAssertEqual(demand.reads, [.charts])
        }
        demand.section = .services
        XCTAssertTrue(demand.reads.isEmpty)
        XCTAssertFalse(demand.hardwareVisible)
        demand.section = .hardware
        XCTAssertTrue(demand.hardwareVisible)
        XCTAssertTrue(demand.reads.isEmpty)
        demand.dashboardVisible = false
        demand.popover = true
        demand.settings = true
        XCTAssertFalse(demand.hardwareVisible)
        XCTAssertEqual(demand.reads, [.usage, .databaseSize])
    }

    func testRangeChangeAndCloseRejectLateResultsWithoutInvalidatingSharedUsage() throws {
        var requests = HistoryRequests()
        let overview: Set<MonitorDemand.Read> = [.charts, .usage]
        XCTAssertEqual(requests.update(overview), overview)
        let usage = try XCTUnwrap(requests.revision(.usage))
        let charts = try XCTUnwrap(requests.revision(.charts))
        XCTAssertTrue(requests.update(overview).isEmpty)
        XCTAssertEqual(requests.update(overview, refresh: [.charts, .taskMarkers]), [.charts])
        let replacement = try XCTUnwrap(requests.revision(.charts))
        XCTAssertNotEqual(charts, replacement)
        XCTAssertEqual(requests.update([.charts, .historicalCPU, .usage]), [.historicalCPU])
        let cpu = try XCTUnwrap(requests.revision(.historicalCPU))
        XCTAssertEqual(requests.update([.usage]), [.charts, .historicalCPU])
        XCTAssertNil(requests.revision(.charts))
        XCTAssertNil(requests.revision(.historicalCPU))
        XCTAssertEqual(requests.revision(.usage), usage)
        _ = requests.update([.charts, .historicalCPU, .usage])
        XCTAssertNotEqual(requests.revision(.charts), replacement)
        XCTAssertNotEqual(requests.revision(.historicalCPU), cpu)
        _ = requests.update([])
        XCTAssertTrue(MonitorDemand.Read.allCases.allSatisfy { requests.revision($0) == nil })
    }

    func testSSDCoalescesAppearancesAndQueuesOnlyOneManualRefresh() {
        var gate = SSDRefreshGate()
        XCTAssertFalse(gate.start(stale: false, manual: false))
        XCTAssertTrue(gate.start(stale: true, manual: false))
        XCTAssertFalse(gate.start(stale: true, manual: false))
        XCTAssertFalse(gate.finish().refresh)
        XCTAssertTrue(gate.start(stale: false, manual: true))
        for _ in 1...3 { XCTAssertFalse(gate.start(stale: false, manual: true)) }
        let completed = gate.finish()
        XCTAssertTrue(completed.publish)
        XCTAssertTrue(completed.refresh)
        XCTAssertTrue(gate.start(stale: false, manual: false))
        XCTAssertFalse(gate.finish().refresh)
        XCTAssertFalse(gate.start(stale: false, manual: false))
    }

    func testHotPlugDuringProbeDiscardsStaleResultsAndSurvivesClose() {
        var gate = SSDRefreshGate()
        XCTAssertTrue(gate.start(stale: true, manual: false))
        gate.invalidate()
        XCTAssertFalse(gate.start(stale: false, manual: false))
        let completed = gate.finish()
        XCTAssertFalse(completed.publish)
        XCTAssertTrue(completed.refresh)
        // No consumer remains. A later appearance must still see the invalidation.
        XCTAssertTrue(gate.start(stale: false, manual: false))
        XCTAssertTrue(gate.finish().publish)
        XCTAssertFalse(gate.start(stale: false, manual: false))
    }

    func testClosedLaunchSeedsCountersAndDefersPeriodicProcessScansUntilNeeded() {
        for (interval, cadence) in [(1, 5), (5, 5), (10, 10), (15, 15), (60, 15)] {
            for tick in 0...60 {
                let closed = ProcessSamplingSchedule(tick: tick, interval: interval, needsLeaders: false, forced: false)
                XCTAssertEqual(closed.baselineOnly, tick == 0)
                XCTAssertEqual(closed.includeProcesses, tick <= 1)

                let active = ProcessSamplingSchedule(tick: tick, interval: interval, needsLeaders: true, forced: false)
                XCTAssertFalse(active.baselineOnly)
                XCTAssertEqual(active.includeProcesses, tick <= 1 || tick.isMultiple(of: cadence))
            }
        }
        XCTAssertTrue(ProcessSamplingSchedule(tick: 3, interval: 15, needsLeaders: false, forced: true).includeProcesses)
    }

    func testReadFailuresAreScopedToTheConsumerAndClearedOnClose() {
        var requests = HistoryRequests()
        _ = requests.update([.usage, .charts, .taskMarkers])
        requests[errorFor: .charts] = "Chart query failed"
        XCTAssertNil(requests[errorFor: .usage])
        XCTAssertNil(requests[errorFor: .taskMarkers])
        requests[errorFor: .usage] = "Usage query failed"
        requests[errorFor: .charts] = nil
        XCTAssertEqual(requests[errorFor: .usage], "Usage query failed")
        requests[errorFor: .charts] = "Chart query failed again"
        _ = requests.update([.usage])
        requests[errorFor: .charts] = "Late error"
        _ = requests.update([.usage, .charts])
        XCTAssertNil(requests[errorFor: .charts])
        XCTAssertEqual(requests[errorFor: .usage], "Usage query failed")
    }

    func testHardwareFocusSurvivesTimestampedEmptyTopologyUntilSelection() {
        var pending: HardwareFocusArea? = .ports
        let empty = HardwareSnapshot(capturedAt: .now, displays: [], ports: [], peripherals: [],
                                     builtInPower: .unavailable, externalPlug: nil)
        for snapshot in [HardwareSnapshot.empty, empty] {
            XCTAssertNil(HardwareSelection.initial(in: snapshot, consuming: &pending))
            XCTAssertEqual(pending, .ports)
        }
        let port = USBCPortInspection(id: "usb", name: "USB-C", portKind: .usbC, portNumber: 1,
                                      isConnected: true, plugOrientation: nil, activeTransports: [],
                                      activeCable: nil, opticalCable: nil, dpMode: .none, dpLinkSummary: nil,
                                      dpDisplayName: nil, emarker: nil, connectedDeviceNames: [])
        let ready = HardwareSnapshot(capturedAt: .now, displays: [], ports: [port], peripherals: [],
                                     builtInPower: .unavailable, externalPlug: nil)
        XCTAssertEqual(HardwareSelection.initial(in: ready, consuming: &pending), .port("usb"))
        XCTAssertNil(pending)
    }

    func testChartSegmentsBreakAtUnavailableReadingsButNotValidZeroes() {
        let history = (0..<6).map { i in
            let valid = i != 1 && i != 4
            return HistoryPoint(timestamp: Date(timeIntervalSince1970: Double(i)), cpuPercent: 0,
                                gpuPercent: valid ? 0 : nil, memoryUsedBytes: 0, swapUsedBytes: 0,
                                networkDownloadBytesPerSecond: 0, networkUploadBytesPerSecond: 0,
                                diskReadBytesPerSecond: 0, diskWriteBytesPerSecond: 0,
                                availability: .init(cpu: valid, memory: valid, network: valid, disk: valid, swap: true))
        }
        let series = HistorySeries(history)
        for trace in [series.cpu, series.gpu, series.memory, series.network, series.disk] {
            XCTAssertEqual(trace.points.map(\.segment), [0, 1, 1, 3])
            XCTAssertEqual(trace.isolatedPoints.map(\.timestamp), [history[0].timestamp, history[5].timestamp])
        }
        XCTAssertEqual(series.swap.points.map(\.segment), Array(repeating: 0, count: 6))
        XCTAssertTrue(series.swap.isolatedPoints.isEmpty)
    }

    func testOmittedHistoryBucketsBreakOtherwiseValidTraces() {
        let history = [0, 840, 2520].map { seconds in
            HistoryPoint(timestamp: Date(timeIntervalSince1970: Double(seconds)), cpuPercent: 1,
                         memoryUsedBytes: 1, networkDownloadBytesPerSecond: 1, networkUploadBytesPerSecond: 0,
                         diskReadBytesPerSecond: 1, diskWriteBytesPerSecond: 0)
        }
        let series = HistorySeries(history, bucketWidth: 840)
        XCTAssertEqual(series.cpu.points.map(\.segment), [0, 0, 2])
        XCTAssertEqual(series.disk.isolatedPoints.map(\.timestamp), [history[2].timestamp])
        XCTAssertTrue(series.gpu.points.isEmpty)
    }

    func testChartProjectionKeepsIndependentAvailabilityAndTotals() {
        let start = Date(timeIntervalSince1970: 1234)
        func point(_ time: Date, _ gpu: Double?, _ valid: MetricAvailability) -> HistoryPoint {
            HistoryPoint(timestamp: time, cpuPercent: 10, gpuPercent: gpu, memoryUsedBytes: 20, swapUsedBytes: 30,
                         networkDownloadBytesPerSecond: 4, networkUploadBytesPerSecond: 5,
                         diskReadBytesPerSecond: 6, diskWriteBytesPerSecond: 7, availability: valid)
        }
        let next = start.addingTimeInterval(1)
        let series = HistorySeries([
            point(start, 0, .init(cpu: false, memory: false, network: false, swap: true)),
            point(next, nil, .init(disk: false, swap: false))
        ])
        XCTAssertEqual(series.cpu.points, [.init(timestamp: next, value: 10, segment: 0)])
        XCTAssertEqual(series.gpu.points, [.init(timestamp: start, value: 0, segment: 0)])
        XCTAssertEqual(series.memory.points, [.init(timestamp: next, value: 20, segment: 0)])
        XCTAssertEqual(series.swap.points, [.init(timestamp: start, value: 30, segment: 0)])
        XCTAssertEqual(series.network.points, [.init(timestamp: next, value: 9, segment: 0)])
        XCTAssertEqual(series.disk.points, [.init(timestamp: start, value: 13, segment: 0)])
    }
}
