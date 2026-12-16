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

    func testServicesJSONShowsOnlyCheckoutSuffixForLocalListener() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var listeners = [Process]()
        defer {
            for listener in listeners {
                if listener.isRunning { listener.terminate() }
                listener.waitUntilExit()
            }
        }
        for path in ["work/feature-a/backend", "tokens/R7qDm2sP9zLk4wVx8bNt5Q/api"] {
            let directory = root.appendingPathComponent("Users/fixtureuser/" + path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let listener = Process()
            listener.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            listener.currentDirectoryURL = directory
            listener.arguments = ["-l", "-k", "127.0.0.1", "0"]
            listener.standardInput = Pipe()
            listener.standardOutput = FileHandle.nullDevice
            try listener.run()
            listeners.append(listener)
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

extension PurrCoreCLITests {
    private func comparison(_ input: String, _ command: [String], pairs: String = "1", options: [String] = []) throws
      -> (status: Int32, stdout: Data, stderr: Data) {
        let bin = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("purrcorectl")
        // Give the interactive CLI a finite stdin without interpolating any shell input.
        return try BoundedSubprocess().capture("/bin/sh",
            ["-c", #"printf '%s' "$0" | "$@""#, input, bin.path, "under-load", "--pairs", pairs] + options + ["--"] + command,
            timeout: 15, environment: ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin"])
    }

    func testUnderLoadAlternatesWithoutHistoryOrPrivateOutput() throws {
        let result = try comparison("A\nB\nB\nA\n",
            ["/bin/sh", "-c", "echo SECRET; echo PRIVATE >&2; sleep 0.15"], pairs: "2")
        XCTAssertEqual(result.status, 0)
        let report = String(decoding: result.stdout, as: UTF8.self)
        let rows = report.split(separator: "\n").filter { $0.hasPrefix("| ") }.dropFirst()
        XCTAssertEqual(rows.map { $0.split(separator: "|")[1] }, [" A ", " B ", " B ", " A "])
        XCTAssertTrue(report.contains("system-wide"))
        XCTAssertTrue(report.contains("Smoke test only"))
        XCTAssertTrue(report.contains("Elapsed change"))
        XCTAssertTrue(report.contains("A baseline:"))
        XCTAssertTrue(report.contains("B comparison:"))
        for row in rows {
            let cells = row.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            XCTAssertEqual(cells.count, 6)
            for cell in cells.suffix(3) {
                XCTAssertTrue(cell == "n/a" || (Double(cell) ?? -1) >= 0)
            }
        }
        for secret in ["SECRET", "PRIVATE", home.path, "/bin/sh"] {
            XCTAssertFalse(report.contains(secret))
            XCTAssertFalse(String(decoding: result.stderr, as: UTF8.self).contains(secret))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("Library/Application Support/PurrCore/history.sqlite3").path))
    }

    func testUnderLoadFailsClosed() throws {
        for input in ["", "B\n", "A\n", "A\nA\n"] {
            let result = try comparison(input, ["/usr/bin/true"])
            XCTAssertEqual(result.status, 2)
            XCTAssertTrue(result.stdout.isEmpty)
        }
        for pairs in ["0", "11", "1.5", "01", "-1"] {
            XCTAssertEqual(try comparison("A\nB\n", ["/usr/bin/true"], pairs: pairs).status, 2)
        }
        XCTAssertEqual(try comparison("A\nB\n", ["true"]).status, 2)
        XCTAssertEqual(try comparison("A\nB\n", []).status, 2)
        let failed = try comparison("A\nB\n", ["/bin/sh", "-c", "exit 17"])
        XCTAssertEqual(failed.status, 17)
        XCTAssertTrue(failed.stdout.isEmpty)
    }

    func testUnderLoadOrderRequiresBothOrdersAndStrictConsistency() {
        let series = [4.244, 3.887, 4.075, 3.577, 4.425, 3.921, 4.108, 3.640, 4.381, 3.969, 4.004, 3.588]
        XCTAssertEqual(TrialOrder.warning(series), "First run slower in every pair")
        XCTAssertEqual(TrialOrder.warning([1, 2, 2, 3]), "Second run slower in every pair")
        for inconclusive: [Double] in [[], [2, 1], [1, 2, 3, 4, 5], [2, 1, 1, 2], [1, 2, 1, 1]] {
            XCTAssertNil(TrialOrder.warning(inconclusive))
        }
    }

    func testUnderLoadRepeatedWorkerExitAndCompletion() throws {
        let answers = String(repeating: "A\nB\nB\nA\n", count: 5)
        let result = try comparison(answers, ["/bin/sh", "-ec", "for i in 1 2 3; do /usr/bin/true; done"], pairs: "10")
        XCTAssertEqual(result.status, 0)
        let text = String(decoding: result.stdout, as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: " | A | ").count, 11)
        XCTAssertEqual(text.components(separatedBy: " | B | ").count, 11)
    }

    func testUnderLoadExportsPNGWithoutReplacingFiles() throws {
        let path = home.appendingPathComponent("private-name.png")
        let opts = ["--png", path.path]
        let result = try comparison("A\nB\n", ["/bin/sleep", "0.12"], options: opts)
        XCTAssertEqual(result.status, 0)
        let png = try Data(contentsOf: path)
        XCTAssertEqual(Array(png.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        XCTAssertNil(png.range(of: Data("private-name".utf8)))
        XCTAssertTrue(String(decoding: result.stdout, as: UTF8.self).contains("Smoke test only"))
        for bad in [opts, ["--png", "not-an-image.txt"], ["--png"], ["--unknown"]] {
            let refused = try comparison("A\nB\n", ["/usr/bin/true"], options: bad)
            XCTAssertEqual(refused.status, 2)
            XCTAssertTrue(refused.stdout.isEmpty)
        }
        XCTAssertEqual(try Data(contentsOf: path), png)
        let link = home.appendingPathComponent("dangling.png")
        let target = home.appendingPathComponent("untouched")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let failed = try comparison("A\nB\n", ["/usr/bin/true"], options: ["--png", link.path])
        XCTAssertEqual(failed.status, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testUnderLoadSuppressesLaunchDiagnostics() throws {
        let path = home.appendingPathComponent("PRIVATE_SENTINEL")
        try Data("#!/missing/interpreter\n".utf8).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        let result = try comparison("A\n", [path.path])
        XCTAssertEqual(result.status, 2)
        XCTAssertTrue(result.stdout.isEmpty)
        let error = String(decoding: result.stderr, as: UTF8.self)
        XCTAssertTrue(error.contains("Cannot launch command"))
        XCTAssertFalse(error.contains("PRIVATE_SENTINEL"))
    }

    func testUnderLoadCancelsForegroundGroup() throws {
        let cli = Process()
        let input = Pipe(), output = Pipe()
        cli.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("purrcorectl")
        let marker = home.appendingPathComponent("pids")
        cli.arguments = ["under-load", "--pairs", "1", "--", "/bin/sh", "-c",
                         "sleep 5 & echo $$ $! > \"$0\"; wait", marker.path]
        cli.standardInput = input
        cli.standardOutput = output
        cli.standardError = FileHandle.nullDevice
        try cli.run()
        defer { if cli.isRunning { cli.terminate() } }
        input.fileHandleForWriting.write(Data("A\n".utf8))
        try input.fileHandleForWriting.close()
        var pids = [Int32]()
        for _ in 0..<150 {
            if let text = try? String(contentsOf: marker, encoding: .utf8) {
                pids = text.split(whereSeparator: { $0.isWhitespace }).compactMap { Int32($0) }
                if pids.count == 2 { break }
            }
            usleep(20_000)
        }
        XCTAssertEqual(pids.count, 2)
        cli.terminate()
        for _ in 0..<100 {
            if !cli.isRunning && pids.allSatisfy({ kill($0, 0) != 0 }) { break }
            usleep(20_000)
        }
        XCTAssertFalse(cli.isRunning)
        XCTAssertTrue(pids.allSatisfy { kill($0, 0) != 0 })
        if !cli.isRunning {
            XCTAssertNotEqual(cli.terminationStatus, 0)
            XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
        }
    }
}
