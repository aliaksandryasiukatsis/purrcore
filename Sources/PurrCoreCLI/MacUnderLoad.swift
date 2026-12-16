import Darwin
import Foundation
import PurrCoreCore

/// The caller controls the background workload; only the foreground command is launched here.
enum MacUnderLoad {
    private struct Trial {
        let condition: String
        let seconds: Double
        let peak: UInt64?
        let input: UInt64?
        let output: UInt64?
    }

    private static func prompt(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    static func run(_ args: [String]) async -> Int32 {
        let usage = "under-load --pairs 1…10 [--png NEW.png] -- /absolute/executable [args…]"
        if args == ["--help"] {
            print("""
            Mac Under Load · \(usage)
            Runs the same non-interactive command twice per pair, alternating AB / BA.
            Set the background load yourself. Type the requested letter to continue.
            Markdown goes to stdout. Optional PNG never replaces an existing file.
            """)
            return 0
        }
        let wantsCard = args.count > 2 && args[2] == "--png"
        let divider = wantsCard ? 4 : 2
        guard args.count > divider + 1, args[0] == "--pairs", let pairs = Int(args[1]),
              (1...10).contains(pairs), String(pairs) == args[1], args[divider] == "--",
              args[divider + 1].hasPrefix("/"), FileManager.default.isExecutableFile(atPath: args[divider + 1]) else {
            prompt("Expected: " + usage)
            return 2
        }
        let card = wantsCard ? URL(fileURLWithPath: args[3]) : nil
        if let card, card.pathExtension.lowercased() != "png" || FileManager.default.fileExists(atPath: card.path) {
            prompt("Choose a new .png file. No command was run.")
            return 2
        }
        let sampler = SystemSampler()
        var trials = [Trial]()
        prompt("Runs your command \(2 * pairs) times. A = baseline, B = comparison. Set the background load yourself.")
        for pair in 0..<pairs {
            for condition in (pair.isMultiple(of: 2) ? ["A", "B"] : ["B", "A"]) {
                prompt("Ready \(condition)? Type \(condition) and press Return, or anything else to cancel.")
                guard readLine() == condition else {
                    prompt("Cancelled. No comparison generated.")
                    return 2
                }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: args[divider + 1])
                task.arguments = Array(args.dropFirst(divider + 2))
                task.standardInput = FileHandle.nullDevice
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                // Foundation puts the launched process in its own group on macOS.
                // Keep signals scoped to this launch; never signal the caller's group.
                let signals = [SIGINT, SIGTERM, SIGHUP].map { number -> DispatchSourceSignal in
                    signal(number, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                    source.setEventHandler {
                        guard task.isRunning else { return }
                        let pid = task.processIdentifier
                        if pid > 1, getpgid(pid) == pid, pid != getpgrp() {
                            _ = killpg(pid, SIGKILL)
                        } else {
                            task.terminate()
                        }
                    }
                    return source
                }
                defer {
                    for source in signals {
                        source.cancel()
                        signal(Int32(source.handle), SIG_DFL)
                    }
                }
                // Install before launch: a fast child can exit before a separate
                // waitUntilExit worker even starts. Buffer that event exactly once.
                let (exitTimes, completion) = AsyncStream<UInt64>.makeStream()
                task.terminationHandler = { _ in
                    completion.yield(DispatchTime.now().uptimeNanoseconds)
                    completion.finish()
                }
                let before = SwapPageCounters.read()
                let start = DispatchTime.now()
                do {
                    try task.run()
                } catch {
                    signals.forEach { $0.resume() }
                    prompt("Cannot launch command. No comparison generated.")
                    return 2
                }
                signals.forEach { $0.resume() }
                let readings = Task { () -> UInt64? in
                    var peak: UInt64?
                    while !Task.isCancelled && task.isRunning {
                        if let bytes = await sampler.usedMemoryBytes(), task.isRunning {
                            peak = max(peak ?? 0, bytes)
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    return peak
                }
                var exits = exitTimes.makeAsyncIterator()
                guard let end = await exits.next() else {
                    readings.cancel()
                    prompt("Missing command completion. No comparison generated.")
                    return 2
                }
                let elapsed = end - start.uptimeNanoseconds
                let after = SwapPageCounters.read()
                readings.cancel()
                let peak = await readings.value
                let delta = before.flatMap { after?.delta(since: $0) }
                let status = task.terminationReason == .uncaughtSignal ? 128 + task.terminationStatus : task.terminationStatus
                guard status == 0 else {
                    prompt("Command failed (\(status)). No comparison generated.")
                    return status
                }
                trials.append(Trial(condition: condition, seconds: Double(elapsed) / 1e9,
                                    peak: peak, input: delta?.inBytes, output: delta?.outBytes))
                prompt("Finished \(condition).")
            }
        }
        let report = summarize(trials)
        print(report.markdown)
        if let card {
            do {
                let data = try await report.card.png()
                try data.write(to: card, options: .withoutOverwriting)
            } catch {
                prompt("Markdown complete, but the PNG could not be saved. Check the destination.")
                return 2
            }
        }
        return 0
    }

    private static func summarize(_ trials: [Trial]) -> (markdown: String, card: ComparisonCard) {
        func decimal(_ value: Double) -> String {
            String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        func mib(_ bytes: UInt64?) -> String {
            bytes.map { decimal(Double($0) / 1_048_576) } ?? "n/a"
        }
        let baseline = trials.filter { $0.condition == "A" }.map(\.seconds).sorted()
        let loaded = trials.filter { $0.condition == "B" }.map(\.seconds).sorted()
        func median(_ times: [Double]) -> Double {
            (times[(times.count - 1) / 2] + times[times.count / 2]) / 2
        }
        func summary(_ times: [Double]) -> String {
            "\(decimal(median(times))) s (\(decimal(times[0]))–\(decimal(times[times.count - 1])))"
        }
        let change = (median(loaded) / median(baseline) - 1) * 100
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let system = "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(ProcessInfo.processInfo.physicalMemory >> 30) GiB RAM"
        var rows = [
            "## Mac Under Load · PurrCore",
            "",
            "\(system) · \(baseline.count) \(baseline.count == 1 ? "pair" : "pairs")",
            "",
            "**Median (min–max)** · A baseline: \(summary(baseline)) · B comparison: \(summary(loaded))",
            "",
            "**Elapsed change (B/A − 1): \(decimal(change))%**",
            "",
            "Conditions set by operator. RAM and swap are system-wide, not per process. RAM sampled ~100 ms apart; brief peaks may be missed.",
            "",
            "| Run | Mode | Elapsed (s) | Sampled peak RAM (MiB) | Swap in (MiB) | Swap out (MiB) |",
            "|---:|:---:|---:|---:|---:|---:|"
        ]
        for (index, t) in trials.enumerated() {
            rows.append("| \(index + 1) | \(t.condition) | \(decimal(t.seconds)) | \(mib(t.peak)) | \(mib(t.input)) | \(mib(t.output)) |")
        }
        if baseline.count < 5 { rows += ["", "Smoke test only: fewer than five pairs."] }
        let warning = TrialOrder.warning(trials.map(\.seconds))
        if let warning {
            rows += ["", "**Check run order: \(warning).** Repeat after a longer warm-up before attributing the difference to load."]
        }
        return (rows.joined(separator: "\n"),
                ComparisonCard(a: median(baseline), b: median(loaded), pairs: baseline.count, system: system, warning: warning))
    }
}
