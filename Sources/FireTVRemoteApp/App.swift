import SwiftUI
import AppKit
import FireTVCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Decided in `FireTVMain.main()` before SwiftUI (and the controller's HID monitor) starts.
    static var launchPlan: PermissionsBootstrap.Plan = .normal
    /// Created with `autoStart: false`: monitoring starts only after the permission bootstrap finishes.
    static let controller = RemoteController(autoStart: false)
    @MainActor static let permissions = PermissionsState()
    private var terminatingDuplicate = false

    func applicationWillFinishLaunching(_ n: Notification) {
        // Single instance: a second copy would fight for the HID device.
        if let bid = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid).filter { $0 != NSRunningApplication.current }
            if let other = others.first {
                terminatingDuplicate = true
                other.activate()
                NSApp.terminate(nil)
                return
            }
        }
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        guard !terminatingDuplicate else { return }
        Task { @MainActor in
            Self.permissions.runLaunchPlan(Self.launchPlan, controller: Self.controller)
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ n: Notification) { AppDelegate.controller.shutdown() }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { true }
}

@main
enum FireTVMain {
    static func main() {
        // Must run before SwiftUI/Bundle resolves Localizable.strings.
        LanguageManager.applyStoredLanguage()
        // Avoid running TCC bootstrap from a duplicate copy before AppDelegate terminates it.
        let hasOtherInstance = Bundle.main.bundleIdentifier.map { bid in
            !NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0 != NSRunningApplication.current }.isEmpty
        } ?? false
        if hasOtherInstance {
            AppDelegate.launchPlan = .normal
            FireTVRemoteApp.main()
            return
        }
        // Must run before SwiftUI creates RemoteController: stale TCC records are cleared and the app relaunches
        // so the fresh process can register this build's signature.
        let plan = PermissionsBootstrap.prepareAtLaunch()
        if plan == .exiting { exit(0) }
        AppDelegate.launchPlan = plan
        FireTVRemoteApp.main()
    }
}

struct FireTVRemoteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var editor = EditorState()

    var body: some Scene {
        WindowGroup("Fire TV Remote Studio", id: "main") {
            MainView()
                .environmentObject(AppDelegate.controller)
                .environmentObject(AppDelegate.permissions)
                .environmentObject(editor)
                .preferredColorScheme(editor.appearance.scheme)
                .tint(Theme.accent)
        }
        .windowToolbarStyle(.unifiedCompact)
        .defaultSize(width: 1040, height: 720)

        Settings {
            SettingsView()
                .environmentObject(AppDelegate.controller)
                .environmentObject(AppDelegate.permissions)
                .environmentObject(editor)
                .preferredColorScheme(editor.appearance.scheme)
                .tint(Theme.accent)
        }

        MenuBarExtra {
            MenuBarContent().environmentObject(AppDelegate.controller)
        } label: {
            Image(systemName: "tv.and.mediabox")
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var ctl: RemoteController
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(statusLine)
        Text("Active layers: \(ctl.activeLayers.first.map { ctl.config.layers[safe: $0]?.name ?? "\($0)" } ?? "-")")
        if let b = ctl.lastPressed { Text("Last button: \(b.displayName)") }
        Divider()
        Button("Open editor") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }.keyboardShortcut("e")
        Button(ctl.monitor.isRunning ? String(localized: "Stop monitoring") : String(localized: "Start monitoring")) { ctl.setMonitoring(!ctl.monitor.isRunning) }
        Divider()
        Button("Exit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
    var statusLine: String {
        switch ctl.hidStatus {
        case .stopped: return String(localized: "Not monitoring")
        case .waitingForDevice: return String(localized: "○ Remote not connected (waiting)")
        case .connected(let n): return String(localized: "● \(n) Connecting")
        case .blocked: return String(localized: "⚠ Cannot open device")
        }
    }
}
