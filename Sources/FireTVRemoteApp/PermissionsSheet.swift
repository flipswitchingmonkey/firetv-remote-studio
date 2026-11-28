import SwiftUI
import AppKit
import FireTVCore

extension AppPermission {
    var title: String {
        switch self {
        case .inputMonitoring: return String(localized: "Input Monitoring")
        case .accessibility: return String(localized: "Device Control and Data Access")
        }
    }
    var purpose: String {
        switch self {
        case .inputMonitoring: return String(localized: "Reads button presses from the Fire TV remote.")
        case .accessibility: return String(localized: "Sends the keys and shortcuts assigned to buttons (named Accessibility on older macOS versions).")
        }
    }
}

/// Single source of truth for runtime permission state and launch-time sequential prompting.
/// Views never call `AXIsProcessTrusted()` directly during body evaluation or before `requestSequentially` finishes.
@MainActor
final class PermissionsState: ObservableObject {
    @Published var isBootstrapping = false
    @Published var inputMonitoring: HIDMonitor.InputMonitoringAccess = .unknown
    @Published var accessibilityTrusted = false
    @Published var lastCheckedAt: Date?
    @Published var showSheet = false

    private var launchStarted = false

    var allGranted: Bool { inputMonitoring == .granted && accessibilityTrusted }

    var missing: [AppPermission] {
        var result: [AppPermission] = []
        if inputMonitoring != .granted { result.append(.inputMonitoring) }
        if !accessibilityTrusted { result.append(.accessibility) }
        return result
    }

    func isGranted(_ p: AppPermission) -> Bool {
        switch p {
        case .inputMonitoring: return inputMonitoring == .granted
        case .accessibility: return accessibilityTrusted
        }
    }

    func runLaunchPlan(_ plan: PermissionsBootstrap.Plan, controller: RemoteController) {
        guard !launchStarted else { return }
        launchStarted = true

        if case .reregister(let perms) = plan, !perms.isEmpty {
            isBootstrapping = true
            PermissionsBootstrap.requestSequentially(perms) { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.isBootstrapping = false
                    self.refresh(controller: controller)
                    controller.startIfEnabled()
                    if !self.allGranted { self.showSheet = true }
                }
            }
        } else {
            isBootstrapping = false
            refresh(controller: controller)
            controller.startIfEnabled()
            if !allGranted { showSheet = true }
        }
    }

    func refresh(controller: RemoteController? = nil) {
        guard !isBootstrapping else { return }
        inputMonitoring = HIDMonitor.inputMonitoringAccess
        accessibilityTrusted = ActionExecutor.accessibilityTrusted
        lastCheckedAt = Date()
        if allGranted { PermissionsBootstrap.rememberCurrentBuild() }
        if inputMonitoring == .granted { controller?.retryMonitoringIfBlocked() }
    }

    func request(_ p: AppPermission, controller: RemoteController? = nil) {
        guard !isBootstrapping else { return }
        p.request()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            Task { @MainActor in
                self?.refresh(controller: controller)
            }
        }
    }

    func resetAndRelaunch(controller: RemoteController? = nil) {
        guard !missing.isEmpty else { return }
        let toReset: [AppPermission] = inputMonitoring != .granted
            ? [.inputMonitoring, .accessibility]
            : [.accessibility]
        PermissionsBootstrap.resetAndRelaunch(permissions: toReset) { [weak self] in
            Task { @MainActor in
                self?.refresh(controller: controller)
            }
        }
    }
}

/// Shown once per app run when a permission is missing. Each row can request its permission (when still open)
/// or open System Settings on its list. Stale records from an ad-hoc rebuild are cleared and re-registered automatically at launch.
struct PermissionsSheet: View {
    @EnvironmentObject var permissions: PermissionsState
    @EnvironmentObject var ctl: RemoteController

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s4) {
            HStack(spacing: Theme.s3) {
                Image(systemName: permissions.allGranted ? "checkmark.shield.fill" : "hand.raised.fill")
                    .font(.system(size: 22)).foregroundStyle(permissions.allGranted ? Theme.success : Theme.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text(permissions.allGranted ? "Permissions allowed" : "Permissions needed").font(Theme.title)
                    Text("Fire TV Remote Studio checks for these permissions each time it opens.")
                        .font(Theme.caption).foregroundStyle(Theme.text2)
                }
            }
            ForEach(AppPermission.allCases) { row($0) }
            Text("After a rebuild the app's signature changes, so macOS keeps the old entry but no longer trusts it. The app detects this on the next start: it removes the old entry from both lists and asks again, which adds the current build. Allow both in System Settings, then quit and reopen once so Input Monitoring takes effect. If a switch is already on but this still says Not allowed, use Reset & re-add.")
                .font(Theme.caption).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
            HStack {
                if !permissions.allGranted {
                    Button("Reset & re-add") { permissions.resetAndRelaunch(controller: ctl) }
                }
                if permissions.inputMonitoring != .granted {
                    Button("Quit & Reopen") { _ = AppPermission.relaunchSelf() }
                }
                Spacer()
                Button("Re-check") { permissions.refresh(controller: ctl) }
                Button("Done") { permissions.showSheet = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.s5)
        .frame(width: 500)
        .onAppear { permissions.refresh(controller: ctl) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh(controller: ctl)
        }
    }

    private func row(_ p: AppPermission) -> some View {
        let ok = permissions.isGranted(p)
        let canRequest: Bool = {
            switch p {
            case .inputMonitoring: return permissions.inputMonitoring == .unknown
            case .accessibility: return !ok
            }
        }()
        return HStack(spacing: Theme.s3) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 18)).foregroundStyle(ok ? Theme.success : Theme.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).font(Theme.bodyStrong)
                Text(p.purpose).font(Theme.caption).foregroundStyle(Theme.text2)
                Text(ok ? String(localized: "Allowed") : String(localized: "Not allowed"))
                    .font(Theme.caption).foregroundStyle(ok ? Theme.success : Theme.warning)
            }
            Spacer()
            if !ok {
                if canRequest {
                    Button("Request permission") { permissions.request(p, controller: ctl) }
                }
                Button("Open System Settings") { p.openSettings() }
            }
        }
        .padding(Theme.s3)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radiusL))
        .accessibilityElement(children: .combine)
    }
}
