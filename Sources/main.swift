import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

if CommandLine.arguments.contains("--dump") { Dump.run() }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

/// Borderless panels refuse key status by default, which would break clicks and the segmented picker.
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?

    private let store = Store()
    private var statusItem: NSStatusItem!
    private var panel: FloatingPanel!
    private var subs = Set<AnyCancellable>()
    private var hotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self

        // New status items land at the far left of the icons, which on notched Macs is often behind the notch.
        // Seed a position next to the system icons; once the user ⌘-drags it, macOS keeps their choice.
        let positionKey = "NSStatusItem Preferred Position culprit"
        if UserDefaults.standard.object(forKey: positionKey) == nil {
            UserDefaults.standard.set(360.0, forKey: positionKey)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "culprit"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.imagePosition = .imageLeading
        store.$snap.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateStatusItem() }.store(in: &subs)
        updateStatusItem()

        let host = NSHostingView(rootView: PanelView().environmentObject(store))
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor),
            host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])

        panel = FloatingPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = effect
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            self?.hidePanel()
        }

        registerHotKey()
    }

    /// Double-clicking the app in Finder / launching from Spotlight while it's running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    @objc func togglePanel() {
        panel.isVisible ? hidePanel() : showPanel()
    }

    private func showPanel() {
        guard let screen = statusItem.button?.window?.screen ?? NSScreen.main else { return }
        let size = panel.contentView?.fittingSize ?? NSSize(width: 440, height: 600)
        let top = screen.visibleFrame.maxY - 6
        var x = screen.visibleFrame.maxX - size.width - 10

        // Anchor under the menu bar icon, unless it's hidden behind the notch or squeezed off the bar.
        if let button = statusItem.button, let w = button.window {
            let frame = w.convertToScreen(button.convert(button.bounds, to: nil))
            if isVisibleInMenuBar(frame, on: screen) {
                x = min(max(frame.midX - size.width / 2, screen.visibleFrame.minX + 10), screen.visibleFrame.maxX - size.width - 10)
            }
        }
        panel.setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)
        store.panelOpen = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func hidePanel() {
        panel.orderOut(nil)
        store.panelOpen = false
    }

    private func isVisibleInMenuBar(_ frame: NSRect, on screen: NSScreen) -> Bool {
        guard frame.width > 0, screen.frame.intersects(frame) else { return false }
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { return true }
        let notch = NSRect(x: screen.frame.minX + left.maxX, y: frame.minY, width: right.minX - left.maxX, height: frame.height)
        return !frame.intersects(notch)
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let snap = store.snap
        let b = snap.battery
        let symbol = snap.hogId != nil ? "flame.fill" : (b?.onBattery == false ? "powerplug.fill" : "bolt.fill")
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Culprit")
        image?.isTemplate = true
        button.image = image
        let text = b?.onBattery == true ? Fmt.watts(b!.watts) : "\(b?.percent ?? 0)%"
        button.attributedTitle = NSAttributedString(string: " " + text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
        ])
    }

    // MARK: - Global shortcut ⌃⌥B (works even when the icon is hidden by the notch)

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { AppDelegate.shared?.togglePanel() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x43_55_4C_50), id: 1) // 'CULP'
        RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
    }
}
