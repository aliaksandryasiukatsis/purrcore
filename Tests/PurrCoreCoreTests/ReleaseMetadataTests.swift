import Foundation
import XCTest
@testable import PurrCoreCore

final class ReleaseMetadataTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    func testVersionAndBuildMatchPackagedAndUnbundledApp() throws {
        let script = try String(contentsOf: root.appendingPathComponent("script/build_and_run.sh"), encoding: .utf8)
        let from = try XCTUnwrap(script.range(of: "<plist version=")?.lowerBound)
        let to = try XCTUnwrap(script.range(of: "</plist>")?.upperBound)
        let info = try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(script[from..<to].utf8),
            format: nil) as? [String: Any])
        let version = try XCTUnwrap(info["CFBundleShortVersionString"] as? String)
        XCTAssertEqual(version, "0.10.0")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "26")
        XCTAssertEqual(info["CFBundleIconFile"] as? String, "AppIcon")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("assets/AppIcon.icns").path))
        XCTAssertEqual(SemanticVersion(parsing: "v" + version)?.description, version)
        let updater = try String(contentsOf: root.appendingPathComponent("Sources/PurrCore/AppUpdater.swift"), encoding: .utf8)
        XCTAssertTrue(updater.contains(#"(info?["CFBundleShortVersionString"] as? String) ?? ""# + version + "\""))
    }

    func testUpdaterDoesNotExposeHomePathsOrUntrustedHelperDiagnostics() throws {
        let privateText = "/Users/alice/Apps/Private.app\n\(NSHomeDirectory())/token=\u{1B}[31msecret"
        let args = ["-c", #"printf '%s' "$1" >&2; exit 9"#, "helper", privateText]
        XCTAssertThrowsError(try UpdateHelper.run("/bin/sh", arguments: args)) { error in
            XCTAssertEqual(error as? UpdateHelper.Failure, .exited(9))
            XCTAssertFalse(error.localizedDescription.contains("alice"))
            XCTAssertFalse(error.localizedDescription.contains(NSHomeDirectory()))
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }
        XCTAssertThrowsError(try UpdateHelper.run("/Users/alice/does-not-exist", arguments: [])) {
            XCTAssertEqual($0 as? UpdateHelper.Failure, .unavailable)
        }
        let updater = try String(contentsOf: root.appendingPathComponent("Sources/PurrCore/AppUpdater.swift"), encoding: .utf8)
        XCTAssertFalse(updater.contains("error.localizedDescription"))
        XCTAssertFalse(updater.contains(", parentDir.path)"))
    }

    func testUpdaterBoundsUncooperativeHelpersAndInheritedPipes() throws {
        try UpdateHelper.run("/usr/bin/true", arguments: [])
        for script in ["trap '' TERM; exec /bin/sleep 3", "/bin/sleep 2 & exit 0"] {
            let start = ProcessInfo.processInfo.systemUptime
            XCTAssertThrowsError(try UpdateHelper.run("/bin/sh", arguments: ["-c", script], timeout: 0.15)) {
                XCTAssertEqual($0 as? UpdateHelper.Failure, .timeout)
            }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.5)
        }
        XCTAssertThrowsError(try UpdateHelper.run("/bin/sh", arguments: ["-c", "/usr/bin/yes >&2"], timeout: 1)) {
            XCTAssertEqual($0 as? UpdateHelper.Failure, .unavailable)
        }
    }

    private func table(_ code: String) throws -> [String: String] {
        let url = root.appendingPathComponent("Sources/PurrCore/Resources/\(code).lproj/Localizable.strings")
        return try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(contentsOf: url),
            format: nil) as? [String: String])
    }

    func testChartAccessibilityMetricsHaveDistinctLocalizedLabelsAndUnits() throws {
        let series = HistorySeries()
        let metrics = [series.cpu, series.gpu, series.memory, series.swap, series.network, series.disk].map(\.metric)
        XCTAssertEqual(metrics, [.cpu, .gpu, .memory, .swap, .network, .disk])
        XCTAssertEqual(metrics.map(\.unit), [.percent, .percent, .bytes, .bytes, .rate, .rate])
        for code in ["en", "ru"] {
            let strings = try table(code)
            let labels = try metrics.map { try XCTUnwrap(strings[$0.rawValue]) }
            XCTAssertEqual(Set(labels).count, metrics.count)
            XCTAssertFalse(labels.contains(try XCTUnwrap(strings["Значение"])))
        }
    }

    func testLocalizationKeysAndFormatArgumentsStayInSync() throws {
        let en = try table("en"), ru = try table("ru")
        XCTAssertEqual(Set(en.keys), Set(ru.keys))
        let plug = "%@ · %@ Вт · пик 60 с: %@ Вт · %@"
        XCTAssertEqual(en[plug], "%@ · %@ W · 60s peak: %@ W · %@")
        XCTAssertEqual(ru[plug], plug)
        for key in ru.keys {
            let values = try [XCTUnwrap(ru[key]), XCTUnwrap(en[key])]
            for value in [key] + values {
                assertObjectPlaceholdersOnly(value)
                XCTAssertFalse(value.isEmpty, key)
                XCTAssertEqual(value.components(separatedBy: "%@").count, key.components(separatedBy: "%@").count, key)
            }
        }
        for key in ["Рабочая папка", "Кто держит диск?", "Сообщить, когда завершится", "Процесс завершился",
                    "Обмен со Swap сейчас", "Не усыплять Mac", "Не гасить экран"] {
            XCTAssertNotNil(ru[key], key)
            XCTAssertNotEqual(en[key], key)
        }
    }

    func testTranslationCallSitesUseOnlyObjectPlaceholders() throws {
        let sources = root.appendingPathComponent("Sources/PurrCore")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        let keys = try table("en")
        // Dynamic single-key lookups (e.g. process names) never supply format arguments.
        let call = try NSRegularExpression(pattern: #"(?<!func )\btr\s*\(\s*"#)
        let literal = try NSRegularExpression(pattern: #""(?:\\.|[^"\\])*""#)
        let lookup = try NSRegularExpression(pattern: #"[\w$.]+(?:\([^()]*\)[\w$.]*)*\s*\)"#)
        var count = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8) as NSString
            for match in call.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
                let start = NSMaxRange(match.range)
                let range = NSRange(location: start, length: text.length - start)
                guard let key = literal.firstMatch(in: text as String, options: .anchored, range: range) else {
                    XCTAssertNotNil(lookup.firstMatch(in: text as String, options: .anchored, range: range),
                                    "Use a literal format key in \(file.lastPathComponent) at \(start)")
                    continue
                }
                let value = try JSONDecoder().decode(String.self, from: Data(text.substring(with: key.range).utf8))
                assertObjectPlaceholdersOnly(value)
                XCTAssertNotNil(keys[value], "\(file.lastPathComponent): \(value)")
                count += 1
            }
        }
        XCTAssertGreaterThan(count, 0)
    }

    private func assertObjectPlaceholdersOnly(_ text: String) {
        // Literal percentages (e.g. 85% or %@%) are allowed, but no printf conversions.
        XCTAssertNil(text.range(of: #"(?<![0-9@%])%(?!@)"#, options: .regularExpression), text)
        XCTAssertNil(text.range(of: #"%(?!@)(?:\d+\$)?[-+#0']*(?:\d+|\*)?(?:\.(?:\d+|\*))?[a-zA-Z@]"#,
                                options: .regularExpression), text)
    }
}
