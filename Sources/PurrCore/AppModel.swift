import AppKit
import DiskArbitration
import Foundation
import OSLog
import PurrCoreCore
import SwiftUI

/// Runs a callback at most once when a timeout and a real completion race each other.
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func run(_ body: () -> Void) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        body()
    }
}

/// Cross-thread "only one termination reply" gate.
final class ReplyOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    var isClaimed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return claimed
    }

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

enum AppDefaults {
    static let animationEnabled = "animationEnabled"
    static let restWhenIdle = "restWhenIdle"
    static let historyEnabled = "historyEnabled"
    static let statusMetric = "statusMetric"
    static let detailedProcessInterval = "detailedProcessInterval"
    static let batteryRetentionDays = "batteryRetentionDays"
    static let smartAlertsEnabled = "smartAlertsEnabled"
    static let autoCheckUpdates = "autoCheckUpdates"
    static let appLanguage = AppLanguage.defaultsKey

    static func register() {
        UserDefaults.standard.register(defaults: [
            animationEnabled: true,
            restWhenIdle: true,
            historyEnabled: true,
            statusMetric: StatusMetric.cpu.rawValue,
            appLanguage: AppLanguage.system.rawValue,
            detailedProcessInterval: 5,
            batteryRetentionDays: 0,
            smartAlertsEnabled: false,
            autoCheckUpdates: true
        ])
    }
}

enum HardwareFocusArea: Equatable, Sendable {
    case displays
    case display(String)
    case ports
    case peripherals
    case power
}

enum ActiveSurface: Hashable {
    case popover
    case dashboard
    case settings
    case ssdHealth
}

private enum DiskChangeKind {
    case appeared
    case disappeared
    case descriptionChanged
}

// Disk Arbitration also reports physical disks with no mounted volumes.
private final class SSDDiskObserver {
    let onChange: @MainActor (DiskChangeKind) -> Void
    private let session: DASession?

    init(onChange: @escaping @MainActor (DiskChangeKind) -> Void) {
        self.onChange = onChange
        session = DASessionCreate(kCFAllocatorDefault)
        guard let session else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, ssdDiskAppeared, context)
        DARegisterDiskDisappearedCallback(session, nil, ssdDiskDisappeared, context)
        let keys = [kDADiskDescriptionVolumePathKey, kDADiskDescriptionVolumeNameKey] as CFArray
        DARegisterDiskDescriptionChangedCallback(session, nil, keys, ssdDiskDescriptionChanged, context)
        DASessionSetDispatchQueue(session, .main)
    }

    deinit {
        guard let session else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        DAUnregisterCallback(session, unsafeBitCast(ssdDiskAppeared as DADiskAppearedCallback, to: UnsafeMutableRawPointer.self), context)
        DAUnregisterCallback(session, unsafeBitCast(ssdDiskDisappeared as DADiskDisappearedCallback, to: UnsafeMutableRawPointer.self), context)
        DAUnregisterCallback(session, unsafeBitCast(ssdDiskDescriptionChanged as DADiskDescriptionChangedCallback, to: UnsafeMutableRawPointer.self), context)
        DASessionSetDispatchQueue(session, nil)
    }
}

private func notifyDiskObserver(_ disk: DADisk, kind: DiskChangeKind, context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let description = DADiskCopyDescription(disk) as? [String: Any]
    guard description?[kDADiskDescriptionDeviceInternalKey as String] as? Bool != true else { return }
    MainActor.assumeIsolated {
        Unmanaged<SSDDiskObserver>.fromOpaque(context).takeUnretainedValue().onChange(kind)
    }
}

private func ssdDiskAppeared(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    notifyDiskObserver(disk, kind: .appeared, context: context)
}

private func ssdDiskDisappeared(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    notifyDiskObserver(disk, kind: .disappeared, context: context)
}

private func ssdDiskDescriptionChanged(_ disk: DADisk, _ keys: CFArray, _ context: UnsafeMutableRawPointer?) {
    notifyDiskObserver(disk, kind: .descriptionChanged, context: context)
}

enum CatAnimationConfig {
    static let frameCount = 8
    static let baseFrameInterval: TimeInterval = 0.14
}

enum StatusMetric: String, CaseIterable, Identifiable {
    case cpu
    case gpu
    case memory
    case network
    case disk
    case thermal
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: tr("Память")
        case .network: tr("Сеть")
        case .disk: tr("Диск")
        case .thermal: tr("Нагрев")
        case .none: tr("Без подписи")
        }
    }

    func menuBarValue(for snapshot: SystemSnapshot) -> String {
        switch self {
        case .cpu:
            snapshot.availability.cpu ? MetricFormat.percent(snapshot.cpuPercent) : "—"
        case .gpu:
            snapshot.gpuPercent.map { "GPU \(MetricFormat.percent($0))" } ?? "GPU —"
        case .memory:
            snapshot.availability.memory ? "RAM \(MetricFormat.percent(snapshot.memory.usedFraction * 100))" : "RAM —"
        case .network:
            snapshot.availability.network ? "↕ \(MetricFormat.compactRate(snapshot.network.downloadBytesPerSecond + snapshot.network.uploadBytesPerSecond))" : "↕ —"
        case .disk:
            snapshot.availability.disk ? "SSD \(MetricFormat.compactRate(snapshot.disk.downloadBytesPerSecond + snapshot.disk.uploadBytesPerSecond))" : "SSD —"
        case .thermal:
            MetricFormat.thermal(snapshot.thermalState)
        case .none:
            ""
        }
    }
}

