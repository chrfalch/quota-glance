import AppKit
import Combine
import SwiftUI

@main
enum QuotaGlanceApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        mainMenu.addItem(appItem)
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        app.mainMenu = mainMenu

        let controller = MenuBarController()
        app.delegate = controller
        app.run()
        withExtendedLifetime(controller) {}
    }
}

@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let store = SubscriptionStore()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var observations = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.imagePosition = .imageOnly
        popover.behavior = .transient
        popover.animates = true
        let overview = NSHostingController(rootView: OverviewView(
            store: store,
            openSettings: { [weak self] in self?.openSettings() }
        ))
        overview.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        popover.contentViewController = overview
        Publishers.CombineLatest3(store.$subscriptions, store.$readings, store.$now)
            .sink { [weak self] subscriptions, readings, time in
                self?.updateStatus(subscriptions, readings: readings, at: time)
            }
            .store(in: &observations)
        store.start()
        if store.subscriptions.isEmpty { openSettings() }
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func openSettings() {
        popover.performClose(nil)
        let window: NSWindow
        if let existing = settingsWindow {
            window = existing
        } else {
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 530, height: 450),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = "Quota Glance Settings"
            window.contentMinSize = NSSize(width: 490, height: 415)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentViewController = NSHostingController(rootView: PreferencesView(store: store))
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settingsWindow { settingsWindow = nil }
    }

    private func updateStatus(_ subscriptions: [Subscription], readings: [UUID: UsageReading], at time: Date) {
        guard let button = statusItem?.button else { return }
        if subscriptions.isEmpty {
            button.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "Quota Glance")
            button.toolTip = "Quota Glance"
            button.setAccessibilityLabel("Quota Glance")
            return
        }

        let windows = subscriptions.map { readings[$0.id]?.currentWindow(at: time) }
        let description = zip(subscriptions, windows).map { pair in
            let (subscription, window) = pair
            return "\(subscription.name) (\(subscription.provider.name)): \(window?.remainingText ?? "usage unavailable")"
        }.joined(separator: "\n")
        let entries = zip(subscriptions, windows).map { ($0.provider, $1?.level ?? .unknown) }
        button.image = Self.statusImage(for: entries)
        button.toolTip = description
        button.setAccessibilityLabel("Quota Glance. \(description)")
    }

    static func statusImage(for entries: [(Provider, UsageLevel)]) -> NSImage {
        let side = 13.0
        let spacing = 4.0
        let border = 1.25
        let radius = 3.0
        let width = Double(entries.count) * (side + spacing) - spacing
        let image = NSImage(size: NSSize(width: width, height: 17), flipped: false) { _ in
            for (index, entry) in entries.enumerated() {
                let (provider, level) = entry
                let rect = NSRect(x: Double(index) * (side + spacing), y: 2, width: side, height: side)
                level.fill.setFill()
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                let interior = rect.insetBy(dx: border, dy: border)
                let innerRadius = radius - border
                NSColor.white.setFill()
                NSBezierPath(roundedRect: interior, xRadius: innerRadius, yRadius: innerRadius).fill()
                NSImage(named: provider.markAsset)?.draw(in: rect.insetBy(dx: 1.75, dy: 1.75))
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

extension UsageLevel {
    var fill: NSColor {
        switch self {
        case .available: NSColor(srgbRed: 0.24, green: 0.78, blue: 0.52, alpha: 1)
        case .low: NSColor(srgbRed: 0.98, green: 0.76, blue: 0.30, alpha: 1)
        case .critical: NSColor(srgbRed: 0.80, green: 0.20, blue: 0.27, alpha: 1)
        case .unknown: NSColor(srgbRed: 0.38, green: 0.41, blue: 0.46, alpha: 1)
        }
    }
}
