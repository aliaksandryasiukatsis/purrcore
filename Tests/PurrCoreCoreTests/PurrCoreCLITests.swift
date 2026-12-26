import Darwin
import Foundation
import XCTest
@testable import PurrCoreCore

final class PurrCoreCLITests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let home { try FileManager.default.removeItem(at: home) }
    }

    private func cli(_ arguments: [String]) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let bin = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("purrcorectl")
        let environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        return try BoundedSubprocess().capture(bin.path, arguments, timeout: 40, environment: environment)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testLiveReportsRSSAndFootprintAsSeparateMeasurements() throws {
        let result = try cli(["live"])
        XCTAssertEqual(result.status, 0)
        let report = try object(result.stdout)
        let processes = try XCTUnwrap(report["top_processes"] as? [[String: Any]])
        XCTAssertFalse(processes.isEmpty)
        XCTAssertNotNil(report["availability"] as? [String: Bool])
        XCTAssertTrue(processes.allSatisfy { $0["resident_bytes"] == nil && $0["resident_rss_bytes"] is NSNumber })
        XCTAssertTrue(processes.contains { $0["phys_footprint_bytes"] is NSNumber })
    }

    func testTopPreservesDistinctMemoryPeaksWithoutRelabellingUnknownMeasurements() async throws {
        let store = try HistoryStore(url: home.appendingPathComponent("Library/Application Support/PurrCore/history.sqlite3"))
        let now = Date().addingTimeInterval(-3)
        for (index, rss, footprint) in [(0, UInt64(30), UInt64(50)), (1, 80, 40)] {
            try await store.addProcessSamples([
                .init(groupKey: "new", displayName: "New", explanation: "", category: .other,
                      cpuPercent: 5, residentBytes: footprint, processCount: 2,
                      residentRSSBytes: rss, physicalFootprintBytes: footprint),
                .init(groupKey: "old", displayName: "Old", explanation: "", category: .other,
                      cpuPercent: 1, residentBytes: 10, processCount: 1)
            ], at: now.addingTimeInterval(Double(index)))
        }
        let result = try cli(["top", "--by", "memory"])
        XCTAssertEqual(result.status, 0)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?["resident_rss_bytes"] as? Int, 80)
        XCTAssertEqual(rows.first?["phys_footprint_bytes"] as? Int, 50)
        XCTAssertNil(rows.first?["residentBytes"])
        XCTAssertEqual(rows.last?["memoryBytes"] as? Int, 10)
        XCTAssertTrue(rows.last?["resident_rss_bytes"] is NSNull)
        XCTAssertTrue(rows.last?["phys_footprint_bytes"] is NSNull)
    }

    func testInvalidInspectionFlagsAndRunOptionsFailBeforeLaunching() throws {
        let marker = home.appendingPathComponent("should-not-exist").path
        for args in [["services"], ["services", "--traffic"], ["services", "--json", "--json"],
                     ["services", "--json", "--traffic", "--traffic"], ["hardware", "--json", "--traffic"],
                     ["hardware", "--json", "extra"], ["run", "--report-out", "--", "/usr/bin/touch", marker],
                     ["run", "--report-out", "", "--", "/usr/bin/touch", marker],
                     ["run", "--report-out", marker, "--report-out", marker, "--", "/usr/bin/touch", marker],
                     ["run", "--"], ["run", "/bin/true"]] {
            let result = try cli(args)
            XCTAssertEqual(result.status, 2, "\(args)")
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertFalse(result.stderr.isEmpty)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testReportCannotOverwriteOwnHistoryOrSidecars() throws {
        XCTAssertEqual(try cli(["task", "begin", "--id", "safe"]).status, 0)
        let directory = home.appendingPathComponent("Library/Application Support/PurrCore")
        let alias = home.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let db = directory.appendingPathComponent("history.sqlite3")
        let before = try Data(contentsOf: db)
        let marker = home.appendingPathComponent("should-not-run")
        for path in [db.path, alias.path + "/history.sqlite3", db.path + "-wal", db.path + "-shm", db.path + "-journal"] {
            let result = try cli(["run", "--report-out", path, "--", "/usr/bin/touch", marker.path])
            XCTAssertEqual(result.status, 2)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            XCTAssertEqual(try Data(contentsOf: db), before)
        }
    }

    func testReportDirectoryChangedDuringRunCannotReplaceHistory() throws {
        let directory = home.appendingPathComponent("Library/Application Support/PurrCore")
        let alias = home.appendingPathComponent("late-alias")
        let destination = alias.appendingPathComponent("history.sqlite3")
        let result = try cli(["run", "--report-out", destination.path, "--", "/bin/ln", "-s", directory.path, alias.path])
        XCTAssertEqual(result.status, 2)
        let contents = try Data(contentsOf: directory.appendingPathComponent("history.sqlite3"))
        XCTAssertTrue(contents.starts(with: Data("SQLite format 3\0".utf8)))
        XCTAssertEqual(try cli(["task", "begin", "--id", "still-writable"]).status, 0)
    }

    func testRunPreservesChildStdoutArgumentsAndExitStatusAndWritesNullableJSON() throws {
        let path = home.appendingPathComponent("task report.json")
        let result = try cli(["run", "--id", "child", "--report-out", path.path, "--",
                              "/bin/sh", "-c", #"printf '%s' "$1"; exit 7"#, "child", "--report-out"])
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "--report-out")
        XCTAssertEqual(result.stderr, try Data(contentsOf: path))
        let report = try object(result.stderr)
        XCTAssertEqual(report["samples"] as? Int, 0)
        XCTAssertNotNil(report["duration_seconds"] as? Double)
        for key in ["cpu_percent", "memory_used_bytes", "swap_used_bytes"] {
            let stats = try XCTUnwrap(report[key] as? [String: Any])
            XCTAssertTrue(stats["avg"] is NSNull)
            XCTAssertTrue(stats["max"] is NSNull)
        }
        XCTAssertTrue((report["disk_bps"] as? [String: Any])?["read_avg"] is NSNull)
        XCTAssertTrue((report["network_bps"] as? [String: Any])?["upload_max"] is NSNull)
    }

    func testExplicitRunReportsMeasureSwapEvenWithoutSQLiteSamples() throws {
        for format in ["--text", "--json"] {
            let file = home.appendingPathComponent("report.json")
            let result = try cli(["run", format, "--report-out", file.path, "--", "/bin/echo", "--json"])
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "--json\n")
            let data = try Data(contentsOf: file)
            let report = try object(data)
            XCTAssertEqual(report["samples"] as? Int, 0)
            let delta = try XCTUnwrap(report["swap_delta_bytes"] as? [String: UInt64])
            let input = try XCTUnwrap(delta["in"]), output = try XCTUnwrap(delta["out"])
            XCTAssertEqual(input % UInt64(vm_page_size), 0)
            XCTAssertEqual(output % UInt64(vm_page_size), 0)
            if format == "--json" {
                XCTAssertEqual(data, result.stderr)
            } else {
                let text = String(decoding: result.stderr, as: UTF8.self)
                XCTAssertTrue(text.contains("Swap in: \(input) B"))
                XCTAssertTrue(text.contains("Swap out: \(output) B"))
            }
        }
    }

    func testRunAveragesOnlyMeasuredValuesInJSONAndText() throws {
        let db = home.appendingPathComponent("Library/Application Support/PurrCore/history.sqlite3")
        let sql = """
        WITH start AS (SELECT MAX(timestamp) AS t FROM task_markers WHERE kind='begin')
        INSERT INTO system_samples(timestamp,cpu_percent,memory_used_bytes,network_download_bps,network_upload_bps,
            disk_read_bps,disk_write_bps,thermal_state,cpu_valid,memory_valid,network_valid,disk_valid,swap_valid)
        SELECT t,60,100,0,0,0,0,'nominal',1,1,0,0,0 FROM start
        UNION ALL SELECT t+0.000001,0,0,20,40,0,0,'nominal',0,0,1,0,0 FROM start;
        """
        for format in ["--json", "--text"] {
            let result = try cli(["run", format, "--", "/usr/bin/sqlite3", db.path, sql])
            XCTAssertEqual(result.status, 0)
            if format == "--json" {
                let report = try object(result.stderr)
                XCTAssertEqual(report["samples"] as? Int, 2)
                XCTAssertEqual((report["cpu_percent"] as? [String: Double])?["avg"], 60)
                XCTAssertEqual((report["memory_used_bytes"] as? [String: Double])?["avg"], 100)
                XCTAssertEqual((report["network_bps"] as? [String: Double])?["download_avg"], 20)
                XCTAssertTrue((report["swap_used_bytes"] as? [String: Any])?["avg"] is NSNull)
                XCTAssertTrue((report["disk_bps"] as? [String: Any])?["write_max"] is NSNull)
            } else {
                let text = String(decoding: result.stderr, as: UTF8.self)
                XCTAssertTrue(text.contains("CPU (%): 60.0 / 60.0"))
                XCTAssertTrue(text.contains("down: 20.0 / 20.0"))
                XCTAssertTrue(text.contains("read: —"))
            }
        }
    }

    func testRunRejectsDuplicateAndConflictingFormatsBeforeLaunch() throws {
        let marker = home.appendingPathComponent("forbidden").path
        for formats in [["--text", "--json"], ["--text", "--text"], ["--json", "--json"]] {
            XCTAssertEqual(try cli(["run"] + formats + ["--", "/usr/bin/touch", marker]).status, 2)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        XCTAssertEqual(try cli(["task", "begin", "--json"]).status, 2)
    }

    private func stopListeners(_ listeners: [Process], exits: DispatchGroup) {
        for listener in listeners where listener.isRunning { listener.terminate() }
        if exits.wait(timeout: .now() + 2) == .timedOut {
            for listener in listeners where listener.isRunning { kill(listener.processIdentifier, SIGKILL) }
            XCTAssertEqual(exits.wait(timeout: .now() + 1), .success)
        }
    }

    private func listeningOnLoopback(_ pid: pid_t) -> Bool {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = Array(repeating: proc_fdinfo(), count: Int(bytes) / stride + 8)
        let count = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard count > 0 else { return false }
        return fds.prefix(Int(count) / stride).contains { fd in
            guard fd.proc_fdtype == PROX_FDTYPE_SOCKET else { return false }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { return false }
            return NetworkServicesInspector.nativeSocket(info.psi, tcp: true, udp: false)?.endpoint.host == "127.0.0.1"
        }
    }

    func testServicesJSONShowsOnlyCheckoutSuffixForLocalListener() async throws {
        let clock = ContinuousClock()
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var listeners = [Process]()
        let exits = DispatchGroup()
        defer { stopListeners(listeners, exits: exits) }
        for path in ["work/feature-a/backend", "tokens/R7qDm2sP9zLk4wVx8bNt5Q/api"] {
            let directory = root.appendingPathComponent("Users/fixtureuser/" + path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let listener = Process()
            listener.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            listener.currentDirectoryURL = directory
            listener.arguments = ["-l", "-k", "127.0.0.1", "0"]
            listener.standardInput = Pipe()
            listener.standardOutput = FileHandle.nullDevice
            exits.enter()
            listener.terminationHandler = { _ in exits.leave() }
            do { try listener.run() } catch {
                exits.leave()
                throw error
            }
            listeners.append(listener)
        }
        let deadline = clock.now + .seconds(5)
        while true {
            guard listeners.allSatisfy({ $0.isRunning }) else { return XCTFail("nc exited before LISTEN") }
            if listeners.allSatisfy({ listeningOnLoopback($0.processIdentifier) }) { break }
            guard clock.now < deadline else { return XCTFail("Timed out waiting for both loopback listeners") }
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(20)))
        }
        let result = try cli(["services", "--json"])
        XCTAssertEqual(result.status, 0)
        let rows = try XCTUnwrap(try object(result.stdout)["listeners"] as? [[String: Any]])
        let owner = try XCTUnwrap(rows.first { ($0["pid"] as? Int32) == listeners[0].processIdentifier })
        XCTAssertEqual(owner["cwd_suffix"] as? String, "feature-a/backend")
        let hidden = try XCTUnwrap(rows.first { ($0["pid"] as? Int32) == listeners[1].processIdentifier })
        XCTAssertNil(hidden["cwd_suffix"])
        let encoded = String(decoding: result.stdout, as: UTF8.self)
        XCTAssertFalse(encoded.contains("R7qDm2sP9zLk4wVx8bNt5Q"))
        XCTAssertFalse(encoded.contains("fixtureuser"))
        XCTAssertFalse(encoded.contains(root.lastPathComponent))
    }

    func testTaskEndUsesRawRowsAndWritesOneJSONDocument() async throws {
        let args = ["--source", "test", "--task-id", "peak"]
        XCTAssertEqual(try cli(["task", "begin"] + args).status, 0)
        let url = home.appendingPathComponent("Library/Application Support/PurrCore/history.sqlite3")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let store = try HistoryStore(url: url)
        let start = Date()
        for cpu in [10.0, 90.0] {
            let snapshot = SystemSnapshot(timestamp: start.addingTimeInterval(cpu / 100_000), cpuPercent: cpu,
                memory: SystemSnapshot.empty.memory, network: .zero, disk: .zero, thermalState: .nominal, processes: [])
            try await store.addSystemSample(snapshot)
        }
        let result = try cli(["task", "end"] + args)
        XCTAssertEqual(result.status, 0)
        let report = try object(result.stdout)
        XCTAssertEqual(report["samples"] as? Int, 2)
        XCTAssertNil(report["swap_delta_bytes"], "independent begin/end invocations have no counter pair")
        XCTAssertEqual((report["cpu_percent"] as? [String: Double])?["max"], 90)
    }

    func testTaskEndRequiresAnOpenBeginFromTheSameSource() async throws {
        let args = ["--source", "first", "--id", "shared"]
        XCTAssertEqual(try cli(["task", "begin"] + args).status, 0)
        XCTAssertEqual(try cli(["task", "end", "--source", "second", "--id", "shared"]).status, 2)
        XCTAssertEqual(try cli(["task", "end"] + args).status, 0)
        XCTAssertEqual(try cli(["task", "end"] + args).status, 2)
        let store = try HistoryStore(url: home.appendingPathComponent("Library/Application Support/PurrCore/history.sqlite3"))
        let markers = try await store.loadTaskMarkers(since: .distantPast, until: .distantFuture)
        XCTAssertEqual(markers.map(\.kind), [.begin, .end])
    }

    func testReadOnlyReportsAllowlistAndTrafficOptIn() throws {
        for command in ["services", "hardware"] {
            let result = try cli([command, "--json"])
            XCTAssertEqual(result.status, 0)
            let report = try object(result.stdout)
            if command == "services" {
                XCTAssertEqual(report["traffic_state"] as? String, "notRequested")
                XCTAssertNotNil(report["listeners"] as? [[String: Any]])
                XCTAssertNotNil(report["tunnels"] as? [[String: Any]])
            } else {
                XCTAssertNotNil(report["displays"] as? [[String: Any]])
                XCTAssertNotNil(report["ports"] as? [[String: Any]])
                XCTAssertNotNil(report["peripherals"] as? [[String: Any]])
            }
            // A legitimate folder can contain "path" or end in "name"; audit keys separately.
            func check(_ value: Any) {
                if let fields = value as? [String: Any] {
                    for (key, child) in fields {
                        for hidden in ["argv", "path", "hostname", "browser_url", "probe_url", "token", "bytes_in"] {
                            XCTAssertFalse(key.lowercased().contains(hidden), "Unexpected field: \(key)")
                        }
                        XCTAssertFalse(key.lowercased().hasSuffix("name"))
                        check(child)
                    }
                } else if let array = value as? [Any] {
                    array.forEach(check)
                } else if let string = value as? String {
                    for hidden in ["http:", "https:", "/users/", "token"] {
                        XCTAssertFalse(string.lowercased().contains(hidden))
                    }
                }
            }
            check(report)
        }
        let result = try cli(["services", "--json", "--traffic"])
        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(["available", "unavailable"].contains(try object(result.stdout)["traffic_state"] as? String ?? ""))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("Library/Application Support/PurrCore").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("Library/Preferences/purrcorectl.plist").path))
    }
}