enum HistoryRange: Int, CaseIterable, Identifiable {
    case hour = 3_600
    case day = 86_400
    case week = 604_800

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .hour: tr("1 ч")
        case .day: tr("24 ч")
        case .week: tr("7 д")
        }
    }
}

/// Kept separate from the periodic CPU and memory publications. Nothing is collected at init.
@MainActor
final class NetworkServicesState: ObservableObject {
    struct TrafficKey: Hashable {
        let pid: Int32
        let startTime: UInt64
        init?(_ process: ServiceProcess) {
            guard let pid = process.pid, pid > 0, let startTime = process.startTime, startTime > 0 else { return nil }
            self.pid = pid
            self.startTime = startTime
        }
    }

    @Published private(set) var snapshot: NetworkServicesSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var includeUDP = false
    @Published private(set) var trafficDeltas: [TrafficKey: ServiceTraffic] = [:]
    @Published private(set) var trafficDeltaDuration: TimeInterval?
    private var previousTraffic: [TrafficKey: ServiceTraffic] = [:]
    private var previousTrafficDate: Date?
    private var servicesGate = ServicesCollectionGate()
    private var servicesTask: Task<Void, Never>?

    enum AccessStatus {
        case idle, checking(ServiceSelection), finished(ServiceSelection, [ServiceCheckOutcome])
    }
    @Published private(set) var accessStatus = AccessStatus.idle
    private var accessTask: Task<Void, Never>?
    private var accessGeneration: UInt64 = 0

