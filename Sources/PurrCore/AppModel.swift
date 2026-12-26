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
    static let ignoreReduceMotion = "ignoreReduceMotion"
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
            ignoreReduceMotion: false,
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
    private var historyPoints: [HistoryPoint] = []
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
    @Published private(set) var petAssets = PetAssetState()
    private var photoValidation: Task<Void, Never>?
    @Published private(set) var petAnimation: [CGImage]?
    @Published private(set) var importingPetAsset = false
    @Published private var storageError: String?
    func isLoading(_ read: MonitorDemand.Read) -> Bool { reads[read] != nil }
    func error(for read: MonitorDemand.Read) -> String? { requests[errorFor: read] ?? storageError }
    @Published var selectedRange: HistoryRange = .day {
        didSet {
            guard oldValue != selectedRange else { return }
            historyPoints = []
            taskMarkers = []
            historicalCPUProcessGroups = []
            historicalMemoryProcessGroups = []
            updateHistory(refresh: [.charts, .taskMarkers, .historicalCPU, .historicalMemory])
        }
    }

    private let sampler = SystemSampler()
    private let ssdHealthReader = SSDHealthReader()
    private lazy var hardwareInspector = HardwareInspector()
    private lazy var haPowerClient = HomeAssistantPowerClient()
    private let usageLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PurrCore", category: "Usage")
    private let store: HistoryStore?
    private let petPhotoStore: PetPhotoStore?
    private let petAnimationStore: PetAnimationStore?
    private var usageTracker = UsageTracker()
    private var livePoints: [HistoryPoint] = []
    private var cachedDisplayedHistory: [HistoryPoint] = []
    private static let chartPointLimit = 720
    @Published private var projectedHistory = HistorySeries()
    var hasChartConsumer: Bool { requests.active.contains(.charts) }
    var chartSeries: HistorySeries { error(for: .charts) == nil ? projectedHistory : HistorySeries() }
    private var demand = MonitorDemand()
    @Published private var requests = HistoryRequests()
    private var reads: [MonitorDemand.Read: Task<Void, Never>] = [:]
    private var monitorTask: Task<Void, Never>?
    private var lastSSDHealthRefresh = Date.distantPast
    private var lastHardwareRefresh = Date.distantPast
    private var ssdGate = SSDRefreshGate()
    private var hardwareRevision = 0
    var hasHardwareSnapshot: Bool { hardware.capturedAt != .distantPast }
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
        !requests.active.isEmpty
    }

    init() {
        AppDefaults.register()
        petPhotoStore = (try? RuntimePaths.applicationSupportDirectory()).map(PetPhotoStore.init)
        petAnimationStore = (try? RuntimePaths.applicationSupportDirectory()).map(PetAnimationStore.init)
        do {
            store = try HistoryStore(url: RuntimePaths.historyDatabaseURL())
        } catch {
            store = nil
            storageError = tr(error.localizedDescription)
        }
        if let petAnimationStore {
            do {
                petAnimation = try petAnimationStore.load()
            } catch {
                petAssets.animationError = tr(error.localizedDescription)
            }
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
        start()
    }

    deinit {
        monitorTask?.cancel()
        photoValidation?.cancel()
        for task in reads.values { task.cancel() }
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
        let changed = active ? activeSurfaces.insert(surface).inserted : activeSurfaces.remove(surface) != nil
        switch surface {
        case .dashboard:
            if active {
                forceProcessSampleNextTick = true
                demand.section = requestedDashboardSection ?? .overview
            } else {
                demand.section = nil
                demand.dashboardVisible = false
                if changed, let store { Task { try? await store.releaseCachedPages() } }
            }
        case .popover:
            demand.popover = active
            if active {
                forceProcessSampleNextTick = true
                ssd = StorageAndPowerSampler.sampleSSD()
                refreshHardware()
            }
        case .settings:
            demand.settings = active
            if active { validatePetPhoto() }
        case .ssdHealth:
            break
        }
        if active, changed, surface == .popover || surface == .dashboard {
            battery = StorageAndPowerSampler.sampleBattery()
        }
        if surface == .settings || surface == .ssdHealth {
            if active { refreshSSDHealthIfStale(threshold: 15) }
            if !isSSDSurfaceActive {
                ssdDebounceTask?.cancel()
                ssdDebounceTask = nil
            }
        }
        updateHistory()
    }

    func setDashboardContext(visible: Bool? = nil, section: DashboardSection? = nil) {
        guard activeSurfaces.contains(.dashboard) else { return }
        if let visible { demand.dashboardVisible = visible }
        if let section { demand.section = section }
        if demand.hardwareVisible { refreshHardware() }
        updateHistory()
    }

    func setHistoricalProcesses(_ active: Bool, section: DashboardSection) {
        guard demand.section == section else { return }
        demand.historical = active
        updateHistory()
    }

    // Only consumers need to know whether a reference can be opened. Decode it
    // off the main thread for validation, then discard the pixels immediately.
    func validatePetPhoto() {
        guard let petPhotoStore, photoValidation == nil, !importingPetAsset else { return }
        photoValidation = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Result { try petPhotoStore.hasReadablePhoto() }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.photoValidation = nil
            switch result {
            case .success(let exists): self.petAssets.validatedPhoto(exists: exists)
            case .failure(let error):
                self.petAssets.validatedPhoto(exists: false, error: tr(error.localizedDescription))
            }
        }
    }

    func importPetPhoto(from url: URL) {
        guard !importingPetAsset else { return }
        guard let petPhotoStore else {
            petAssets.photoError = tr("Не удалось открыть локальное хранилище фото.")
            return
        }
        photoValidation?.cancel()
        photoValidation = nil
        importingPetAsset = true
        petAssets.photoError = nil
        Task { @MainActor in
            let scopedAccess = url.startAccessingSecurityScopedResource()
            defer {
                if scopedAccess { url.stopAccessingSecurityScopedResource() }
                importingPetAsset = false
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    _ = try petPhotoStore.importPhoto(from: url)
                }.value
                petAssets.validatedPhoto(exists: true)
            } catch {
                petAssets.photoError = tr(error.localizedDescription)
            }
        }
    }

    func importPetAnimation(from url: URL) {
        guard !importingPetAsset, let petAnimationStore else { return }
        importingPetAsset = true
        petAssets.animationError = nil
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
                petAssets.animationError = tr(error.localizedDescription)
            }
        }
    }

    var petReplayPoints: [HistoryPoint] {
        let start = Date.now.addingTimeInterval(-60)
        return Array(livePoints.reversed().prefix { $0.timestamp >= start }.reversed())
    }

    func applyProcessedPet(_ processed: PetProcessedSprite) async throws {
        guard let petAnimationStore else { throw PetAnimationError.invalidImage }
        importingPetAsset = true
        petAssets.animationError = nil
        defer { importingPetAsset = false }
        petAnimation = try await Task.detached(priority: .userInitiated) {
            try petAnimationStore.saveProcessedAnimation(processed)
        }.value
    }

    func resetPetAnimation() {
        guard !importingPetAsset, let petAnimationStore else { return }
        do {
            try petAnimationStore.reset()
            petAnimation = nil
            petAssets.animationError = nil
        } catch {
            petAssets.animationError = tr(error.localizedDescription)
        }
    }

    func resetPetPhoto() {
        guard !importingPetAsset, let petPhotoStore else { return }
        do {
            try petPhotoStore.reset()
            photoValidation?.cancel()
            photoValidation = nil
            petAssets.validatedPhoto(exists: false)
        } catch {
            petAssets.photoError = tr(error.localizedDescription)
        }
    }

    /// Works in any web/mobile AI chat (ChatGPT, Gemini, Claude, Grok, etc.) without Codex or local paths.
    var universalChatPetPrompt: String {
        tr("Используй прикреплённое фото как образец внешности питомца (сохрани окрас, пропорции и особенности).\nНарисуй ОДНО горизонтальное изображение-спрайтшит (формат 16:9 или 2:1): сетка 4 столбца × 2 строки (8 равных ячеек), строгий порядок чтения слева направо, сверху вниз.\n8 плавно перетекающих фаз ОДНОГО полного циклического бега вправо (кадр 8 мягко замыкается на кадр 1): 1 — толчок вперёд, 2 — фаза разгона, 3 — вытянутый полёт, 4 — вынос передних лап к земле, 5 — опора спереди, 6 — группировка, 7 — плотный поджим, 8 — выход на новый толчок (адаптируй естественную походку, если питомец прыгает или летает).\nОДИНАКОВЫЙ размер тела и головы во всех 8 кадрах, фиксированная боковая камера, голова и корпус на ровной линии, чёткий контур, свободные поля внутри каждой ячейки (хвост и лапы не касаются соседних ячеек).\nБез текста, цифр, рамок, линий сетки, теней, земли и других животных.\nФон: прозрачный PNG; если генератор не умеет прозрачность — чистый плоский однотонный контрастный фон (например, чистый белый или однотонный светло-зелёный, НЕ шахматка).\nЕсли ты текстовая модель и не генерируешь картинки, верни готовый промпт для генератора изображений и честно скажи об этом.")
    }

    /// Optional prompt for file-aware local AI agents (Codex, Claude Code, Antigravity, etc.).
    var petGenerationPrompt: String? {
        guard petAssets.hasPhoto, let petPhotoStore else { return nil }
        return tr("Создай бегущего питомца для PurrCore. Фото-референс на этом Mac:\n%@\n\nИспользуй фото как референс внешности, сохрани окрас, пропорции и особенности питомца.\nСоздай горизонтальный спрайтшит PNG (формат 16:9 или 2:1): сетка 4 столбца × 2 строки (8 равных ячеек) в строгом порядке чтения на прозрачном либо чистом однотонном фоне (не шахматка).\n8 плавно перетекающих фаз одного циклического бега вправо (кадр 8 плавно замыкается на кадр 1): 1 — толчок, 2 — разгон, 3 — вытянутый полёт, 4 — вынос передних лап, 5 — опора, 6 — группировка, 7 — поджим, 8 — выход на толчок.\nВ каждом кадре одинаковый масштаб тела и головы, фиксированная боковая камера, чёткий контур и свободные поля внутри ячеек.\nБез текста, цифр, сетки, рамок, теней, земли и других животных.\nСохрани готовый файл и укажи путь для импорта в студию питомца PurrCore.", String(describing: petPhotoStore.referencePhotoURL.path))
    }

    func showPetReferenceInFinder() {
        guard petAssets.hasPhoto, let petPhotoStore else { return }
        NSWorkspace.shared.activateFileViewerSelecting([petPhotoStore.referencePhotoURL])
    }

    var displayedHistory: [HistoryPoint] { cachedDisplayedHistory }

    var taskHistory: [HistoryPoint] {
        guard error(for: .charts) == nil, !isLoading(.charts) || !historyPoints.isEmpty else { return [] }
        return cachedDisplayedHistory
    }

    private func refreshDisplayedHistory() {
        guard requests.active.contains(.charts) else { return }
        let until = Date()
        cachedDisplayedHistory = HistoryPoint.mergedAndDownsampled(
            stored: historyPoints,
            live: livePoints,
            since: until.addingTimeInterval(-Double(selectedRange.rawValue)),
            until: until,
            maximumCount: Self.chartPointLimit
        )
        let bucketWidth = Double(selectedRange.rawValue) / Double(Self.chartPointLimit)
        projectedHistory = HistorySeries(cachedDisplayedHistory, bucketWidth: bucketWidth)
    }

    private func updateHistory(refresh: Set<MonitorDemand.Read> = []) {
        let changed = requests.update(demand.reads, refresh: refresh)
        for read in changed {
            reads.removeValue(forKey: read)?.cancel()
            guard let revision = requests.revision(read) else {
                switch read {
                case .historicalCPU: historicalCPUProcessGroups = []
                case .historicalMemory: historicalMemoryProcessGroups = []
                case .taskMarkers: taskMarkers = []
                case .charts:
                    historyPoints = []
                    cachedDisplayedHistory = []
                    projectedHistory = HistorySeries()
                case .usage, .databaseSize: break
                }
                continue
            }
            if read == .charts && historyPoints.isEmpty { refreshDisplayedHistory() }
            guard let store else { continue }
            let now = Date()
            let since = now.addingTimeInterval(-Double(selectedRange.rawValue))
            let systemUntil = livePoints.first.map {
                Date(timeIntervalSince1970: $0.timestamp.timeIntervalSince1970.nextDown)
            } ?? now
            reads[read] = Task { [weak self] in
                guard !Task.isCancelled else { return }
                do {
                    let publish: (AppModel) -> Void
                    switch read {
                    case .usage:
                        let calendar = Calendar.autoupdatingCurrent
                        let start = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now))
                            ?? now.addingTimeInterval(-6 * 86_400)
                        let usage = try await store.loadUsageReport(since: start, until: now, calendar: calendar)
                        publish = { $0.usageReport = usage }
                    case .databaseSize:
                        let size = await store.databaseSizeBytes()
                        publish = { $0.databaseSizeBytes = size }
                    case .charts:
                        let points = systemUntil >= since
                            ? try await store.loadSystemHistory(since: since, until: systemUntil, maxPoints: Self.chartPointLimit) : []
                        publish = { $0.historyPoints = points; $0.refreshDisplayedHistory() }
                    case .taskMarkers:
                        let markers = try await store.loadTaskMarkers(since: since, until: now)
                        publish = { $0.taskMarkers = markers }
                    case .historicalCPU, .historicalMemory:
                        let groups = try await store.loadTopProcessGroups(since: since, until: now,
                            sortBy: read == .historicalCPU ? .cpu : .memory, limit: 16)
                        publish = {
                            if read == .historicalCPU { $0.historicalCPUProcessGroups = groups }
                            else { $0.historicalMemoryProcessGroups = groups }
                        }
                    }
                    guard !Task.isCancelled, let self, self.requests.revision(read) == revision else { return }
                    publish(self)
                    // A successful database reload recovers from transient write/restore errors.
                    // File-size probes do not establish that the history tables are readable.
                    if read != .databaseSize, self.storageError != nil { self.storageError = nil }
                    if self.requests[errorFor: read] != nil { self.requests[errorFor: read] = nil }
                    self.reads[read] = nil
                } catch {
                    guard !Task.isCancelled, let self, self.requests.revision(read) == revision else { return }
                    self.requests[errorFor: read] = tr(error.localizedDescription)
                    self.reads[read] = nil
                }
            }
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
        hardwareRevision += 1
        lastHardwareRefresh = .distantPast
        hardware = .empty
        updateDiagnosticVerdict(now: .now)
        if demand.hardwareVisible || demand.popover { refreshHardware() }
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

        let revision = hardwareRevision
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
            guard let self else { return }
            // A slow optional network sensor must not hold the first local topology hostage.
            if revision == self.hardwareRevision, !self.hasHardwareSnapshot {
                self.hardware = sampled
                self.updateDiagnosticVerdict(now: sampled.capturedAt)
            }
            let resolvedPlug = await plugReading
            self.hardwareLoading = false
            guard revision == self.hardwareRevision, config == self.haPowerConfig else {
                self.lastHardwareRefresh = .distantPast
                if self.demand.hardwareVisible || self.demand.popover { self.refreshHardware(force: true) }
                return
            }
            if resolvedPlug == nil, self.hardware.capturedAt == sampled.capturedAt { return }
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
        hardwareRevision += 1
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
        photoValidation?.cancel()
        for task in reads.values { task.cancel() }
        reads.removeAll()
        photoValidation = nil
        ssdDebounceTask?.cancel()
        ssdDebounceTask = nil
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
        if demand.settings { validatePetPhoto() }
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
        let stale = ssdHealth == nil || Date().timeIntervalSince(lastSSDHealthRefresh) >= threshold
        if ssdGate.start(stale: stale, manual: false) { runSSDHealthProbe() }
    }

    func refreshSSDHealth() {
        if ssdGate.start(stale: false, manual: true) { runSSDHealthProbe() }
    }

    private func runSSDHealthProbe() {
        ssdHealthLoading = true
        ssdHealthError = nil
        externalSSDHealthError = nil
        lastSSDHealthRefresh = .now
        let reader = ssdHealthReader

        Task { [weak self] in
            let results = await Task.detached(priority: .utility) {
                (Result { try reader.read() }, Result { try reader.readExternalDisks() })
            }.value
            guard let self else { return }
            let result = ssdGate.finish()
            if result.publish {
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
            if result.refresh, isSSDSurfaceActive, ssdDebounceTask == nil {
                refreshSSDHealthIfStale(threshold: 15)
            }
        }
    }

    private func handleExternalDiskChange(_ kind: DiskChangeKind) {
        ssdGate.invalidate()
        if kind == .disappeared { externalSSDHealth = [] }
        guard isSSDSurfaceActive else { return }
        ssdDebounceTask?.cancel()
        ssdDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.ssdDebounceTask = nil
            if self.isSSDSurfaceActive { self.refreshSSDHealthIfStale(threshold: 15) }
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
            let interval = UserDefaults.standard.integer(forKey: AppDefaults.detailedProcessInterval)
            let alerts = UserDefaults.standard.bool(forKey: AppDefaults.smartAlertsEnabled)
            let shouldPersistProcesses = historyEnabled && tick > 0 && tick.isMultiple(of: 60)
            let schedule = ProcessSamplingSchedule(tick: tick, interval: interval,
                needsLeaders: isProcessSurfaceActive || alerts, forced: forceProcessSampleNextTick)
            forceProcessSampleNextTick = false
            let includeProcesses = schedule.includeProcesses || shouldPersistProcesses
            let sampled = await sampler.sample(includeProcesses: includeProcesses, processBaselineOnly: schedule.baselineOnly)
            snapshot = sampled
            highPressure.observe(sampled.availability.memory && sampled.memory.pressure != .normal, at: sampled.timestamp)
            highCPU.observe(sampled.availability.cpu && sampled.cpuPercent >= SmartAlertTracker.highCPUThresholdPercent, at: sampled.timestamp)
            updateDiagnosticVerdict(now: sampled.timestamp)

            if demand.hardwareVisible && tick > 0 && tick.isMultiple(of: 10) {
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
                refreshSSDHealthIfStale(threshold: 60)
            }
            if tick == 0 || tick.isMultiple(of: 60) || (includeProcesses && activeSurfaces.contains(.popover)) {
                ssd = StorageAndPowerSampler.sampleSSD()
            }
            if alerts {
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
            refreshDisplayedHistory()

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
                    storageError = tr(error.localizedDescription)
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
                updateHistory(refresh: requests.active)
            }
        } catch {
            storageError = tr(error.localizedDescription)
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
                storageError = tr(error.localizedDescription)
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
                updateHistory(refresh: requests.active)
            }
        } catch {
            storageError = tr(error.localizedDescription)
            usageLogger.error("Usage persistence failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
