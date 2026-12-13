import AppKit
import Combine
import PurrCoreCore
import QuartzCore
import ServiceManagement
import SwiftUI

@MainActor
enum CatAsset {
    static let menuBarSize = NSSize(width: 48, height: 24)
    static let statusSlotSize = NSSize(width: 48, height: 24)

    /// Adapts the menu bar slot width smoothly to any imported pet's natural proportions
    /// (from compact ~1.05:1 sitting/hopping pets up to sleek ~2.35:1 runners),
    /// while preserving the exact 48×24 (2:1) slot for the built-in tuxedo cat.
    static func slotSize(for frames: [CGImage]?, height: CGFloat = 24) -> NSSize {
        guard let first = frames?.first, first.width > 0, first.height > 0 else {
            return NSSize(width: (height * 2.0).rounded(), height: height)
        }
        let rawAspect = CGFloat(first.width) / CGFloat(first.height)
        let clampedAspect = min(max(rawAspect, 1.05), 2.35)
        return NSSize(width: (height * clampedAspect).rounded(), height: height)
    }

    static let frames: [NSImage] = (0..<CatAnimationConfig.frameCount).map { frame in
        let image: NSImage
        if
            let url = PurrCoreResources.bundle.url(forResource: "cat_\(frame)", withExtension: "png"),
            let loaded = NSImage(contentsOf: url)
        {
            image = loaded
        } else {
            image = NSImage(systemSymbolName: "hare.fill", accessibilityDescription: "PurrCore") ?? NSImage()
        }
        image.size = menuBarSize
        image.isTemplate = false
        return image
    }

    static let cgFrames: [CGImage] = frames.compactMap { image in
        var proposedRect = NSRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
    }

    static let placeholder = NSImage(size: statusSlotSize)

    static func image(frame: Int) -> NSImage {
        frames[min(max(frame, 0), frames.count - 1)]
    }
}

struct PetFrameImage: View {
    let frame: Int
    let animation: [CGImage]?

    private var image: NSImage {
        guard let animation, !animation.isEmpty else { return CatAsset.image(frame: frame) }
        return NSImage(cgImage: animation[min(max(frame, 0), animation.count - 1)], size: .zero)
    }

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
    }
}

/// GPU-composited CoreAnimation sprite view so animated pets in MenuPanel and
/// Settings preview never trigger SwiftUI layout passes or display-link CPU spikes.
struct AnimatedPetView: NSViewRepresentable {
    let cpuPercent: Double
    let animationEnabled: Bool
    let isResting: Bool
    let reduceMotion: Bool
    let customFrames: [CGImage]?

    init(
        cpuPercent: Double,
        animationEnabled: Bool,
        isResting: Bool = false,
        reduceMotion: Bool,
        customFrames: [CGImage]?
    ) {
        self.cpuPercent = cpuPercent
        self.animationEnabled = animationEnabled
        self.isResting = isResting
        self.reduceMotion = reduceMotion
        self.customFrames = customFrames
    }

    func makeNSView(context: Context) -> AnimatedPetNSView {
        AnimatedPetNSView()
    }

    func updateNSView(_ view: AnimatedPetNSView, context: Context) {
        let frames = (customFrames?.isEmpty == false ? customFrames : nil) ?? CatAsset.cgFrames
        view.update(
            frames: frames,
            cpuPercent: cpuPercent,
            shouldAnimate: animationEnabled && !reduceMotion && !isResting,
            isResting: isResting
        )
    }
}

@MainActor
final class AnimatedPetNSView: NSView {
    private let petLayer = CALayer()
    private var currentFrameCount = 0
    private var currentFirstFrame: CGImage?
    private var currentSpeed: Float?
    private var currentResting: Bool?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        petLayer.contentsGravity = .resizeAspect
        petLayer.minificationFilter = .trilinear
        petLayer.magnificationFilter = .linear
        layer?.addSublayer(petLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if petLayer.contentsScale != scale {
            petLayer.contentsScale = scale
        }
        if petLayer.frame != bounds {
            petLayer.frame = bounds
        }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        petLayer.contentsScale = scale
        CATransaction.commit()
    }

