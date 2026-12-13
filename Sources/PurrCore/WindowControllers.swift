import AppKit
import PurrCoreCore
import SwiftUI

@MainActor
final class DashboardWindowController: NSObject, NSWindowDelegate {
    private var windowController: NSWindowController?
    private weak var activeModel: AppModel?

    func show(model: AppModel, section: DashboardSection = .overview, hardwareFocus: HardwareFocusArea? = nil) {
        activeModel = model
        if section != .services { model.networkServices.setServicesContext(selected: false) }
        model.requestedDashboardSection = section
        model.requestedHardwareFocus = hardwareFocus
        model.setSurface(.dashboard, active: true)
        if let window = windowController?.window {
            NSApp.activate(ignoringOtherApps: true)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            updateDashboardVisibility(window)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_080, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PurrCore"
        window.isRestorable = false
        window.minSize = NSSize(width: 880, height: 600)
        window.setFrameAutosaveName("PurrCoreDashboard")
        window.contentViewController = NSHostingController(rootView: DashboardView(model: model, initialSection: section))
        window.delegate = self
        window.center()

        let controller = NSWindowController(window: window)
        windowController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        updateDashboardVisibility(window)
    }

    private func updateDashboardVisibility(_ window: NSWindow) {
        guard window === windowController?.window else { return }
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        activeModel?.networkServices.setServicesContext(visible: visible)
        activeModel?.setDashboardContext(visible: visible)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if let window = notification.object as? NSWindow { updateDashboardVisibility(window) }
    }

    func windowWillMiniaturize(_ notification: Notification) {
        activeModel?.networkServices.setServicesContext(visible: false)
        activeModel?.setDashboardContext(visible: false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if let window = notification.object as? NSWindow { updateDashboardVisibility(window) }
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === windowController?.window else { return }
        activeModel?.networkServices.setServicesContext(visible: false, selected: false)
        activeModel?.setSurface(.dashboard, active: false)
        activeModel = nil
        windowController?.window?.contentViewController = nil
        windowController = nil
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var windowController: NSWindowController?
    private weak var activeModel: AppModel?

    func show(model: AppModel, updater: AppUpdater) {
        activeModel = model
        model.setSurface(.settings, active: true)
        updater.checkIfStale()
        if let window = windowController?.window {
            window.title = tr("Настройки PurrCore")
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = tr("Настройки PurrCore")
        window.isRestorable = false
        window.minSize = NSSize(width: 560, height: 540)
        window.setFrameAutosaveName("PurrCoreSettings")
        window.contentViewController = NSHostingController(rootView: SettingsView(model: model, updater: updater))
        window.delegate = self
        window.center()

        let controller = NSWindowController(window: window)
        windowController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    func windowWillClose(_ notification: Notification) {
        activeModel?.setSurface(.settings, active: false)
        activeModel = nil
        windowController?.window?.contentViewController = nil
        windowController = nil
    }

    func refreshLocalizedTitle() {
        windowController?.window?.title = tr("Настройки PurrCore")
    }
}

@MainActor
final class SSDHealthWindowController: NSObject, NSWindowDelegate {
    private var windowController: NSWindowController?
    private weak var activeModel: AppModel?

    func show(model: AppModel) {
        activeModel = model
        model.setSurface(.ssdHealth, active: true)
        if let window = windowController?.window {
            window.title = tr("Здоровье SSD")
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = tr("Здоровье SSD")
        window.isRestorable = false
        window.minSize = NSSize(width: 500, height: 430)
        window.setFrameAutosaveName("PurrCoreSSDHealth")
        window.contentViewController = NSHostingController(rootView: SSDHealthView(model: model))
        window.delegate = self
        window.center()

        let controller = NSWindowController(window: window)
        windowController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    func windowWillClose(_ notification: Notification) {
        activeModel?.setSurface(.ssdHealth, active: false)
        activeModel = nil
        windowController?.window?.contentViewController = nil
        windowController = nil
    }

    func refreshLocalizedTitle() {
        windowController?.window?.title = tr("Здоровье SSD")
    }
}

@MainActor
final class PetStudioWindowController: NSObject, NSWindowDelegate {
    private var windowController: NSWindowController?

    func show(model: AppModel) {
        if let window = windowController?.window {
            window.title = tr("Студия питомца")
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 624),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = tr("Студия питомца")
        window.isRestorable = false
        window.minSize = NSSize(width: 740, height: 560)
        window.setFrameAutosaveName("PurrCorePetStudio")
        window.contentViewController = NSHostingController(
            rootView: PetStudioView(model: model, onClose: { [weak self] in
                self?.windowController?.window?.close()
            })
        )
        window.delegate = self
        window.center()

        let controller = NSWindowController(window: window)
        windowController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    func windowWillClose(_ notification: Notification) {
        windowController?.window?.contentViewController = nil
        windowController = nil
    }

    func refreshLocalizedTitle() {
        windowController?.window?.title = tr("Студия питомца")
    }
}
