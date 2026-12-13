import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case ru
    case en

    var id: String { rawValue }

    static let defaultsKey = "appLanguage"

    static var current: AppLanguage {
        let raw = UserDefaults.standard.string(forKey: defaultsKey) ?? AppLanguage.system.rawValue
        return AppLanguage(rawValue: raw) ?? .system
    }

    var resolvedCode: String {
        switch self {
        case .ru:
            return "ru"
        case .en:
            return "en"
        case .system:
            return Locale.preferredLanguages.first?.hasPrefix("ru") == true ? "ru" : "en"
        }
    }

    var displayTitle: String {
        switch self {
        case .system: return tr("Системный")
        case .ru: return "Русский"
        case .en: return "English"
        }
    }
}

enum PurrCoreResources {
    private static let bundleName = "PurrCore_PurrCore.bundle"

    /// Safely resolves the SwiftPM resource bundle in both packaged `.app` bundles
    /// (`Contents/Resources/`) and local `swift build` / `swift test` layouts without
    /// calling `Bundle.module`, whose generated accessor traps with `fatalError`.
    static let bundle: Bundle = {
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent(bundleName),
            Bundle.main.bundleURL.appendingPathComponent(bundleName),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(bundleName)
        ]
        for case let url? in candidates {
            if let found = Bundle(url: url) {
                return found
            }
        }
        return Bundle.main
    }()
}

/// Localize display text without changing persisted process groups or history.
enum Localization {
    private static let ruBundle: Bundle = {
        PurrCoreResources.bundle.path(forResource: "ru", ofType: "lproj")
            .flatMap { Bundle(path: $0) } ?? PurrCoreResources.bundle
    }()

    private static let enBundle: Bundle = {
        PurrCoreResources.bundle.path(forResource: "en", ofType: "lproj")
            .flatMap { Bundle(path: $0) } ?? PurrCoreResources.bundle
    }()

    static var activeCode: String {
        AppLanguage.current.resolvedCode
    }

    static var activeBundle: Bundle {
        activeCode == "ru" ? ruBundle : enBundle
    }
}

func tr(_ key: String, _ arguments: String...) -> String {
    let value = Localization.activeBundle.localizedString(forKey: key, value: key, table: nil)
    guard !arguments.isEmpty else { return value }
    // Display formats use %@ only; a literal percent must survive formatting.
    let format = value.replacingOccurrences(of: "%(?!@)", with: "%%", options: .regularExpression)
    return String(format: format, locale: Locale(identifier: Localization.activeCode), arguments: arguments)
}