    func update(frames: [CGImage], cpuPercent: Double, shouldAnimate: Bool, isResting: Bool) {
        let framesChanged = frames.count != currentFrameCount || frames.first !== currentFirstFrame
        if framesChanged {
            currentFrameCount = frames.count
            currentFirstFrame = frames.first
            petLayer.removeAnimation(forKey: "petRun")
            currentSpeed = nil
            currentResting = nil
        }

        guard shouldAnimate, !frames.isEmpty else {
            petLayer.removeAnimation(forKey: "petRun")
            if !frames.isEmpty {
                let idx = isResting ? min(CatSpeedPolicy.restingFrameIndex, frames.count - 1) : 0
                petLayer.contents = frames[idx]
            } else {
                petLayer.contents = nil
            }
            petLayer.speed = 1
            petLayer.timeOffset = 0
            petLayer.beginTime = 0
            currentSpeed = nil
            currentResting = isResting
            return
        }

        let interval = CatSpeedPolicy.frameInterval(cpuPercent: cpuPercent)
        let rawSpeed = Float(CatAnimationConfig.baseFrameInterval / interval)
        let speed = (rawSpeed * 20).rounded() / 20

        // Always keep a backing frame on the model layer so offscreen captures (and pre-animation
        // frames) render the cat sprite crisply while CAKeyframeAnimation drives live playback.
        if petLayer.contents == nil || framesChanged {
            petLayer.contents = frames[min(2, frames.count - 1)]
        }

        if petLayer.animation(forKey: "petRun") == nil {
            petLayer.speed = 1
            petLayer.timeOffset = 0
            petLayer.beginTime = 0
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = frames
            animation.calculationMode = .discrete
            animation.duration = CatAnimationConfig.baseFrameInterval * Double(frames.count)
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
            petLayer.add(animation, forKey: "petRun")
        }

        guard currentSpeed != speed else { return }
        let now = CACurrentMediaTime()
        petLayer.timeOffset = petLayer.convertTime(now, from: nil)
        petLayer.beginTime = now
        petLayer.speed = speed
        currentSpeed = speed
    }
}

@MainActor
final class AppServices {
    static let shared = AppServices()

    let model = AppModel()
    let updater = AppUpdater()
    let dashboardController = DashboardWindowController()
    let ssdHealthController = SSDHealthWindowController()
    let settingsController = SettingsWindowController()
    let petStudioController = PetStudioWindowController()

    func refreshLocalizedWindowTitles() {
        settingsController.refreshLocalizedTitle()
        ssdHealthController.refreshLocalizedTitle()
        petStudioController.refreshLocalizedTitle()
    }

    private init() {}
}

