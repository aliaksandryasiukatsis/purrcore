import Darwin
import Foundation

public struct ProcessHumanizer: Sendable {
    private struct KnownProcess {
        let displayName: String
        let groupKey: String
        let explanation: String
        let category: ProcessCategory

        init(displayName: String, groupKey: String, explanation: String, category: ProcessCategory = .system) {
            self.displayName = displayName
            self.groupKey = groupKey
            self.explanation = explanation
            self.category = category
        }
    }

    private static let knownProcesses: [String: KnownProcess] = [
        // Graphics, Windowing & Desktop
        "windowserver": .init(displayName: "Окна и графика macOS", groupKey: "system:window-server", explanation: "отрисовка окон и экранов"),
        "dock": .init(displayName: "Dock и рабочие столы", groupKey: "system:dock", explanation: "панель Dock, Spaces и переключение окон"),
        "finder": .init(displayName: "Finder", groupKey: "system:finder", explanation: "файлы, рабочий стол и внешние диски"),
        "controlcenter": .init(displayName: "Пункт управления macOS", groupKey: "system:control-center", explanation: "меню-бар, звук, сеть и экран"),
        "notificationcenter": .init(displayName: "Центр уведомлений", groupKey: "system:notifications", explanation: "уведомления и виджеты macOS"),
        "systemuiserver": .init(displayName: "Строка меню macOS", groupKey: "system:menu-bar", explanation: "системные значки строки меню"),
        "loginwindow": .init(displayName: "Сеанс входа macOS", groupKey: "system:login", explanation: "управление экраном входа и блокировкой"),
        "corebrightnessd": .init(displayName: "Яркость и True Tone", groupKey: "system:brightness", explanation: "управление яркостью и Night Shift"),
        "chronod": .init(displayName: "Виджеты macOS", groupKey: "system:widgets", explanation: "обновление виджетов рабочего стола"),

        // Kernel, Power & Storage
        "kernel_task": .init(displayName: "Ядро macOS", groupKey: "system:kernel", explanation: "драйверы, питание и температура"),
        "launchd": .init(displayName: "Диспетчер служб launchd", groupKey: "system:launchd", explanation: "запуск приложений и фоновых агентов"),
        "powerd": .init(displayName: "Управление питанием", groupKey: "system:power", explanation: "режим сна, пробуждение и батарея"),
        "thermald": .init(displayName: "Термоконтроль macOS", groupKey: "system:thermal", explanation: "контроль нагрева и охлаждения"),
        "hidd": .init(displayName: "Устройства ввода", groupKey: "system:hid", explanation: "клавиатура, мышь и трекпад"),
        "fseventsd": .init(displayName: "Монитор файлов macOS", groupKey: "system:fsevents", explanation: "отслеживание изменений в файловой системе"),
        "diskarbitrationd": .init(displayName: "Подключение дисков", groupKey: "system:disk-arbitration", explanation: "монтирование и извлечение накопителей"),
        "apfsd": .init(displayName: "Файловая система APFS", groupKey: "system:apfs", explanation: "работа томов и снимков APFS"),
        "fsck_apfs": .init(displayName: "Проверка диска APFS", groupKey: "system:apfs-check", explanation: "проверка целостности файловой системы"),

        // Spotlight & Search
        "mds": .init(displayName: "Индексация Spotlight", groupKey: "system:spotlight", explanation: "поиск и индексирование файлов"),
        "mds_stores": .init(displayName: "Индексация Spotlight", groupKey: "system:spotlight", explanation: "поиск и индексирование файлов"),
        "mdworker": .init(displayName: "Индексация Spotlight", groupKey: "system:spotlight", explanation: "поиск и индексирование файлов"),
        "mdworker_shared": .init(displayName: "Индексация Spotlight", groupKey: "system:spotlight", explanation: "поиск и индексирование файлов"),
        "corespotlightd": .init(displayName: "Индексация Spotlight", groupKey: "system:spotlight", explanation: "поиск и индексирование файлов"),
        "spotlight": .init(displayName: "Поиск Spotlight", groupKey: "system:spotlight", explanation: "поиск и индексирование файлов"),

        // iCloud, Sync & Backups
        "cloudd": .init(displayName: "Синхронизация iCloud", groupKey: "system:icloud", explanation: "обмен файлами и данными iCloud"),
        "bird": .init(displayName: "Синхронизация iCloud Drive", groupKey: "system:icloud", explanation: "файлы iCloud Drive"),
        "fileproviderd": .init(displayName: "Облачные диски", groupKey: "system:file-provider", explanation: "синхронизация iCloud Drive и облачных папок"),
        "nsurlsessiond": .init(displayName: "Фоновые загрузки macOS", groupKey: "system:background-downloads", explanation: "фоновая передача файлов и обновлений"),
        "backupd": .init(displayName: "Резервная копия Time Machine", groupKey: "system:time-machine", explanation: "создание резервной копии"),
        "tmutil": .init(displayName: "Резервная копия Time Machine", groupKey: "system:time-machine", explanation: "управление копиями Time Machine"),

        // Photos & Media Analysis
        "photolibraryd": .init(displayName: "Медиатека Фото", groupKey: "system:photos", explanation: "анализ и синхронизация фотографий", category: .media),
        "photoanalysisd": .init(displayName: "Анализ фотографий", groupKey: "system:photos", explanation: "распознавание лиц, объектов и воспоминаний", category: .media),
        "mediaanalysisd": .init(displayName: "Анализ медиафайлов", groupKey: "system:media-analysis", explanation: "индексация фото, видео и Live Text", category: .media),
        "vtdecoderxpcservice": .init(displayName: "Аппаратное декодирование видео", groupKey: "system:video-codec", explanation: "воспроизведение и декодирование видео", category: .media),
        "vtencoderxpcservice": .init(displayName: "Аппаратное кодирование видео", groupKey: "system:video-codec", explanation: "запись и сжатие видео", category: .media),
        "coreaudiod": .init(displayName: "Аудиосистема macOS", groupKey: "system:audio", explanation: "вывод звука и работа микрофонов", category: .media),
        "audiomxd": .init(displayName: "Микшер аудио macOS", groupKey: "system:audio", explanation: "маршрутизация аудиопотоков", category: .media),
        "cgpdfservice": .init(displayName: "Отрисовка PDF macOS", groupKey: "system:pdf", explanation: "предпросмотр и рендеринг PDF‑документов"),

        // WebKit / Safari XPC Services
        "com.apple.webkit.webcontent": .init(displayName: "Веб‑страницы WebKit", groupKey: "browser:webkit", explanation: "вкладки Safari и встроенных веб‑окон", category: .browser),
        "com.apple.webkit.gpu": .init(displayName: "Графика WebKit", groupKey: "browser:webkit", explanation: "видео и графика веб‑страниц Safari", category: .browser),
        "com.apple.webkit.networking": .init(displayName: "Сеть WebKit", groupKey: "browser:webkit", explanation: "сетевые запросы вкладок Safari", category: .browser),

        // Security, Updates & Networking
        "trustd": .init(displayName: "Проверка безопасности macOS", groupKey: "system:security", explanation: "сертификаты и доверие приложений"),
        "syspolicyd": .init(displayName: "Защита Gatekeeper", groupKey: "system:security", explanation: "проверка подписей и нотарификации программ"),
        "endpointsecurityd": .init(displayName: "Служба безопасности macOS", groupKey: "system:security", explanation: "контроль доступа и событий безопасности"),
        "eslogger": .init(displayName: "Журнал безопасности macOS", groupKey: "system:security", explanation: "мониторинг системных событий безопасности"),
        "softwareupdated": .init(displayName: "Обновление macOS", groupKey: "system:updates", explanation: "проверка и загрузка системных обновлений"),
        "mobileassetd": .init(displayName: "Ресурсы macOS", groupKey: "system:updates", explanation: "загрузка шрифтов, голосов и словарей"),
        "bluetoothd": .init(displayName: "Bluetooth macOS", groupKey: "system:bluetooth", explanation: "связь с наушниками, клавиатурой и мышью"),
        "airportd": .init(displayName: "Wi‑Fi macOS", groupKey: "system:wifi", explanation: "управление беспроводным подключением"),
        "wifid": .init(displayName: "Wi‑Fi macOS", groupKey: "system:wifi", explanation: "управление беспроводным подключением"),
        "rapportd": .init(displayName: "Continuity и AirDrop", groupKey: "system:continuity", explanation: "связь между Mac, iPhone и iPad"),
        "sharingd": .init(displayName: "AirDrop и Handoff", groupKey: "system:continuity", explanation: "общий буфер, AirDrop и Handoff"),
        "airplayxpchelper": .init(displayName: "AirPlay и Sidecar", groupKey: "system:airplay", explanation: "трансляция экрана на iPad и ТВ"),

        // Network services, proxies and tunnels
        "tailscaled": .init(displayName: "Tailscale", groupKey: "process:tailscaled", explanation: "соединяет Mac с частной сетью Tailscale"),
        "cloudflared": .init(displayName: "Cloudflare Tunnel", groupKey: "process:cloudflared", explanation: "связывает локальные службы с Cloudflare"),
        "sshd": .init(displayName: "Сервер SSH", groupKey: "process:sshd", explanation: "принимает входящие подключения SSH"),
        "ssh": .init(displayName: "Клиент SSH", groupKey: "process:ssh", explanation: "создаёт защищённые сеансы и перенаправляет порты"),
        "ngrok": .init(displayName: "ngrok", groupKey: "process:ngrok", explanation: "публикует локальные службы через ngrok"),
        "bore": .init(displayName: "bore", groupKey: "process:bore", explanation: "перенаправляет TCP через сервер bore"),
        "frpc": .init(displayName: "Клиент FRP", groupKey: "process:frpc", explanation: "соединяет локальные службы с обратным прокси FRP"),
        "autossh": .init(displayName: "autossh", groupKey: "process:autossh", explanation: "поддерживает соединение SSH и возобновляет его при обрыве"),
        "cupsd": .init(displayName: "Служба печати CUPS", groupKey: "process:cupsd", explanation: "принимает задания печати и управляет принтерами"),
        "mediasharingd": .init(displayName: "Медиатека macOS", groupKey: "process:mediasharingd", explanation: "предоставляет общий доступ к медиатеке"),
        "go2rtc": .init(displayName: "go2rtc", groupKey: "process:go2rtc", explanation: "передаёт аудио и видео с камер"),
        "caddy": .init(displayName: "Caddy", groupKey: "process:caddy", explanation: "обслуживает веб-запросы и работает как обратный прокси"),
        "nginx": .init(displayName: "nginx", groupKey: "process:nginx", explanation: "обслуживает сайты и перенаправляет запросы к приложениям"),
        "haproxy": .init(displayName: "HAProxy", groupKey: "process:haproxy", explanation: "распределяет подключения между серверами"),
        "postgres": .init(displayName: "PostgreSQL", groupKey: "process:postgres", explanation: "обрабатывает запросы к базе PostgreSQL"),
        "redis-server": .init(displayName: "Redis", groupKey: "process:redis-server", explanation: "хранит данные в памяти и обрабатывает запросы Redis"),
        "socat": .init(displayName: "socat", groupKey: "process:socat", explanation: "передаёт данные между двумя сокетами или потоками"),
        "mitmproxy": .init(displayName: "mitmproxy", groupKey: "process:mitmproxy", explanation: "проксирует трафик для отладки сетевых запросов"),
        "wireguard-go": .init(displayName: "WireGuard", groupKey: "process:wireguard-go", explanation: "передаёт пакеты через зашифрованный туннель WireGuard"),
        "zerotier-one": .init(displayName: "ZeroTier", groupKey: "process:zerotier-one", explanation: "подключает Mac к виртуальной сети ZeroTier"),
        "tor": .init(displayName: "Tor", groupKey: "process:tor", explanation: "направляет соединения через сеть Tor"),
        "localtunnel": .init(displayName: "localtunnel", groupKey: "process:localtunnel", explanation: "предоставляет туннель для локального веб-сервиса"),

        // Logging, Intelligence & Background Maintenance
        "logd": .init(displayName: "Системные журналы macOS", groupKey: "system:logging", explanation: "сбор диагностических логов системы"),
        "syslogd": .init(displayName: "Системные журналы macOS", groupKey: "system:logging", explanation: "запись системных журналов"),
        "cfprefsd": .init(displayName: "Настройки приложений macOS", groupKey: "system:prefs", explanation: "чтение и сохранение параметров программ"),
        "distnoted": .init(displayName: "События приложений macOS", groupKey: "system:events", explanation: "передача системных уведомлений между программами"),
        "usereventagent": .init(displayName: "Фоновые события macOS", groupKey: "system:events", explanation: "реакция на системные триггеры и устройства"),
        "duetexpertd": .init(displayName: "Подсказки и прогноз macOS", groupKey: "system:intelligence", explanation: "фоновый анализ привычек и рекомендаций Siri"),
        "suggestd": .init(displayName: "Подсказки Siri", groupKey: "system:intelligence", explanation: "поиск событий, контактов и подсказок"),
        "knowledge-agent": .init(displayName: "База активности macOS", groupKey: "system:intelligence", explanation: "локальный учёт контекста для Siri и Экранного времени"),
        "biomesyncd": .init(displayName: "Синхронизация Siri и Focus", groupKey: "system:intelligence", explanation: "синхронизация режимов фокусирования и подсказок"),
        "triald": .init(displayName: "Эксперименты и модели macOS", groupKey: "system:intelligence", explanation: "обновление системных ML‑моделей и параметров"),
        "backgroundshortcutrunner": .init(displayName: "Быстрые команды", groupKey: "system:shortcuts", explanation: "фоновое выполнение автоматизаций Shortcuts"),

        // Compilers, Graphics Shaders & Runtimes
        "mtlcompilerservice": .init(displayName: "Компиляция шейдеров Metal", groupKey: "dev:metal", explanation: "подготовка графических шейдеров GPU", category: .development),
        "swift-frontend": .init(displayName: "Компилятор Swift", groupKey: "dev:swift", explanation: "сборка Swift‑кода", category: .development),
        "sourcekit-lsp": .init(displayName: "Анализ кода Swift", groupKey: "dev:swift", explanation: "подсветка, автодополнение и индексация кода", category: .development),
        "clang": .init(displayName: "Компилятор C/C++", groupKey: "dev:clang", explanation: "компиляция нативного кода", category: .development),
        "node": .init(displayName: "Node.js", groupKey: "process:node", explanation: "серверы, инструменты сборки и агенты JS", category: .development),
        "python3": .init(displayName: "Python", groupKey: "process:python", explanation: "скрипты, сервисы и обработка данных", category: .development),
        "python": .init(displayName: "Python", groupKey: "process:python", explanation: "скрипты, сервисы и обработка данных", category: .development),
        "ollama": .init(displayName: "Ollama", groupKey: "ai:ollama", explanation: "локальные языковые модели", category: .ai),
    ]

