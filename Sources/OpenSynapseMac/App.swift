import AppKit
import RazerCore
import SwiftUI

/// Whether the app shows in the Dock. Cmd+Q closes the windows and leaves only the menu bar item
/// running, like iStat Menus; opening a window brings the Dock icon back.
enum DockPresence {
    static func hideToMenuBar() {
        NSApp.windows.filter(\.canBecomeMain).forEach { $0.close() }
        NSApp.setActivationPolicy(.accessory)
        // Hands focus to the previous app; an accessory app would otherwise stay active.
        NSApp.hide(nil)
    }

    static func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.unhide(nil)
    }

    /// Captured from a SwiftUI view, because AppKit callbacks such as a Dock icon click have no
    /// SwiftUI environment to open a window from.
    @MainActor static var openWindow: OpenWindowAction?

    /// Brings the main window forward, opening a new one when it was closed.
    @MainActor static func showMainWindow() {
        show()
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.identifier?.rawValue.hasPrefix("main") == true }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow?(id: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Keeps the scene's window opener available to `DockPresence`.
private struct CapturesOpenWindow: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear { DockPresence.openWindow = openWindow }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Running the bare SwiftPM binary (not the .app bundle) starts as a background process.
        if ProbeRunner.requested {
            NSApp.setActivationPolicy(.accessory)
            NSApp.windows.forEach { $0.orderOut(nil) }
            Task { @MainActor in await ProbeRunner.run() }
            return
        }
        if let directory = SnapshotRenderer.outputDirectory {
            // Stay out of the Dock and off screen while rendering.
            NSApp.setActivationPolicy(.accessory)
            NSApp.windows.forEach { $0.orderOut(nil) }
            Task { @MainActor in await SnapshotRenderer.run(into: directory) }
            return
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A Dock icon click, or launching the app again from Finder or Spotlight. SwiftUI does not
    /// open a window here by itself once the main window was closed, so open it explicitly.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DockPresence.showMainWindow()
        return false
    }
}

@main
struct OpenSynapseMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("OpenSynapse", id: "main") {
            ContentView()
                .environment(model)
                .modifier(CapturesOpenWindow())
        }
        .defaultSize(width: 1100, height: 760)
        .commands {
            // Only the menu command changes: logout, shutdown and the Dock's Quit still quit.
            CommandGroup(replacing: .appTermination) {
                Button(L("退出到菜单栏", "Quit to Menu Bar")) { DockPresence.hideToMenuBar() }
                    .keyboardShortcut("q", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button(L("重新扫描设备", "Rescan Devices")) { Task { await model.rescan() } }
                    .keyboardShortcut("r", modifiers: .command)
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }

        MenuBarExtra {
            MenuBarContent()
                .environment(model)
        } label: {
            Image(systemName: "computermouse")
                .modifier(CapturesOpenWindow())
        }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if app.availableItems.isEmpty {
            Text(L("没有可控制的雷蛇设备", "No controllable Razer devices"))
        }
        ForEach(app.availableItems) { item in
            DeviceQuickMenu(item: item) {
                app.selection = .device(item.id)
                showMainWindow()
            }
        }
        Divider()
        Button(L("重新扫描", "Rescan")) { Task { await app.rescan() } }
        Button(L("打开主窗口", "Open Main Window")) { showMainWindow() }
        Divider()
        Button(L("完全退出", "Quit Completely")) { NSApp.terminate(nil) }
    }

    private func showMainWindow() {
        DockPresence.openWindow = openWindow
        DockPresence.showMainWindow()
    }
}