@MainActor
final class PurrCoreAppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusItemController?
    private var terminationReplyPending = false
    private var terminationReplySent = false
    private let terminationReplyGuard = ReplyOnce()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--register-login-item") {
            do {
                try SMAppService.mainApp.register()
                let status = SMAppService.mainApp.status
                print("PurrCore login item status: \(status.rawValue)")
                exit(status == .enabled || status == .requiresApproval ? 0 : 1)
            } catch {
                print("PurrCore login item registration failed: \(error)")
                exit(1)
            }
        }

        if !arguments.contains("--allow-multiple"), let bundleID = Bundle.main.bundleIdentifier {
            terminateExistingInstances(bundleID: bundleID)
        }

        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        let services = AppServices.shared
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceNotifications.addObserver(
            self,
            selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspaceNotifications.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        workspaceNotifications.addObserver(
            self,
            selector: #selector(systemWillPowerOff),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )
        statusController = StatusItemController(
            model: services.model,
            updater: services.updater,
            openDashboard: { section, focus in
                services.dashboardController.show(model: services.model, section: section, hardwareFocus: focus)
            },
            openSSDHealth: { services.ssdHealthController.show(model: services.model) },
            openSettings: { services.settingsController.show(model: services.model, updater: services.updater) }
        )

        if let idx = arguments.firstIndex(of: "--dump-screenshots"), idx + 1 < arguments.count {
            let outputDir = URL(fileURLWithPath: arguments[idx + 1], isDirectory: true)
            let langArg = arguments.contains("--lang-en") ? AppLanguage.en : (arguments.contains("--lang-ru") ? AppLanguage.ru : nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                Self.dumpScreenshots(to: outputDir, model: services.model, updater: services.updater, overrideLanguage: langArg)
                NSApp.terminate(nil)
            }
        } else if arguments.contains("--show-hardware") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                services.dashboardController.show(model: services.model, section: .hardware)
            }
        } else if arguments.contains("--show-services") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                services.dashboardController.show(model: services.model, section: .services)
            }
        } else if arguments.contains("--show-dashboard") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                services.dashboardController.show(model: services.model)
            }
        } else if arguments.contains("--show-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                services.settingsController.show(model: services.model, updater: services.updater)
            }
        } else if arguments.contains("--show-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.statusController?.showPopover()
            }
        }
    }

    private static func dumpScreenshots(
        to directory: URL,
        model: AppModel,
        updater: AppUpdater,
        overrideLanguage: AppLanguage?
    ) {
        let prevLang = UserDefaults.standard.object(forKey: AppDefaults.appLanguage)
        if let overrideLanguage {
            UserDefaults.standard.set(overrideLanguage.rawValue, forKey: AppDefaults.appLanguage)
        }
        defer {
            if let prevLang {
                UserDefaults.standard.set(prevLang, forKey: AppDefaults.appLanguage)
            } else {
                UserDefaults.standard.removeObject(forKey: AppDefaults.appLanguage)
            }
        }

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        func snapshot<V: View>(_ view: V, size: NSSize, to filename: String) {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = host
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            host.layoutSubtreeIfNeeded()

            let scale: CGFloat = 2.0
            let pixelW = Int(size.width * scale)
            let pixelH = Int(size.height * scale)
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelW,
                pixelsHigh: pixelH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else { return }
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: directory.appendingPathComponent(filename), options: .atomic)
            }
            window.orderOut(nil)
        }

        let menuPanelView = MenuPanel(
            model: model,
            updater: updater,
            onOpenDashboard: { _, _ in },
            onOpenSSDHealth: {},
            onOpenSettings: {},
            onQuit: {}
        )
        let menuSizer = NSHostingView(rootView: menuPanelView.frame(width: 404))
        let menuHeight = max(548, ceil(menuSizer.fittingSize.height))
        snapshot(
            menuPanelView,
            size: NSSize(width: 404, height: menuHeight),
            to: "menu-panel.png"
        )

        model.requestedDashboardSection = .hardware
        model.requestedHardwareFocus = .displays
        snapshot(
            DashboardView(model: model, initialSection: .hardware),
            size: NSSize(width: 1020, height: 640),
            to: "hardware.png"
        )

        model.requestedDashboardSection = .hardware
        model.requestedHardwareFocus = .ports
        snapshot(
            DashboardView(model: model, initialSection: .hardware),
            size: NSSize(width: 1020, height: 640),
            to: "hardware-usbc.png"
        )

        snapshot(
            PetStudioView(model: model, onClose: {}),
            size: NSSize(width: 780, height: 624),
            to: "pet-studio.png"
        )
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        statusController?.closePopoverImmediately()
        if terminationReplySent { return .terminateNow }
        guard !terminationReplyPending else { return .terminateLater }
        if AppServices.shared.model.hasPreparedForTermination { return .terminateNow }
        terminationReplyPending = true
        // A hung SQLite flush must never block quit forever; macOS gives apps a short budget on
        // shutdown, and an unbounded wait looks exactly like the updater bug this release fixes.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 8) { [weak self, weak sender] in
            let mainLoop = CFRunLoopGetMain()
            CFRunLoopPerformBlock(mainLoop, CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    guard let sender else { return }
                    self?.replyToTermination(sender)
                }
            }
            CFRunLoopWakeUp(mainLoop)
        }
        // Last-resort backstop: if AppKit's nested termination loop never drains our blocks,
        // the reply above never runs and quit hangs forever. The flush is already capped at 4s.
        let replyGuard = terminationReplyGuard
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) {
            if !replyGuard.isClaimed { Darwin.exit(0) }
        }
        AppServices.shared.model.beginTerminationPreparation { [weak self, weak sender] in
            let mainLoop = CFRunLoopGetMain()
            CFRunLoopPerformBlock(mainLoop, CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    guard let sender else { return }
                    self?.replyToTermination(sender)
                }
            }
            CFRunLoopWakeUp(mainLoop)
        }
        return .terminateLater
    }

    private func replyToTermination(_ sender: NSApplication) {
        guard terminationReplyGuard.claim() else { return }
        terminationReplySent = true
        sender.reply(toApplicationShouldTerminate: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            statusController?.showPopover()
        }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    private func terminateExistingInstances(bundleID: String) {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
        guard !duplicates.isEmpty else { return }

        // Only a build that was replaced under a still-running process may be taken over.
        // A healthy instance of the same bundle keeps ownership; the new process gives way.
        let replacedUnderRunningProcess = duplicates.filter(wasReplacedSinceLaunch)
        guard !replacedUnderRunningProcess.isEmpty else {
            exit(0)
        }
        for app in replacedUnderRunningProcess {
            _ = app.terminate()
        }
        waitForProcessesToExit(replacedUnderRunningProcess, timeout: 5)
        for app in replacedUnderRunningProcess where !app.isTerminated && kill(app.processIdentifier, 0) == 0 {
            _ = app.forceTerminate()
        }
        waitForProcessesToExit(replacedUnderRunningProcess, timeout: 1)
    }

    /// True when the executable on disk is newer than the running process, i.e. an update
    /// replaced the bundle while the old image was still alive.
    private func wasReplacedSinceLaunch(_ app: NSRunningApplication) -> Bool {
        guard let launched = app.launchDate,
              let executable = app.executableURL?.resolvingSymlinksInPath().path,
              let attributes = try? FileManager.default.attributesOfItem(atPath: executable),
              let modified = attributes[.modificationDate] as? Date
        else { return false }
        return modified > launched
    }

    private func waitForProcessesToExit(_ apps: [NSRunningApplication], timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline,
              apps.contains(where: { !$0.isTerminated && kill($0.processIdentifier, 0) == 0 })
        {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "PurrCore")
        let settingsItem = NSMenuItem(
            title: tr("Настройки") + "…",
            action: #selector(openSettingsFromMenu),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: tr("Выйти"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func openSettingsFromMenu() {
        let services = AppServices.shared
        services.settingsController.show(model: services.model, updater: services.updater)
    }

    @objc private func systemWillSleep(_ notification: Notification) {
        AppServices.shared.model.handleSystemWillSleep()
    }

    @objc private func systemDidWake(_ notification: Notification) {
        AppServices.shared.model.handleSystemDidWake()
    }

    @objc private func systemWillPowerOff(_ notification: Notification) {
        AppServices.shared.model.handleSystemWillSleep()
    }
}

@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let model: AppModel
    private let updater: AppUpdater
    private let openDashboard: (DashboardSection, HardwareFocusArea?) -> Void
    private let openSSDHealth: () -> Void
    private let openSettings: () -> Void
    private let catLayer = CALayer()
    private var animationSpeed: Float?
    private var lastTitleRefresh = Date.distantPast
    private var cachedStatusMetric: String
    private var cachedAnimationEnabled: Bool
    private var cachedDetailedInterval: Int
    private var subscriptions: Set<AnyCancellable> = []
    private var globalMouseMonitor: Any?
    private var localEventMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var workspaceActivateObserver: NSObjectProtocol?

    init(
        model: AppModel,
        updater: AppUpdater,
        openDashboard: @escaping (DashboardSection, HardwareFocusArea?) -> Void,
        openSSDHealth: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) {
        self.model = model
        self.updater = updater
        self.openDashboard = openDashboard
        self.openSSDHealth = openSSDHealth
        self.openSettings = openSettings
        self.cachedStatusMetric = UserDefaults.standard.string(forKey: AppDefaults.statusMetric) ?? StatusMetric.cpu.rawValue
        self.cachedAnimationEnabled = UserDefaults.standard.bool(forKey: AppDefaults.animationEnabled)
        self.cachedDetailedInterval = UserDefaults.standard.integer(forKey: AppDefaults.detailedProcessInterval)
        super.init()

        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarClick)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleNone
            button.image = CatAsset.placeholder
            button.toolTip = "PurrCore"
            button.font = AppFonts.statusItemButton
            button.wantsLayer = true
            button.postsFrameChangedNotifications = true

            catLayer.contents = CatAsset.cgFrames.first
            catLayer.contentsGravity = .resizeAspect
            catLayer.minificationFilter = .trilinear
            catLayer.magnificationFilter = .linear
            catLayer.contentsScale = button.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            button.layer?.addSublayer(catLayer)
            layoutCatLayer(in: button)

            NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: button)
                .sink { [weak self, weak button] _ in
                    guard let self, let button else { return }
                    self.layoutCatLayer(in: button)
                }
                .store(in: &subscriptions)

            NotificationCenter.default.publisher(for: NSWindow.didChangeBackingPropertiesNotification)
                .sink { [weak self, weak button] notification in
                    guard let self, let button, let window = button.window,
                          notification.object as AnyObject? === window else { return }
                    self.layoutCatLayer(in: button)
                }
                .store(in: &subscriptions)
        }

        model.$snapshot
            .sink { [weak self] snapshot in
                self?.refreshTitleIfDue(snapshot: snapshot)
                self?.refreshAnimation(cpuPercent: snapshot.cpuPercent)
            }
            .store(in: &subscriptions)

        model.$processWatch
            .sink { [weak self] state in
                guard let self, let button = statusItem.button else { return }
                button.toolTip = state?.message ?? "PurrCore"
                catLayer.removeAnimation(forKey: "exitNod")
                guard let state, case .exited = state else { return }
                let announcement = state.message
                NSAccessibility.post(element: button, notification: .announcementRequested,
                    userInfo: [.announcement: announcement, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
                guard cachedAnimationEnabled, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
                let nod = CAKeyframeAnimation(keyPath: "transform.rotation")
                nod.values = [0, -0.12, 0]
                nod.duration = 0.45
                catLayer.add(nod, forKey: "exitNod")
            }
            .store(in: &subscriptions)

        model.$isPetResting
            .sink { [weak self] _ in
                guard let self else { return }
                self.animationSpeed = nil
                self.refreshAnimation(cpuPercent: self.model.snapshot.cpuPercent)
            }
            .store(in: &subscriptions)

        model.$petAnimation
            .sink { [weak self] frames in
                guard let self else { return }
                let resolved = frames ?? CatAsset.cgFrames
                catLayer.removeAnimation(forKey: "catRun")
                animationSpeed = nil
                if let button = statusItem.button {
                    let slot = CatAsset.slotSize(for: resolved)
                    if button.image?.size != slot {
                        button.image = NSImage(size: slot)
                    }
                    layoutCatLayer(in: button, frames: resolved)
                }
                refreshAnimation(cpuPercent: model.snapshot.cpuPercent, frames: resolved)
            }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleUserDefaultsChanged()
            }
            .store(in: &subscriptions)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.catLayer.removeAnimation(forKey: "exitNod")
                self.animationSpeed = nil
                self.refreshAnimation(cpuPercent: self.model.snapshot.cpuPercent)
            }
            .store(in: &subscriptions)

        refreshTitle(snapshot: model.snapshot)
        refreshAnimation(cpuPercent: model.snapshot.cpuPercent)
    }

    @objc private func handleStatusBarClick() {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        {
            closePopover()
            showQuickContextMenu()
            return
        }
        togglePopover()
    }

    private func showQuickContextMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()

        let metricHeader = NSMenuItem(title: tr("Показатель рядом с питомцем"), action: nil, keyEquivalent: "")
        metricHeader.isEnabled = false
        menu.addItem(metricHeader)

        let activeMetric = StatusMetric(rawValue: cachedStatusMetric) ?? .cpu
        for metric in StatusMetric.allCases {
            if metric == .gpu && model.snapshot.gpuPercent == nil {
                continue
            }
            let item = NSMenuItem(
                title: tr(metric.title),
                action: #selector(selectMetricFromContextMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = metric.rawValue
            item.state = (metric == activeMetric) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let historyItem = NSMenuItem(title: tr("История") + "…", action: #selector(openDashboardFromContextMenu), keyEquivalent: "h")
        historyItem.target = self
        menu.addItem(historyItem)

        let hardwareItem = NSMenuItem(title: tr("Оборудование и порты") + "…", action: #selector(openHardwareFromContextMenu), keyEquivalent: "")
        hardwareItem.target = self
        menu.addItem(hardwareItem)

        let ssdItem = NSMenuItem(title: tr("Здоровье SSD") + "…", action: #selector(openSSDFromContextMenu), keyEquivalent: "")
        ssdItem.target = self
        menu.addItem(ssdItem)

        if let candidate = updater.availableCandidate {
            let updateItem = NSMenuItem(
                title: tr("Обновить до %@…", candidate.shortSHA),
                action: #selector(installUpdateFromContextMenu),
                keyEquivalent: ""
            )
            updateItem.target = self
            menu.addItem(updateItem)
        } else {
            let checkItem = NSMenuItem(
                title: tr("Проверить обновления"),
                action: #selector(checkUpdatesFromContextMenu),
                keyEquivalent: ""
            )
            checkItem.target = self
            menu.addItem(checkItem)
        }

        let settingsItem = NSMenuItem(title: tr("Настройки") + "…", action: #selector(openSettingsFromContextMenu), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        menu.addItem(withTitle: tr("Выйти"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func selectMetricFromContextMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        UserDefaults.standard.set(raw, forKey: AppDefaults.statusMetric)
    }

    @objc private func openDashboardFromContextMenu() {
        openDashboard(.overview, nil)
    }

    @objc private func openHardwareFromContextMenu() {
        openDashboard(.hardware, nil)
    }

    @objc private func openSSDFromContextMenu() {
        openSSDHealth()
    }

    @objc private func openSettingsFromContextMenu() {
        openSettings()
    }

    @objc private func checkUpdatesFromContextMenu() {
        updater.checkForUpdates(manual: true)
        openSettings()
    }

    @objc private func installUpdateFromContextMenu() {
        updater.installAvailableUpdate()
    }

    @objc private func togglePopover() {
        popover.isShown ? closePopover() : showPopover()
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        model.setSurface(.popover, active: true)
        updater.checkIfStale()
        let hostingController = NSHostingController(
            rootView: MenuPanel(
                model: model,
                updater: updater,
                onOpenDashboard: { [weak self] section, focus in
                    self?.closePopover()
                    self?.openDashboard(section, focus)
                },
                onOpenSSDHealth: { [weak self] in
                    self?.closePopover()
                    self?.openSSDHealth()
                },
                onOpenSettings: { [weak self] in
                    self?.closePopover()
                    self?.openSettings()
                },
                onQuit: { NSApp.terminate(nil) }
            )
        )
        hostingController.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hostingController
        let fittingHeight = hostingController.view.fittingSize.height
        popover.contentSize = NSSize(
            width: 404,
            height: fittingHeight > 100 ? fittingHeight : (model.hasInternalBattery ? 600 : 545)
        )
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        installDismissMonitors()
    }

    func closePopover() {
        removeDismissMonitors()
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func closePopoverImmediately() {
        removeDismissMonitors()
        if popover.isShown {
            popover.close()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removeDismissMonitors()
        model.setSurface(.popover, active: false)
        popover.contentViewController = nil
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.popover.isShown else { return }
                if !self.isPointInsidePopoverOrStatusButton(NSEvent.mouseLocation) {
                    self.closePopover()
                }
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self else { return event }
            let eventType = event.type
            let keyCode: UInt16? = eventType == .keyDown ? event.keyCode : nil
            let eventWindowNumber = event.windowNumber
            let shouldConsume: Bool = MainActor.assumeIsolated {
                guard self.popover.isShown else { return false }
                if let keyCode {
                    if keyCode == 53 {
                        self.closePopover()
                        return true
                    }
                    return false
                }
                let popoverWindowNumber = self.popover.contentViewController?.view.window?.windowNumber
                let statusWindowNumber = self.statusItem.button?.window?.windowNumber
                if eventWindowNumber != popoverWindowNumber && eventWindowNumber != statusWindowNumber {
                    self.closePopover()
                }
                return false
            }
            return shouldConsume ? nil : event
        }

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.popover.isShown else { return }
                self.closePopover()
            }
        }

        workspaceActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            let currentPID = ProcessInfo.processInfo.processIdentifier
            guard activatedPID != currentPID else { return }
            Task { @MainActor [weak self] in
                guard let self, self.popover.isShown else { return }
                self.closePopover()
            }
        }
    }

    private func removeDismissMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
        if let workspaceActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivateObserver)
            self.workspaceActivateObserver = nil
        }
    }

    private func isPointInsidePopoverOrStatusButton(_ screenPoint: NSPoint) -> Bool {
        if let popoverWindow = popover.contentViewController?.view.window,
           popoverWindow.frame.contains(screenPoint)
        {
            return true
        }
        if let button = statusItem.button, let buttonWindow = button.window {
            let buttonRectInWindow = button.convert(button.bounds, to: nil)
            let buttonRectOnScreen = buttonWindow.convertToScreen(buttonRectInWindow)
            if buttonRectOnScreen.contains(screenPoint) {
                return true
            }
        }
        return false
    }

    private func handleUserDefaultsChanged() {
        let currentMetric = UserDefaults.standard.string(forKey: AppDefaults.statusMetric) ?? StatusMetric.cpu.rawValue
        let currentAnimation = UserDefaults.standard.bool(forKey: AppDefaults.animationEnabled)
        let currentInterval = UserDefaults.standard.integer(forKey: AppDefaults.detailedProcessInterval)

        let metricChanged = currentMetric != cachedStatusMetric
        let animationChanged = currentAnimation != cachedAnimationEnabled
        let intervalChanged = currentInterval != cachedDetailedInterval
        guard metricChanged || animationChanged || intervalChanged else { return }

        cachedStatusMetric = currentMetric
        cachedAnimationEnabled = currentAnimation
        cachedDetailedInterval = currentInterval

        if metricChanged || intervalChanged {
            lastTitleRefresh = Date()
            refreshTitle(snapshot: model.snapshot)
        }
        if animationChanged {
            if !currentAnimation { catLayer.removeAnimation(forKey: "exitNod") }
            animationSpeed = nil
            refreshAnimation(cpuPercent: model.snapshot.cpuPercent)
        }
    }

    private func refreshTitleIfDue(snapshot: SystemSnapshot) {
        let interval = max(cachedDetailedInterval, 5)
        guard Date().timeIntervalSince(lastTitleRefresh) >= Double(interval) else { return }
        lastTitleRefresh = Date()
        refreshTitle(snapshot: snapshot)
    }

    private func refreshTitle(snapshot: SystemSnapshot) {
        guard let button = statusItem.button else { return }
        let metric = StatusMetric(rawValue: cachedStatusMetric) ?? .cpu
        let value = metric.menuBarValue(for: snapshot)
        let displayTitle = value.isEmpty ? "" : " " + value
        if button.title != displayTitle {
            button.title = displayTitle
        }
        button.setAccessibilityLabel(value.isEmpty ? "PurrCore" : "PurrCore, \(metric.title): \(value)")
        layoutCatLayer(in: button)
    }

    private func refreshAnimation(cpuPercent: Double, frames: [CGImage]? = nil) {
        let frames = frames ?? model.petAnimation ?? CatAsset.cgFrames
        let resting = model.isPetResting
        let shouldAnimate = cachedAnimationEnabled
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && !resting
        guard shouldAnimate, !frames.isEmpty else {
            catLayer.removeAnimation(forKey: "catRun")
            if !frames.isEmpty {
                let idx = resting ? min(CatSpeedPolicy.restingFrameIndex, frames.count - 1) : 0
                catLayer.contents = frames[idx]
            } else {
                catLayer.contents = nil
            }
            resetAnimationTiming()
            animationSpeed = nil
            return
        }

        let interval = CatSpeedPolicy.frameInterval(cpuPercent: cpuPercent)
        let rawSpeed = Float(CatAnimationConfig.baseFrameInterval / interval)
        let speed = (rawSpeed * 20).rounded() / 20

        if catLayer.animation(forKey: "catRun") == nil {
            resetAnimationTiming()
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = frames
            animation.calculationMode = .discrete
            animation.duration = CatAnimationConfig.baseFrameInterval * Double(frames.count)
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
            catLayer.add(animation, forKey: "catRun")
        }

        guard animationSpeed != speed else { return }
        let currentTime = CACurrentMediaTime()
        catLayer.timeOffset = catLayer.convertTime(currentTime, from: nil)
        catLayer.beginTime = currentTime
        catLayer.speed = speed
        animationSpeed = speed
    }

    private func resetAnimationTiming() {
        catLayer.speed = 1
        catLayer.timeOffset = 0
        catLayer.beginTime = 0
    }

    private func layoutCatLayer(in button: NSStatusBarButton, frames: [CGImage]? = nil) {
        let resolvedFrames = frames ?? model.petAnimation ?? CatAsset.cgFrames
        let height = button.bounds.height > 0 ? button.bounds.height : CatAsset.menuBarSize.height
        let slot = CatAsset.slotSize(for: resolvedFrames, height: height)
        let fallback = NSRect(
            x: 4,
            y: 0,
            width: slot.width,
            height: slot.height
        )
        let imageRect = button.bounds.width > 0
            ? (button.cell?.imageRect(forBounds: button.bounds) ?? fallback)
            : fallback
        let frame = NSRect(
            x: imageRect.width > 0 ? imageRect.minX : fallback.minX,
            y: 0,
            width: slot.width,
            height: height
        )
        let scale = button.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if catLayer.contentsScale != scale {
            catLayer.contentsScale = scale
        }
        if catLayer.frame != frame {
            catLayer.frame = frame
        }
        CATransaction.commit()
    }
}

@main
enum PurrCoreMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = PurrCoreAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