    public init() {}

    public func describe(executableName: String, path: String) -> ProcessDescriptor {
        var names: [String: String] = [:]
        return describe(executableName: executableName, path: path, applicationNames: &names)
    }

    func describe(executableName: String, path: String, applicationNames: inout [String: String]) -> ProcessDescriptor {
        let rawName = executableName.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : executableName
        let lowerName = rawName.lowercased()

        if let known = Self.knownProcesses[lowerName] {
            return ProcessDescriptor(
                groupKey: known.groupKey,
                displayName: known.displayName,
                explanation: known.explanation,
                category: known.category,
                explanationPriority: 100
            )
        }
        if lowerName.hasPrefix("python3."), let known = Self.knownProcesses["python3"] {
            return ProcessDescriptor(
                groupKey: known.groupKey,
                displayName: known.displayName,
                explanation: known.explanation,
                category: known.category,
                explanationPriority: 100
            )
        }

        let (helperExplanation, priority) = explanationAndPriority(for: rawName)
        if let appName = outerApplicationName(in: path, cache: &applicationNames) {
            return ProcessDescriptor(
                groupKey: "app:\(slug(appName))",
                displayName: appName,
                explanation: helperExplanation,
                category: category(for: appName),
                explanationPriority: priority
            )
        }

        let normalizedName = normalizedProcessName(rawName)
        return ProcessDescriptor(
            groupKey: "process:\(slug(normalizedName))",
            displayName: normalizedName,
            explanation: helperExplanation,
            category: category(for: normalizedName),
            explanationPriority: priority
        )
    }

