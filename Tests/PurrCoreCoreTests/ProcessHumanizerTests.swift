import XCTest
@testable import PurrCoreCore

final class ProcessHumanizerTests: XCTestCase {
    private let humanizer = ProcessHumanizer()

    private func application(_ metadata: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        }
        let app = root.appendingPathComponent("Folder Name.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources"),
                                                withIntermediateDirectories: true)
        var info = metadata
        info["CFBundleIdentifier"] = "org.purrcore.test.\(UUID().uuidString)"
        info["CFBundlePackageType"] = "APPL"
        info["CFBundleDevelopmentRegion"] = metadata["CFBundleDevelopmentRegion"] ?? "en"
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    func testLocalizedOuterAppMatchesBundleAndReusesOnlyItsNameAcrossHelpers() throws {
        let app = try application(["CFBundleName": "Internal", "CFBundleDisplayName": "Unlocalized"])
        for (language, title) in [("en", "Brave Café"), ("ru", "Brave Кафе")] {
            let dir = app.appendingPathComponent("Contents/Resources/\(language).lproj")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "\"CFBundleDisplayName\" = \"\(title)\";".write(to: dir.appendingPathComponent("InfoPlist.strings"),
                                                                 atomically: true, encoding: .utf16)
        }
        // Bundle is the reference implementation only in this fixture, never in the sampler.
        let reference = try XCTUnwrap(Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
        XCTAssertTrue(["Brave Café", "Brave Кафе"].contains(reference))
        var names: [String: String] = [:]
        let main = humanizer.describe(executableName: "Host", path: app.path + "/Contents/MacOS/Host",
                                      applicationNames: &names)
        XCTAssertEqual(main.displayName, reference)
        XCTAssertEqual(main.groupKey, reference == "Brave Café" ? "app:brave-cafe" : "app:brave-кафе")
        XCTAssertEqual(main.category, .browser)
        let helper = humanizer.describe(executableName: "Host Helper (Renderer)",
            path: app.path + "/Contents/Frameworks/Worker.app/Contents/MacOS/Worker", applicationNames: &names)
        XCTAssertEqual(helper.groupKey, main.groupKey)
        XCTAssertEqual(names, [app.path: reference])
        XCTAssertLessThan(helper.explanationPriority, main.explanationPriority)
    }

    func testCompiledLocalizationTableMatchesBundleDisplayNameAndGroupKey() throws {
        let names = ["en": "Calculator", "ru": "Калькулятор"]
        let table = names.mapValues { ["CFBundleDisplayName": $0, "CFBundleName": "Other"] }
        let data = try PropertyListSerialization.data(fromPropertyList: table, format: .binary, options: 0)
        for languages in [["ru"], ["en", "ru"], ["en"]] {
            let app = try application(["CFBundleDisplayName": "Internal", "CFBundleDevelopmentRegion": languages[0]])
            let resources = app.appendingPathComponent("Contents/Resources")
            for language in languages {
                try FileManager.default.createDirectory(at: resources.appendingPathComponent(language + ".lproj"),
                                                        withIntermediateDirectories: true)
            }
            try data.write(to: resources.appendingPathComponent("InfoPlist.loctable"))
            let reference = try XCTUnwrap(Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            XCTAssertTrue(languages.compactMap { names[$0] }.contains(reference))
            let result = humanizer.describe(executableName: "Host", path: app.path + "/Contents/MacOS/Host")
            XCTAssertEqual(result.displayName, reference)
            XCTAssertEqual(result.groupKey, "app:" + reference.lowercased())
        }
    }

    func testLocalizedNamesKeepDisplayNamePrecedenceAndFilenameFallback() throws {
        for (metadata, expected) in [(["CFBundleDisplayName": " Primary "], "Primary"),
                                     (["CFBundleName": "Internal"], "Localized Name")] {
            let app = try application(metadata)
            let strings = app.appendingPathComponent("Contents/Resources/InfoPlist.strings")
            try "\"CFBundleName\" = \"Localized Name\";".write(to: strings, atomically: true, encoding: .utf8)
            let reference = try XCTUnwrap(Bundle(url: app))
            let value = reference.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? reference.object(forInfoDictionaryKey: "CFBundleName") as? String
            let result = humanizer.describe(executableName: "Host", path: app.path + "/Contents/MacOS/Host")
            XCTAssertEqual(result.displayName, value?.trimmingCharacters(in: .whitespacesAndNewlines))
            XCTAssertEqual(result.displayName, expected)
        }
        let unnamed = try application([:])
        let result = humanizer.describe(executableName: "Host", path: unnamed.path + "/Contents/MacOS/Host")
        XCTAssertEqual(result.groupKey, "app:folder-name")
    }

    func testMainLanguageAndBaseFallbackMatchBundleLookup() throws {
        let app = try application(["CFBundleDevelopmentRegion": "de", "CFBundleDisplayName": "Internal"])
        for language in ["en-US", "en", "Base", "de", "ru"] {
            let dir = app.appendingPathComponent("Contents/Resources/\(language).lproj")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard language != "en-US" else { continue }
            try "\"CFBundleDisplayName\" = \"Studio \(language)\";".write(
                to: dir.appendingPathComponent("InfoPlist.strings"), atomically: true, encoding: .utf8)
        }
        let name = try XCTUnwrap(Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
        let result = humanizer.describe(executableName: "Host", path: app.path + "/Contents/MacOS/Host")
        XCTAssertEqual(result.displayName, name)
        XCTAssertEqual(result.groupKey, "app:" + name.lowercased().replacingOccurrences(of: " ", with: "-"))
    }

    func testFlatApplicationKeepsItsBundleGroupKey() throws {
        let app = try application(["CFBundleDisplayName": "Flat Studio"])
        try FileManager.default.moveItem(at: app.appendingPathComponent("Contents/Info.plist"),
                                         to: app.appendingPathComponent("Info.plist"))
        try FileManager.default.removeItem(at: app.appendingPathComponent("Contents"))
        let reference = try XCTUnwrap(Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
        let result = humanizer.describe(executableName: "Host", path: app.path + "/Host")
        XCTAssertEqual(result.displayName, reference)
        XCTAssertEqual(result.groupKey, "app:flat-studio")
    }

    func testUntrustedPlistsAreBoundedAndNeverFollowLinksOutsideTheApplication() throws {
        let app = try application(["CFBundleDisplayName": "Safe"])
        let path = app.path + "/Contents/MacOS/Host"
        let strings = app.appendingPathComponent("Contents/Resources/InfoPlist.strings")
        let outside = app.deletingLastPathComponent().appendingPathComponent("other.strings")
        try "\"CFBundleDisplayName\" = \"Outside\";".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: strings, withDestinationURL: outside)
        XCTAssertEqual(humanizer.describe(executableName: "Host", path: path).displayName, "Safe")
        let oversized = ["CFBundleName": "Too large", "padding": String(repeating: "x", count: 1_048_576)]
        let data = try PropertyListSerialization.data(fromPropertyList: oversized, format: .binary, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        XCTAssertEqual(humanizer.describe(executableName: "Host", path: path).displayName, "Folder Name")
    }

    func testApplicationNameCacheBoundsChurnAndDoesNotPreemptKnownExecutables() throws {
        let app = try application(["CFBundleName": "Outer Host"])
        var names = Dictionary(uniqueKeysWithValues: (0..<256).map { ("old-\($0)", "Previous") })
        let path = app.path + "/Contents/MacOS/"
        let compiler = humanizer.describe(executableName: "swift-frontend", path: path + "swift", applicationNames: &names)
        XCTAssertEqual(compiler.displayName, "Компилятор Swift")
        XCTAssertNil(names[app.path])
        let main = humanizer.describe(executableName: "Host", path: path + "Host", applicationNames: &names)
        XCTAssertEqual(main.groupKey, "app:outer-host")
        XCTAssertEqual(names[app.path], "Outer Host")
        XCTAssertLessThanOrEqual(names.count, 256)
    }

    func testGroupsRendererHelperUnderOuterApplication() {
        let result = humanizer.describe(
            executableName: "Brave Browser Helper (Renderer)",
            path: "/Applications/Brave Browser.app/Contents/Frameworks/Brave Browser Framework.framework/Versions/Current/Helpers/Brave Browser Helper (Renderer).app/Contents/MacOS/Brave Browser Helper (Renderer)"
        )

        XCTAssertEqual(result.displayName, "Brave Browser")
        XCTAssertEqual(result.groupKey, "app:brave-browser")
        XCTAssertEqual(result.category, .browser)
        XCTAssertEqual(result.explanation, "вкладки и веб‑контент")
    }

    func testExplainsKnownSystemDaemons() {
        let spotlight = humanizer.describe(executableName: "mdworker_shared", path: "/System/Library/Frameworks/CoreSpotlight.framework/mdworker_shared")
        let windowServer = humanizer.describe(executableName: "WindowServer", path: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer")

        XCTAssertEqual(spotlight.displayName, "Индексация Spotlight")
        XCTAssertEqual(spotlight.category, .system)
        XCTAssertEqual(windowServer.displayName, "Окна и графика macOS")
        XCTAssertEqual(windowServer.explanation, "отрисовка окон и экранов")
    }

    func testNormalizesAIApplicationHelpers() {
        let result = humanizer.describe(executableName: "Codex Helper (Renderer)", path: "")

        XCTAssertEqual(result.displayName, "Codex")
        XCTAssertEqual(result.groupKey, "process:codex")
        XCTAssertEqual(result.category, .ai)
    }

    func testExplainsExpandedMacOSWebKitAndDeveloperProcesses() {
        let webkit = humanizer.describe(
            executableName: "com.apple.WebKit.WebContent",
            path: "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
        )
        XCTAssertEqual(webkit.displayName, "Веб‑страницы WebKit")
        XCTAssertEqual(webkit.category, .browser)

        let audio = humanizer.describe(executableName: "coreaudiod", path: "/usr/sbin/coreaudiod")
        XCTAssertEqual(audio.displayName, "Аудиосистема macOS")
        XCTAssertEqual(audio.category, .media)

        let swiftc = humanizer.describe(executableName: "swift-frontend", path: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend")
        XCTAssertEqual(swiftc.displayName, "Компилятор Swift")
        XCTAssertEqual(swiftc.category, .development)

        let py314 = humanizer.describe(executableName: "python3.14", path: "/opt/homebrew/bin/python3.14")
        XCTAssertEqual(py314.displayName, "Python")
        XCTAssertEqual(py314.groupKey, "process:python")
        XCTAssertEqual(py314.category, .development)

        let mainProcess = humanizer.describe(executableName: "Brave Browser", path: "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser")
        let helperProcess = humanizer.describe(executableName: "Brave Browser Helper", path: "/Applications/Brave Browser.app/Contents/Frameworks/Helper.app/Contents/MacOS/Brave Browser Helper")
        XCTAssertGreaterThan(mainProcess.explanationPriority, helperProcess.explanationPriority)
    }
}