    // Sole entry point for network checks. Refresh, selection, and visibility handlers only cancel.
    func checkAccess(_ plan: ServiceAccessPlan, selection: ServiceSelection, snapshotDate: Date) {
        guard servicesGate.isActive, !isLoading, snapshot?.date == snapshotDate else { return }
        cancelAccessCheck()
        let generation = accessGeneration
        accessStatus = .checking(selection)
        accessTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let outcomes = await plan.run()
            guard !Task.isCancelled, let self, self.accessGeneration == generation,
                  self.servicesGate.isActive, self.snapshot?.date == snapshotDate else { return }
            self.accessStatus = .finished(selection, outcomes)
            self.accessTask = nil
        }
    }

    func cancelAccessCheck() {
        accessGeneration &+= 1
        accessTask?.cancel()
        accessTask = nil
        if case .idle = accessStatus { return }
        accessStatus = .idle
    }

    func trafficDelta(for process: ServiceProcess) -> ServiceTraffic? {
        guard let key = TrafficKey(process) else { return nil }
        return trafficDeltas[key]
    }

    func setServicesContext(visible: Bool? = nil, selected: Bool? = nil) {
        if visible == false || selected == false { cancelAccessCheck() }
        applyServicesAction(servicesGate.update(visible: visible, selected: selected))
    }

    func setServicesUDP(_ enabled: Bool) {
        guard enabled != includeUDP else { return }
        includeUDP = enabled
        refreshServices()
    }

    func refreshServices() {
        applyServicesAction(servicesGate.refresh())
    }

    private func applyServicesAction(_ action: ServicesCollectionGate.Action) {
        guard action != .none else { return }
        cancelAccessCheck()
        servicesTask?.cancel()
        servicesTask = nil
        guard case let .collect(generationID) = action else {
            isLoading = false
            previousTraffic = [:]
            previousTrafficDate = nil
            trafficDeltas = [:]
            trafficDeltaDuration = nil
            return
        }
        isLoading = true
        servicesTask = Task { [weak self, includeUDP] in
            let snapshot = await NetworkServicesCollector.collect(includeUDP: includeUDP) { [weak self] inventory in
                guard !Task.isCancelled, let self, self.servicesGate.accepts(generationID) else { return }
                self.snapshot = inventory
                self.isLoading = false
            }
            guard !Task.isCancelled, let self, self.servicesGate.finish(generationID) else { return }
            if let snapshot, snapshot.trafficState == .available {
                self.recordTrafficSample(from: snapshot)
            } else {
                self.trafficDeltas = [:]
                self.trafficDeltaDuration = nil
            }
            self.snapshot = snapshot
            self.isLoading = false
            self.servicesTask = nil
        }
    }

    private func recordTrafficSample(from snapshot: NetworkServicesSnapshot) {
        let now = Date()
        var current: [TrafficKey: ServiceTraffic] = [:]
        for listener in snapshot.listeners {
            if let key = TrafficKey(listener.process), let traffic = listener.process.traffic {
                current[key] = traffic
            }
        }
        for tunnel in snapshot.tunnels {
            if let key = TrafficKey(tunnel.process), let traffic = tunnel.process.traffic {
                current[key] = traffic
            }
        }
        var deltas: [TrafficKey: ServiceTraffic] = [:]
        if !previousTraffic.isEmpty {
            for (key, traffic) in current {
                if let old = previousTraffic[key], let delta = traffic.delta(since: old) {
                    deltas[key] = delta
                }
            }
            if let prevDate = previousTrafficDate {
                let elapsed = now.timeIntervalSince(prevDate)
                trafficDeltaDuration = elapsed >= 1 ? elapsed : nil
            } else {
                trafficDeltaDuration = nil
            }
        } else {
            trafficDeltaDuration = nil
        }
        trafficDeltas = deltas
        previousTraffic = current
        previousTrafficDate = now
    }

    deinit { servicesTask?.cancel(); accessTask?.cancel() }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var snapshot = SystemSnapshot.empty
    @Published private(set) var historyPoints: [HistoryPoint] = []
    @Published private(set) var taskMarkers: [TaskMarker] = []
    @Published private(set) var historicalCPUProcessGroups: [ProcessGroupSample] = []
    @Published private(set) var historicalMemoryProcessGroups: [ProcessGroupSample] = []
    @Published private(set) var databaseSizeBytes: UInt64 = 0
    @Published private(set) var ssd: SSDSnapshot?
    @Published private(set) var ssdHealth: SSDHealthSnapshot?
    @Published private(set) var ssdHealthLoading = false
    @Published private(set) var ssdHealthError: String?
    @Published private(set) var externalSSDHealth: [ExternalSSDHealthReport] = []
    @Published private(set) var externalSSDHealthError: String?
    @Published private(set) var battery: BatterySnapshot?
    @Published private(set) var usageReport = UsageReport.empty
    @Published private(set) var isPetResting = false
    @Published private(set) var processWatch: ProcessWatch?
    private let exitWatcher = ProcessExitWatcher()
    private var watchAuthorization: Task<Bool, Never>?

    enum ProcessWatch {
        case watching(name: String, pid: Int32)
        case exited(name: String, pid: Int32)
        case unavailable

        var message: String {
            switch self {
            case let .watching(name, pid): tr("Жду завершения: %@ · PID %@", tr(name), String(pid))
            case let .exited(name, pid): tr("Процесс завершился: %@ · PID %@", tr(name), String(pid))
            case .unavailable: tr("Не удалось подтвердить процесс. Выберите его снова.")
            }
        }
    }
    let networkServices = NetworkServicesState()
    @Published private(set) var hardware = HardwareSnapshot.empty
    @Published private(set) var hardwareLoading = false
    @Published private(set) var diagnosticVerdict: DiagnosticVerdict?
    @Published var dockBaseline: DockComparisonSnapshot?
    @Published var haPowerConfig = HomeAssistantPlugConfig()
    @Published var requestedDashboardSection: DashboardSection?
    @Published var requestedHardwareFocus: HardwareFocusArea?

    var hasInternalBattery: Bool {
        battery != nil
    }
    @Published private(set) var petPhoto: NSImage?
    @Published private(set) var petAnimation: [CGImage]?
    @Published private(set) var importingPetAsset = false
    @Published private(set) var petPhotoError: String?
    @Published private(set) var historyError: String?
    @Published var selectedRange: HistoryRange = .day {
        didSet {
            if activeSurfaces.contains(.dashboard) {
                refreshDisplayedHistory()
                Task { await reloadHistory(includeChartHistory: true) }
            }
        }
    }

    private let sampler = SystemSampler()
    private let ssdHealthReader = SSDHealthReader()
    private let hardwareInspector = HardwareInspector()
    private let haPowerClient = HomeAssistantPowerClient()
    private let usageLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PurrCore", category: "Usage")
    private let store: HistoryStore?
    private let petPhotoStore: PetPhotoStore?
    private let petAnimationStore: PetAnimationStore?
    private var usageTracker = UsageTracker()
    private var livePoints: [HistoryPoint] = []
    private var cachedDisplayedHistory: [HistoryPoint] = []
    private var historyReloadRevision = 0
    private var monitorTask: Task<Void, Never>?
    private var lastSSDHealthRefresh = Date.distantPast
    private var lastHardwareRefresh = Date.distantPast
    private var ssdHealthRevision = 0
    private var ssdRefreshPending = false
    private var ssdHealthNeedsRefresh = false
    private var ssdDebounceTask: Task<Void, Never>?
    private var diskObserver: SSDDiskObserver?
    private var isPreparingForTermination = false
    private(set) var hasPreparedForTermination = false
    private var isTerminationPreparationFinished = false
    private var terminationWaiters: [@Sendable () -> Void] = []
    private var activeSurfaces: Set<ActiveSurface> = []
    private var forceProcessSampleNextTick = false
    private var idleSince: Date?
    private var highPressure = SustainedLoadStreak()
    private var highCPU = SustainedLoadStreak()
    private var smartAlertTracker = SmartAlertTracker()

    private static let dockBaselineDefaultsKey = "purrcore.dockBaseline.v1"
    private static let haPowerConfigDefaultsKey = "purrcore.haPowerConfig.v1"

    private var isProcessSurfaceActive: Bool {
        activeSurfaces.contains(.popover) || activeSurfaces.contains(.dashboard)
    }

    private var isSSDSurfaceActive: Bool {
        activeSurfaces.contains(.ssdHealth) || activeSurfaces.contains(.settings)
    }

    private var hasVisibleHistorySurface: Bool {
        activeSurfaces.contains(.dashboard) || activeSurfaces.contains(.popover) || activeSurfaces.contains(.settings)
    }

    init() {
        AppDefaults.register()
        petPhotoStore = (try? RuntimePaths.applicationSupportDirectory()).map(PetPhotoStore.init)
        petAnimationStore = (try? RuntimePaths.applicationSupportDirectory()).map(PetAnimationStore.init)
        if let petPhotoStore {
            do {
                if let image = try petPhotoStore.load() {
                    petPhoto = NSImage(cgImage: image, size: .zero)
                }
            } catch {
                petPhotoError = tr(error.localizedDescription)
            }
        }
        if let petAnimationStore {
            do {
                petAnimation = try petAnimationStore.load()
            } catch {
                petPhotoError = tr(error.localizedDescription)
            }
        }
        do {
            store = try HistoryStore(url: RuntimePaths.historyDatabaseURL())
        } catch {
            store = nil
            historyError = tr(error.localizedDescription)
        }
        battery = StorageAndPowerSampler.sampleBattery()
        if let data = UserDefaults.standard.data(forKey: Self.dockBaselineDefaultsKey),
           let savedBaseline = try? JSONDecoder().decode(DockComparisonSnapshot.self, from: data)
        {
            dockBaseline = savedBaseline
        }
        if let data = UserDefaults.standard.data(forKey: Self.haPowerConfigDefaultsKey),
           let savedHA = try? JSONDecoder().decode(HomeAssistantPlugConfig.self, from: data)
        {
            haPowerConfig = savedHA
        }
        diskObserver = SSDDiskObserver { [weak self] kind in
            self?.handleExternalDiskChange(kind)
        }
        refreshSSDHealth()
        refreshHardware(force: true)
        start()
    }

    deinit {
        monitorTask?.cancel()
        ssdDebounceTask?.cancel()
    }

    func watchUntilExit(_ sample: ProcessGroupSample) {
        guard let pid = sample.representativePID else { return }
        let name = sample.displayName
        let armed = exitWatcher.watch(sample) { [weak self] outcome in
            guard let self else { return }
            let authorization = self.watchAuthorization
            self.watchAuthorization = nil
            switch outcome {
            case .exited:
                self.processWatch = .exited(name: name, pid: pid)
                SmartAlertNotifier.postProcessExit(name: tr(name), pid: pid, authorization: authorization)
            case .unavailable:
                self.processWatch = .unavailable
            }
        }
        processWatch = armed ? .watching(name: name, pid: pid) : .unavailable
        watchAuthorization = armed ? SmartAlertNotifier.requestAuthorizationIfNeeded() : nil
    }

    func clearProcessWatch() {
        exitWatcher.cancel()
        watchAuthorization = nil
        processWatch = nil
    }

    func setSurface(_ surface: ActiveSurface, active: Bool) {
        if active {
            let inserted = activeSurfaces.insert(surface).inserted
            switch surface {
            case .dashboard:
                forceProcessSampleNextTick = true
                refreshDisplayedHistory()
                refreshHardware(force: false)
                Task { await reloadHistory(includeChartHistory: true) }
            case .popover:
                forceProcessSampleNextTick = true
                ssd = StorageAndPowerSampler.sampleSSD()
                refreshHardware(force: false)
                Task { await reloadHistory(includeChartHistory: false) }
            case .settings:
                Task { await reloadHistory(includeChartHistory: false) }
                refreshSSDHealthIfStale(threshold: 15)
            case .ssdHealth:
                refreshSSDHealthIfStale(threshold: 15)
            }
            if inserted, surface == .popover || surface == .dashboard {
                battery = StorageAndPowerSampler.sampleBattery()
            }
        } else {
            activeSurfaces.remove(surface)
        }
    }

    func importPetPhoto(from url: URL) {
        guard !importingPetAsset else { return }
        guard let petPhotoStore else {
            petPhotoError = tr("Не удалось открыть локальное хранилище фото.")
            return
        }
        importingPetAsset = true
        petPhotoError = nil
        Task { @MainActor in
            let scopedAccess = url.startAccessingSecurityScopedResource()
            defer {
                if scopedAccess { url.stopAccessingSecurityScopedResource() }
                importingPetAsset = false
            }
            do {
                let image = try await Task.detached(priority: .userInitiated) {
                    try petPhotoStore.importPhoto(from: url)
                }.value
                petPhoto = NSImage(cgImage: image, size: .zero)
            } catch {
                petPhotoError = tr(error.localizedDescription)
            }
        }
    }

    func importPetAnimation(from url: URL) {
        guard !importingPetAsset, let petAnimationStore else { return }
        importingPetAsset = true
        petPhotoError = nil
        Task { @MainActor in
            let scopedAccess = url.startAccessingSecurityScopedResource()
            defer {
                if scopedAccess { url.stopAccessingSecurityScopedResource() }
                importingPetAsset = false
            }
            do {
                let processed = try await Task.detached(priority: .userInitiated) {
                    try petAnimationStore.importProcessedAnimation(from: url)
                }.value
                petAnimation = processed.frames
            } catch {
                petPhotoError = tr(error.localizedDescription)
            }
        }
    }

    func applyProcessedPet(_ processed: PetProcessedSprite) async throws {
        guard let petAnimationStore else { throw PetAnimationError.invalidImage }
        importingPetAsset = true
        petPhotoError = nil
        defer { importingPetAsset = false }
        let frames = try await Task.detached(priority: .userInitiated) {
            try petAnimationStore.saveProcessedAnimation(processed)
        }.value
        petAnimation = frames
    }

    func resetPetAnimation() {
        guard !importingPetAsset, let petAnimationStore else { return }
        do {
            try petAnimationStore.reset()
            petAnimation = nil
            petPhotoError = nil
        } catch {
            petPhotoError = tr(error.localizedDescription)
        }
    }

    func resetPetPhoto() {
        guard !importingPetAsset, let petPhotoStore else { return }
        do {
            try petPhotoStore.reset()
            petPhoto = nil
            petPhotoError = nil
        } catch {
            petPhotoError = tr(error.localizedDescription)
        }
    }

    /// Works in any web/mobile AI chat (ChatGPT, Gemini, Claude, Grok, etc.) without Codex or local paths.
    var universalChatPetPrompt: String {
        tr("Используй прикреплённое фото как образец внешности питомца (сохрани окрас, пропорции и особенности).\nНарисуй ОДНО горизонтальное изображение-спрайтшит (формат 16:9 или 2:1): сетка 4 столбца × 2 строки (8 равных ячеек), строгий порядок чтения слева направо, сверху вниз.\n8 плавно перетекающих фаз ОДНОГО полного циклического бега вправо (кадр 8 мягко замыкается на кадр 1): 1 — толчок вперёд, 2 — фаза разгона, 3 — вытянутый полёт, 4 — вынос передних лап к земле, 5 — опора спереди, 6 — группировка, 7 — плотный поджим, 8 — выход на новый толчок (адаптируй естественную походку, если питомец прыгает или летает).\nОДИНАКОВЫЙ размер тела и головы во всех 8 кадрах, фиксированная боковая камера, голова и корпус на ровной линии, чёткий контур, свободные поля внутри каждой ячейки (хвост и лапы не касаются соседних ячеек).\nБез текста, цифр, рамок, линий сетки, теней, земли и других животных.\nФон: прозрачный PNG; если генератор не умеет прозрачность — чистый плоский однотонный контрастный фон (например, чистый белый или однотонный светло-зелёный, НЕ шахматка).\nЕсли ты текстовая модель и не генерируешь картинки, верни готовый промпт для генератора изображений и честно скажи об этом.")
    }

    /// Optional prompt for file-aware local AI agents (Codex, Claude Code, Antigravity, etc.).
    var petGenerationPrompt: String? {
        guard petPhoto != nil, let petPhotoStore else { return nil }
        return tr("Создай бегущего питомца для PurrCore. Фото-референс на этом Mac:\n%@\n\nИспользуй фото как референс внешности, сохрани окрас, пропорции и особенности питомца.\nСоздай горизонтальный спрайтшит PNG (формат 16:9 или 2:1): сетка 4 столбца × 2 строки (8 равных ячеек) в строгом порядке чтения на прозрачном либо чистом однотонном фоне (не шахматка).\n8 плавно перетекающих фаз одного циклического бега вправо (кадр 8 плавно замыкается на кадр 1): 1 — толчок, 2 — разгон, 3 — вытянутый полёт, 4 — вынос передних лап, 5 — опора, 6 — группировка, 7 — поджим, 8 — выход на толчок.\nВ каждом кадре одинаковый масштаб тела и головы, фиксированная боковая камера, чёткий контур и свободные поля внутри ячеек.\nБез текста, цифр, сетки, рамок, теней, земли и других животных.\nСохрани готовый файл и укажи путь для импорта в студию питомца PurrCore.", String(describing: petPhotoStore.referencePhotoURL.path))
    }

    func showPetReferenceInFinder() {
        guard petPhoto != nil, let petPhotoStore else { return }
        NSWorkspace.shared.activateFileViewerSelecting([petPhotoStore.referencePhotoURL])
    }

    var displayedHistory: [HistoryPoint] {
        cachedDisplayedHistory
    }

    private func refreshDisplayedHistory() {
        let until = Date()
        cachedDisplayedHistory = HistoryPoint.mergedAndDownsampled(
            stored: historyPoints,
            live: livePoints,
            since: until.addingTimeInterval(-Double(selectedRange.rawValue)),
            until: until,
            maximumCount: 720
        )
    }

    func reloadHistory(includeChartHistory: Bool = true) async {
        guard let store else { return }
        historyReloadRevision += 1
        let revision = historyReloadRevision
        let range = selectedRange
        let now = Date()
        let since = now.addingTimeInterval(-Double(range.rawValue))
        let calendar = Calendar.autoupdatingCurrent
        let usageSince = calendar.date(
            byAdding: .day,
            value: -6,
            to: calendar.startOfDay(for: now)
        ) ?? now.addingTimeInterval(-6 * 86_400)

        do {
            async let size = store.databaseSizeBytes()
            async let usage = store.loadUsageReport(
                since: usageSince,
                until: now,
                calendar: calendar
            )

            if includeChartHistory {
                let systemUntil = livePoints.first.map {
                    Date(timeIntervalSince1970: $0.timestamp.timeIntervalSince1970.nextDown)
                } ?? now
                async let points: [HistoryPoint] = systemUntil >= since
                    ? store.loadSystemHistory(since: since, until: systemUntil, maxPoints: 720)
                    : []
                async let markers = store.loadTaskMarkers(since: since, until: now)
                async let cpuProcesses = store.loadTopProcessGroups(since: since, until: now, sortBy: .cpu, limit: 16)
                async let memProcesses = store.loadTopProcessGroups(since: since, until: now, sortBy: .memory, limit: 16)

                let loadedPoints = try await points
                let loadedMarkers = try await markers
                let loadedCPUProcesses = try await cpuProcesses
                let loadedMemProcesses = try await memProcesses
                let loadedSize = await size
                let loadedUsage = try await usage
                guard revision == historyReloadRevision, selectedRange == range else { return }
                historyPoints = loadedPoints
                taskMarkers = loadedMarkers
                historicalCPUProcessGroups = loadedCPUProcesses
                historicalMemoryProcessGroups = loadedMemProcesses
                databaseSizeBytes = loadedSize
                usageReport = loadedUsage
                historyError = nil
                refreshDisplayedHistory()
            } else {
                let loadedSize = await size
                let loadedUsage = try await usage
                guard revision == historyReloadRevision else { return }
                databaseSizeBytes = loadedSize
                usageReport = loadedUsage
                historyError = nil
            }
        } catch {
            guard revision == historyReloadRevision else { return }
            historyError = tr(error.localizedDescription)
        }
    }

    func handleSystemWillSleep() {
        resetAlertStreaks()
        let currentBattery = StorageAndPowerSampler.sampleBattery()
        battery = currentBattery
        usageTracker.suspend(at: .now, battery: currentBattery)
        usageLogger.info("System sleep: closed awake segment")
        Task { [weak self] in
            guard let self else { return }
            await self.persistUsage(reload: self.hasVisibleHistorySurface)
        }
    }

    func handleSystemDidWake() {
        resetAlertStreaks()
        let currentBattery = StorageAndPowerSampler.sampleBattery()
        battery = currentBattery
        usageTracker.resume(at: .now, battery: currentBattery)
        usageLogger.info("System wake: started awake segment")
        refreshHardware(force: true)
        Task { [weak self] in
            guard let self else { return }
            await self.persistUsage(reload: self.hasVisibleHistorySurface)
        }
    }

    private func resetAlertStreaks() {
        highCPU = SustainedLoadStreak()
        highPressure = SustainedLoadStreak()
        smartAlertTracker.resetSustainedStreaks()
        updateDiagnosticVerdict(now: .now)
    }

    func refreshHardware(force: Bool = false) {
        if !force && Date().timeIntervalSince(lastHardwareRefresh) < 8 {
            return
        }
        guard !hardwareLoading else { return }
        hardwareLoading = true
        lastHardwareRefresh = .now

        let inspector = hardwareInspector
        let config = haPowerConfig
        let client = haPowerClient

        Task { [weak self] in
            async let plugReading: HomeAssistantPlugReading? = config.isConfigured
                ? await client.fetchReading(config: config)
                : nil
            let sampled = await Task.detached(priority: .utility) {
                inspector.sample(externalPlug: nil)
            }.value
            let resolvedPlug = await plugReading
            guard let self else { return }
            self.hardwareLoading = false
            guard config == self.haPowerConfig else {
                self.refreshHardware(force: true)
                return
            }
            let combined = HardwareSnapshot(
                capturedAt: sampled.capturedAt,
                displays: sampled.displays,
                ports: sampled.ports,
                peripherals: sampled.peripherals,
                builtInPower: sampled.builtInPower,
                externalPlug: resolvedPlug,
                macModelLabel: sampled.macModelLabel,
                macSymbolName: sampled.macSymbolName,
                macFormFactor: sampled.macFormFactor
            )
            self.hardware = combined
            self.updateDiagnosticVerdict(now: combined.capturedAt)
        }
    }

    func saveDockBaseline(for display: DisplayInspection) {
        let baseline = DockComparisonSnapshot(from: display)
        dockBaseline = baseline
        if let data = try? JSONEncoder().encode(baseline) {
            UserDefaults.standard.set(data, forKey: Self.dockBaselineDefaultsKey)
        }
    }

    func clearDockBaseline() {
        dockBaseline = nil
        UserDefaults.standard.removeObject(forKey: Self.dockBaselineDefaultsKey)
    }

    func saveHomeAssistantPowerConfig(_ config: HomeAssistantPlugConfig, token: String?) -> Bool {
        if let token, !HomeAssistantTokenStore.saveToken(token, origin: config.baseURL) { return false }
        haPowerConfig = config
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Self.haPowerConfigDefaultsKey)
        }
        refreshHardware(force: true)
        return true
    }

    private func updateDiagnosticVerdict(now: Date) {
        let next = DiagnosticVerdictEngine.evaluate(
            snapshot: snapshot,
            hardware: hardware,
            sustainedPressureSeconds: highPressure.duration,
            sustainedHighCPUSeconds: highCPU.duration,
            now: now
        )
        if diagnosticVerdict != next {
            diagnosticVerdict = next
        }
    }

    func prepareForTermination() async {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce()
            let resume: @Sendable () -> Void = { once.run { continuation.resume() } }
            // The updater must never await a hung SQLite flush forever; it already owns a
            // watchdog after this point, and the user is waiting on a relaunch.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 8, execute: resume)
            beginTerminationPreparation(completion: resume)
        }
    }

    func beginTerminationPreparation(completion: @escaping @Sendable () -> Void) {
        if isTerminationPreparationFinished {
            hasPreparedForTermination = true
            completion()
            return
        }
        terminationWaiters.append(completion)
        guard !isPreparingForTermination else { return }
        isPreparingForTermination = true
        clearProcessWatch()
        networkServices.setServicesContext(visible: false)
        monitorTask?.cancel()
        ssdDebounceTask?.cancel()
        let currentBattery = StorageAndPowerSampler.sampleBattery()
        battery = currentBattery
        usageTracker.suspend(at: .now, battery: currentBattery)
        let batch = usageTracker.persistenceBatch()
        guard let store else {
            finishTerminationPreparation()
            return
        }
        let logger = usageLogger
        let finishingModel = self
        Task.detached(priority: .userInitiated) {
            let saved: Bool
            do {
                try await store.saveUsageBatch(batch)
                try await store.checkpointAndTruncate()
                logger.info("Termination: usage state flushed and WAL truncated")
                saved = true
            } catch {
                logger.error("Termination flush failed: \(error.localizedDescription, privacy: .public)")
                saved = false
            }
            await MainActor.run {
                // A failed write keeps the batch pending for the next tick instead of claiming
                // it was persisted.
                finishingModel.finishTerminationPreparation(acknowledge: saved ? batch : nil)
            }
        }
    }

    func cancelTerminationPreparation() {
        guard isPreparingForTermination || isTerminationPreparationFinished else { return }
        isPreparingForTermination = false
        isTerminationPreparationFinished = false
        hasPreparedForTermination = false
        terminationWaiters.removeAll()
        usageTracker.resume(at: .now, battery: StorageAndPowerSampler.sampleBattery())
        start()
    }

    private func finishTerminationPreparation(acknowledge batch: UsagePersistenceBatch? = nil) {
        isTerminationPreparationFinished = true
        hasPreparedForTermination = true
        if let batch { usageTracker.acknowledgePersistence(of: batch) }
        let waiters = terminationWaiters
        terminationWaiters.removeAll()
        waiters.forEach { $0() }
    }

    func refreshSSDHealthIfStale(threshold: TimeInterval) {
        if ssdHealth == nil || ssdHealthNeedsRefresh || Date().timeIntervalSince(lastSSDHealthRefresh) >= threshold {
            refreshSSDHealth()
        }
    }

    func refreshSSDHealth() {
        guard !ssdHealthLoading else {
            ssdRefreshPending = true
            return
        }
        ssdHealthLoading = true
        ssdHealthNeedsRefresh = false
        ssdHealthError = nil
        externalSSDHealthError = nil
        lastSSDHealthRefresh = .now
        let reader = ssdHealthReader
        let revision = ssdHealthRevision

        Task { [weak self] in
            let results = await Task.detached(priority: .utility) {
                (Result { try reader.read() }, Result { try reader.readExternalDisks() })
            }.value
            guard let self else { return }
            if revision == ssdHealthRevision {
                switch results.0 {
                case .success(let health): ssdHealth = health
                case .failure(let error):
                    ssdHealth = nil
                    ssdHealthError = tr(error.localizedDescription)
                }
                switch results.1 {
                case .success(let disks): externalSSDHealth = disks
                case .failure(let error):
                    externalSSDHealth = []
                    externalSSDHealthError = tr(error.localizedDescription)
                }
            }
            ssdHealthLoading = false
            if ssdRefreshPending {
                ssdRefreshPending = false
                if isSSDSurfaceActive {
                    refreshSSDHealth()
                } else {
                    ssdHealthNeedsRefresh = true
                }
            }
        }
    }

    private func handleExternalDiskChange(_ kind: DiskChangeKind) {
        if kind == .disappeared {
            ssdHealthRevision += 1
            externalSSDHealth = []
        }
        guard isSSDSurfaceActive else {
            ssdHealthNeedsRefresh = true
            return
        }
        ssdDebounceTask?.cancel()
        ssdDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            if self.ssdHealthLoading {
                self.ssdRefreshPending = true
            } else {
                self.refreshSSDHealth()
            }
        }
    }

    private func start() {
        monitorTask = Task { [weak self] in
            await self?.monitorLoop()
        }
    }

    private func monitorLoop() async {
        var tick = 0
        await initializeUsageTracking()
        await maintainHistory()

        while !Task.isCancelled {
            let historyEnabled = UserDefaults.standard.bool(forKey: AppDefaults.historyEnabled)
            let processInterval = max(UserDefaults.standard.integer(forKey: AppDefaults.detailedProcessInterval), 5)
            let shouldPersistProcesses = historyEnabled && tick > 0 && tick.isMultiple(of: 60)
            let includeProcesses: Bool
            if tick == 0 || tick == 1 || forceProcessSampleNextTick || shouldPersistProcesses {
                includeProcesses = true
                forceProcessSampleNextTick = false
            } else if isProcessSurfaceActive {
                includeProcesses = tick.isMultiple(of: processInterval)
            } else {
                includeProcesses = false
            }

            let sampled = await sampler.sample(includeProcesses: includeProcesses)
            snapshot = sampled
            highPressure.observe(sampled.availability.memory && sampled.memory.pressure != .normal, at: sampled.timestamp)
            highCPU.observe(sampled.availability.cpu && sampled.cpuPercent >= SmartAlertTracker.highCPUThresholdPercent, at: sampled.timestamp)
            updateDiagnosticVerdict(now: sampled.timestamp)

            if activeSurfaces.contains(.dashboard) && tick > 0 && tick.isMultiple(of: 10) {
                refreshHardware(force: false)
            }

            // A failed CPU read must not look like an idle machine: keep the current rest state.
            if sampled.availability.cpu {
                let restEnabled = UserDefaults.standard.bool(forKey: AppDefaults.restWhenIdle)
                let restEval = CatSpeedPolicy.evaluateRestState(
                    cpuPercent: sampled.cpuPercent,
                    idleSince: idleSince,
                    now: sampled.timestamp,
                    currentlyResting: isPetResting,
                    restWhenIdleEnabled: restEnabled
                )
                idleSince = restEval.updatedIdleSince
                if isPetResting != restEval.resting {
                    isPetResting = restEval.resting
                }
            }

            if isSSDSurfaceActive && Date().timeIntervalSince(lastSSDHealthRefresh) >= 60 {
                refreshSSDHealth()
            }
            if tick == 0 || tick.isMultiple(of: 60) || (includeProcesses && activeSurfaces.contains(.popover)) {
                ssd = StorageAndPowerSampler.sampleSSD()
            }
            if UserDefaults.standard.bool(forKey: AppDefaults.smartAlertsEnabled) {
                let alertEvents = smartAlertTracker.evaluate(
                    snapshot: sampled,
                    ssd: ssd,
                    now: sampled.timestamp
                )
                for event in alertEvents {
                    SmartAlertNotifier.post(event)
                }
            } else {
                smartAlertTracker.reset()
            }
            if tick == 0 || (battery != nil && tick.isMultiple(of: 5)) || (battery == nil && tick.isMultiple(of: 60)) {
                battery = StorageAndPowerSampler.sampleBattery()
            }
            usageTracker.observe(at: sampled.timestamp, battery: battery)

            livePoints.append(HistoryPoint(snapshot: sampled))
            if livePoints.count > 3_600 {
                livePoints.removeFirst(livePoints.count - 3_600)
            }
            if activeSurfaces.contains(.dashboard) {
                refreshDisplayedHistory()
            }

            if historyEnabled, let store {
                do {
                    if tick.isMultiple(of: 15) {
                        try await store.addSystemSample(sampled)
                    }
                    if shouldPersistProcesses {
                        let toPersist = Self.processesToPersist(from: sampled.processes)
                        try await store.addProcessSamples(toPersist, at: sampled.timestamp)
                    }
                } catch {
                    historyError = tr(error.localizedDescription)
                }
            }

            if tick > 0, tick.isMultiple(of: 3_600) {
                await maintainHistory()
            }
            if tick.isMultiple(of: 15) {
                await persistUsage(reload: hasVisibleHistorySurface)
            }

            tick += 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private static func processesToPersist(from processes: [ProcessGroupSample]) -> [ProcessGroupSample] {
        var selected: [String: ProcessGroupSample] = [:]
        selected.reserveCapacity(20)
        for sample in processes.sorted(by: { $0.cpuPercent > $1.cpuPercent }).prefix(10) {
            selected[sample.groupKey] = sample
        }
        for sample in processes.sorted(by: { $0.residentBytes > $1.residentBytes }).prefix(10) {
            selected[sample.groupKey] = sample
        }
        return Array(selected.values)
    }

    func setBatteryRetention(days: Int) {
        guard [0, 30, 90, 365].contains(days) else { return }
        UserDefaults.standard.set(days, forKey: AppDefaults.batteryRetentionDays)
        Task { await maintainHistory() }
    }

    func requestImmediateProcessRefresh() {
        forceProcessSampleNextTick = true
    }

    func updateRestPreference(enabled: Bool) {
        if !enabled {
            idleSince = nil
            isPetResting = false
        }
    }

    private func maintainHistory() async {
        guard let store else { return }
        do {
            try await store.purge(olderThan: Date().addingTimeInterval(-604_800))
            let days = UserDefaults.standard.integer(forKey: AppDefaults.batteryRetentionDays)
            if [30, 90, 365].contains(days) {
                try await store.purgeBatterySessions(endedBefore: Date().addingTimeInterval(-Double(days) * 86_400))
            }
            if hasVisibleHistorySurface {
                await reloadHistory(includeChartHistory: activeSurfaces.contains(.dashboard))
            }
        } catch {
            historyError = tr(error.localizedDescription)
        }
    }

    private func initializeUsageTracking() async {
        let currentBattery = battery ?? StorageAndPowerSampler.sampleBattery()
        battery = currentBattery
        if let store {
            do {
                let active = try await store.loadActiveBatterySession()
                usageTracker = UsageTracker(activeBatterySession: active)
                usageTracker.resume(at: .now, battery: currentBattery)
                usageLogger.info("Usage tracking initialized; restored battery session: \(active != nil)")
                return
            } catch {
                historyError = tr(error.localizedDescription)
                usageLogger.error("Usage restore failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        usageTracker = UsageTracker()
        usageTracker.resume(at: .now, battery: currentBattery)
    }

    private func persistUsage(reload: Bool) async {
        guard let store else { return }
        let batch = usageTracker.persistenceBatch()
        do {
            try await store.saveUsageBatch(batch)
            usageTracker.acknowledgePersistence(of: batch)
            if reload {
                await reloadHistory(includeChartHistory: activeSurfaces.contains(.dashboard))
            }
        } catch {
            historyError = tr(error.localizedDescription)
            usageLogger.error("Usage persistence failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