    private func outerApplicationName(in path: String, cache: inout [String: String]) -> String? {
        guard !path.isEmpty else { return nil }
        guard let marker = path.range(of: ".app/", options: .caseInsensitive) else {
            if path.suffix(4).lowercased() == ".app" {
                return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            }
            return nil
        }

        let appPath = String(path[..<marker.upperBound].dropLast())
        if let cached = cache[appPath] { return cached }
        let name = Self.applicationName(at: appPath)
            ?? URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        cache[appPath] = name
        return name
    }

    // Opening a Bundle for every external app populates process-wide CFBundle caches.
    // Keep only the short display name. A localized value overrides the same key,
    // but a base display name still wins over a localized CFBundleName.
    private static func applicationName(at appPath: String) -> String? {
        let directory = open(appPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        let modern = plist(in: directory, path: "Contents/Info.plist")
        guard let info = modern ?? plist(in: directory, path: "Info.plist") else { return nil }
        let localized = localizedInfo(in: directory, resourcesPath: modern == nil ? "." : "Contents/Resources",
                                      development: info["CFBundleDevelopmentRegion"] as? String,
                                      declared: info["CFBundleLocalizations"] as? [String] ?? [])
        let display = (localized?["CFBundleDisplayName"] ?? info["CFBundleDisplayName"]) as? String
        let name = display ?? ((localized?["CFBundleName"] ?? info["CFBundleName"]) as? String)
        guard let name, name.utf8.count <= 1024 else { return nil }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    private static func localizedInfo(in directory: Int32, resourcesPath: String,
                                      development: String?, declared: [String]) -> [String: Any]? {
        let fd = openat(directory, resourcesPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        guard let resources = fdopendir(fd) else { close(fd); return nil }
        defer { closedir(resources) }
        if let base = plist(in: fd, path: "InfoPlist.strings") { return base }

        // Compiled system apps may have no InfoPlist.strings at all. Ignore
        // metadata (e.g. LocProvenance) and never use table keys as file paths.
        let table = plist(in: fd, path: "InfoPlist.loctable") ?? [:]
        var folders: [String] = []
        for _ in 0..<4096 {
            guard let entry = readdir(resources), folders.count < 256 else { break }
            let length = Int(entry.pointee.d_namlen)
            guard (7...80).contains(length) else { continue }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(length), as: UTF8.self)
            }
            guard name.hasSuffix(".lproj") else { continue }
            folders.append(String(name.dropLast(6)))
        }
        // Bundle advertises locales through .lproj folders, CFBundleLocalizations
        // and its development region, not arbitrary keys in the compiled table.
        var languages = folders + declared.prefix(256).filter { $0.utf8.count <= 74 }
        // Keep the main app's language preference (which can differ from the system's).
        // If no language matches, Foundation falls back to the first entry.
        if let development {
            languages.removeAll { $0 == development }
            languages.insert(development, at: 0)
        }
        guard !languages.isEmpty else { return nil }
        var candidates = Bundle.preferredLocalizations(from: languages)
        candidates.insert("Base", at: min(1, candidates.count))
        if let development { candidates.append(development) }
        for language in candidates {
            if let info = table[language] as? [String: Any] { return info }
            if folders.contains(language),
               let info = plist(in: fd, path: "\(language).lproj/InfoPlist.strings") { return info }
        }
        return nil
    }

    private static func plist(in directory: Int32, path: String) -> [String: Any]? {
        // Process metadata is untrusted. Never follow a link out of the app or block on a FIFO.
        let fd = openat(directory, path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 1_048_576 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: Int(info.st_size)), data.count == info.st_size else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    private func normalizedProcessName(_ rawName: String) -> String {
        let suffixes = [
            " Helper (Renderer)",
            " Helper (GPU)",
            " Helper (Plugin)",
            " Helper",
            " (Renderer)",
            " Renderer"
        ]

        var result = rawName
        for suffix in suffixes where result.hasSuffix(suffix) {
            result.removeLast(suffix.count)
            break
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Неизвестный процесс"
    }

    private func explanationAndPriority(for rawName: String) -> (String, Int) {
        let lower = rawName.lowercased()
        if lower.contains("renderer") || lower.contains("webcontent") {
            return ("вкладки и веб‑контент", 30)
        }
        if lower.contains("gpu") {
            return ("графика и видео", 20)
        }
        if lower.contains("helper") || lower.contains("plugin") || lower.contains("utility") {
            return ("служебные процессы приложения", 10)
        }
        return ("основной процесс", 50)
    }

    private func category(for name: String) -> ProcessCategory {
        let value = name.lowercased()
        if containsAny(value, ["safari", "chrome", "chromium", "brave", "firefox", "arc", "opera", "edge", "orion", "webkit", "dia", "comet"]) {
            return .browser
        }
        if containsAny(value, ["codex", "chatgpt", "claude", "ollama", "mempalace", "lm studio", "cursor", "gemini", "antigravity", "opencode", "openclaw", "hermes", "whisper", "llama", "mlx"]) {
            return .ai
        }
        if containsAny(value, ["xcode", "terminal", "iterm", "ghostty", "warp", "visual studio", "vscode", "zed", "docker", "orbstack", "git", "swift", "python", "node", "bun", "deno", "rust", "cargo", "clang", "postgres", "sqlite", "vite", "esbuild"]) {
            return .development
        }
        if containsAny(value, ["telegram", "messages", "slack", "discord", "zoom", "teams", "mail", "whatsapp", "signal"]) {
            return .communication
        }
        if containsAny(value, ["music", "spotify", "vlc", "quicktime", "photos", "photo", "tv", "iina", "obs", "figma"]) {
            return .media
        }
        if value.hasPrefix("com.apple.") || containsAny(value, ["macos", "system", "finder", "spotlight", "icloud", "time machine"]) {
            return .system
        }
        return .other
    }

    private func containsAny(_ value: String, _ needles: [String]) -> Bool {
        needles.contains { value.contains($0) }
    }

    private func slug(_ value: String) -> String {
        let folded = value.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current).lowercased()
        let scalars = folded.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(String(scalar)) : "-"
        }
        return String(scalars)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
