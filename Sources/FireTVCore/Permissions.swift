import Foundation
import AppKit
import Security
import CryptoKit
import os

/// The macOS privacy permissions the app needs (on macOS 27 the Accessibility pane is named
/// "Device Control and Data Access"). Checked when the app launches and from the permissions sheet.
public enum AppPermission: String, CaseIterable, Identifiable {
    case inputMonitoring, accessibility

    public var id: String { rawValue }

    /// Legacy UserDefaults flag retained for clean upgrades; `PermissionsBootstrap.pendingKey` now stores the
    /// ordered list of permissions to request after a reset-and-relaunch.
    public static let reregisterKey = "permissionsReregistering"

    private static let log = Logger(subsystem: "com.uaaa.firetv-remote-bridge", category: "permissions")

    public var isGranted: Bool {
        switch self {
        case .inputMonitoring: return HIDMonitor.hasInputMonitoringAccess
        case .accessibility: return ActionExecutor.accessibilityTrusted
        }
    }

    /// Lists this app under the permission in System Settings. Shows the system prompt if the decision is still open.
    public func request() {
        switch self {
        case .inputMonitoring: HIDMonitor.requestInputMonitoringAccess()
        case .accessibility: ActionExecutor.promptAccessibility()
        }
    }

    /// Opens System Settings at the privacy list that contains this permission.
    public func openSettings() {
        let anchor: String
        switch self {
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        case .accessibility: anchor = "Privacy_Accessibility"
        }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
    }

    /// Clears the stored decision for this app, then calls back on the main thread. A rebuilt ad-hoc app keeps its old
    /// list entry but macOS no longer matches it, so after a reset the next `request()` registers the current build.
    /// tccutil runs off the main thread so the UI does not stall.
    public func resetDecision(completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = Self.clearTCCRecord(for: self)
            DispatchQueue.main.async { completion(ok) }
        }
    }

    /// Synchronous variant used by the launch bootstrap, where the process is about to exit anyway.
    public static func clearTCCRecord(for permission: AppPermission) -> Bool {
        clearTCCRecord(service: permission.tccService)
    }

    public static func clearTCCRecord(service: String) -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", service, bundleID]
        do {
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                log.error("tccutil reset \(service, privacy: .public) exited with status \(p.terminationStatus)")
            }
            return p.terminationStatus == 0
        } catch {
            log.error("Failed to launch tccutil reset \(service, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    var tccService: String {
        switch self {
        case .inputMonitoring: return "ListenEvent"
        case .accessibility: return "Accessibility"
        }
    }

    /// Quits and reopens the app. macOS re-evaluates the Input Monitoring decision only when the process starts —
    /// a request in the same session after a reset is a no-op, and the grant itself only takes effect after a
    /// relaunch. Returns false when a relaunch is impossible (e.g. `swift run`, no .app bundle), so callers can
    /// fall back to an in-process request.
    @discardableResult
    public static func relaunchSelf() -> Bool {
        let url = Bundle.main.bundleURL
        guard url.pathExtension == "app" else { return false }
        // The shell waits for this process to really go away before opening a new copy: LaunchServices may
        // otherwise start the new instance while this one is still alive, and the single-instance guard in
        // AppDelegate would immediately terminate the new one.
        let pid = ProcessInfo.processInfo.processIdentifier
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [
            "-c",
            "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; /usr/bin/open -n \"$2\"",
            "_",
            "\(pid)",
            url.path
        ]
        do {
            try p.run()
        } catch {
            return false
        }
        terminateNow()
        return true
    }

    /// Ends any modal sheet first: AppKit refuses `terminate(nil)` while a sheet is attached, which previously
    /// left the old process running (and the freshly opened copy killing itself in the single-instance guard).
    public static func terminateNow() {
        for window in NSApp.windows {
            for sheet in window.sheets { window.endSheet(sheet) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { NSApp.terminate(nil) }
        // Safety net: if a sheet still blocks termination, leave the process so the relaunch script can proceed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { exit(0) }
    }
}

/// Startup permission bootstrap.
///
/// TCC stores a record per service, keyed by bundle identifier and validated against the code signature. An
/// ad-hoc build has a new signature after every rebuild, so the old record no longer matches: macOS reports the
/// permission as denied and refuses to prompt or show the build in System Settings.
///
/// Crucially, on macOS 27 `kTCCServiceListenEvent` (Input Monitoring) falls back to `kTCCServiceAccessibility`
/// (Device Control and Data Access) whenever no `ListenEvent` record exists. Simply calling `AXIsProcessTrusted()`
/// causes `universalaccessAuthWarn` to write a `kTCCServiceAccessibility` row (`authValue=0`), which prevents
/// `IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)` from prompting or adding the app to Input Monitoring.
/// Therefore this bootstrap strictly ensures `Input Monitoring` is checked, reset, and requested/committed
/// BEFORE `AXIsProcessTrusted()` / `AXIsProcessTrustedWithOptions` is ever called.
public enum PermissionsBootstrap {
    public enum Plan: Equatable {
        case normal
        case reregister([AppPermission])
        case exiting
    }

    public enum LaunchDecision: Equatable {
        case normal(rememberBuild: Bool)
        case reregister([AppPermission], rememberBuild: Bool)
        case resetAndRelaunch([AppPermission], waitBeforeAccessibilityReset: Bool)
    }

    static let fingerprintKey = "permissionsBinaryFingerprint"
    static let pendingKey = "permissionsPendingReregister"
    private static let log = Logger(subsystem: "com.uaaa.firetv-remote-bridge", category: "permissions")

    /// The versioned cdhash of the running build. Ad-hoc rebuilds get a new value, so it doubles as a build identity.
    public static var currentFingerprint: String? {
        if let codeHash = codeDirectoryHash { return "v2:" + codeHash }
        // Last resort when the code signature cannot be inspected: hash the executable itself.
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return "v2:" + digest
    }

    /// True when the running binary has an ad-hoc code signature (signature changes on every rebuild).
    public static var isAdHocSigned: Bool {
        guard let dict = signingInformation else { return false }
        let flags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        return (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0
    }

    private static var signingInformation: [String: Any]? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict
    }

    private static var codeDirectoryHash: String? {
        guard let dict = signingInformation else { return nil }
        let hash = (dict[kSecCodeInfoUnique as String] as? Data)
            ?? ((dict["cdhashes"] as? [Data])?.first)
        return hash?.map { String(format: "%02x", $0) }.joined()
    }

    /// Remember that the current build was registered. Called once the build is fully trusted (or after we
    /// requested it), so the next launch with the same binary does not reset anything.
    public static func rememberCurrentBuild() {
        UserDefaults.standard.set(currentFingerprint, forKey: fingerprintKey)
    }

    /// Orders permissions so `.inputMonitoring` always precedes `.accessibility`, deduplicating entries.
    static func ordered(_ permissions: [AppPermission]) -> [AppPermission] {
        var result: [AppPermission] = []
        if permissions.contains(.inputMonitoring) { result.append(.inputMonitoring) }
        if permissions.contains(.accessibility) { result.append(.accessibility) }
        return result
    }

    /// Pure launch decision logic so all TCC ordering invariants can be unit-tested without touching live TCC.
    public static func decideAtLaunch(
        pendingReregister: [AppPermission],
        previousFingerprint: String?,
        currentFingerprint: String?,
        isAppBundle: Bool,
        isAdHocSigned: Bool,
        inputMonitoringAccess: () -> HIDMonitor.InputMonitoringAccess,
        accessibilityTrusted: () -> Bool
    ) -> LaunchDecision {
        // Rule 1: Post-reset relaunch — do NOT touch TCC checks before requesting in order.
        if !pendingReregister.isEmpty {
            return .reregister(ordered(pendingReregister), rememberBuild: true)
        }

        // Rule 2: Always check Input Monitoring first; never touch Accessibility if Input Monitoring is unknown.
        let im = inputMonitoringAccess()
        switch im {
        case .granted:
            if accessibilityTrusted() {
                return .normal(rememberBuild: true)
            }
            if previousFingerprint != currentFingerprint {
                return isAppBundle
                    ? .resetAndRelaunch([.accessibility], waitBeforeAccessibilityReset: true)
                    : .reregister([.accessibility], rememberBuild: true)
            }
            return .normal(rememberBuild: false)

        case .unknown:
            // Neither ListenEvent nor Accessibility exists in TCC; do NOT call accessibilityTrusted().
            return .reregister([.inputMonitoring, .accessibility], rememberBuild: true)

        case .denied:
            if previousFingerprint == currentFingerprint {
                return .normal(rememberBuild: false)
            }
            if !isAppBundle {
                return .reregister([.inputMonitoring, .accessibility], rememberBuild: true)
            }
            if isAdHocSigned {
                // Neither old ad-hoc TCC record can match the new cdhash; avoid calling accessibilityTrusted().
                return .resetAndRelaunch([.inputMonitoring, .accessibility], waitBeforeAccessibilityReset: false)
            }
            if accessibilityTrusted() {
                return .resetAndRelaunch([.inputMonitoring], waitBeforeAccessibilityReset: false)
            }
            return .resetAndRelaunch([.inputMonitoring, .accessibility], waitBeforeAccessibilityReset: true)
        }
    }

    /// Runs first thing in `main()`, before SwiftUI creates the controller or touches any TCC API.
    /// Returns a plan; the app should exit immediately when it is `.exiting`.
    public static func prepareAtLaunch() -> Plan {
        let defaults = UserDefaults.standard
        var pending = (defaults.stringArray(forKey: pendingKey) ?? []).compactMap(AppPermission.init(rawValue:))
        if pending.isEmpty && defaults.bool(forKey: AppPermission.reregisterKey) {
            pending = [.inputMonitoring, .accessibility]
        }

        let isAppBundle = Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
        let decision = decideAtLaunch(
            pendingReregister: pending,
            previousFingerprint: defaults.string(forKey: fingerprintKey),
            currentFingerprint: currentFingerprint,
            isAppBundle: isAppBundle,
            isAdHocSigned: isAdHocSigned,
            inputMonitoringAccess: { HIDMonitor.inputMonitoringAccess },
            accessibilityTrusted: { ActionExecutor.accessibilityTrusted }
        )

        defaults.removeObject(forKey: pendingKey)
        defaults.set(false, forKey: AppPermission.reregisterKey)

        switch decision {
        case .normal(let remember):
            if remember { rememberCurrentBuild() }
            return .normal

        case .reregister(let perms, let remember):
            if remember { rememberCurrentBuild() }
            return .reregister(perms)

        case .resetAndRelaunch(let perms, let waitBeforeAX):
            let toReset = ordered(perms)
            var anySucceeded = false
            if toReset.contains(.inputMonitoring) {
                if AppPermission.clearTCCRecord(for: .inputMonitoring) { anySucceeded = true }
            }
            if toReset.contains(.accessibility) {
                if waitBeforeAX { Thread.sleep(forTimeInterval: 0.15) }
                if AppPermission.clearTCCRecord(for: .accessibility) { anySucceeded = true }
            }
            guard anySucceeded else {
                log.error("Failed to reset stale TCC records for \(toReset.map(\.rawValue).joined(separator: ","), privacy: .public)")
                rememberCurrentBuild()
                return .normal
            }
            defaults.set(toReset.map(\.rawValue), forKey: pendingKey)
            defaults.synchronize()
            log.notice("Cleared stale TCC records for \(toReset.map(\.rawValue).joined(separator: ","), privacy: .public); relaunching")
            scheduleRelaunchAfterExit()
            return .exiting
        }
    }

    /// Requests permissions sequentially on the main queue: Input Monitoring is requested and allowed to commit
    /// in `tccd` before Accessibility is ever touched, avoiding the macOS 27 `ListenEvent` → `Accessibility` fallback trap.
    public static func requestSequentially(_ permissions: [AppPermission], completion: @escaping () -> Void) {
        let queue = ordered(permissions)
        if queue.contains(.inputMonitoring) {
            log.notice("Requesting Input Monitoring permission")
            HIDMonitor.requestInputMonitoringAccess()
            waitForListenEventCommit(remainingAttempts: 40) {
                requestAccessibilityIfNeeded(in: queue, completion: completion)
            }
        } else {
            requestAccessibilityIfNeeded(in: queue, completion: completion)
        }
    }

    private static func waitForListenEventCommit(remainingAttempts: Int, completion: @escaping () -> Void) {
        if HIDMonitor.inputMonitoringAccess != .unknown || remainingAttempts <= 0 {
            completion()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            waitForListenEventCommit(remainingAttempts: remainingAttempts - 1, completion: completion)
        }
    }

    private static func requestAccessibilityIfNeeded(in permissions: [AppPermission], completion: @escaping () -> Void) {
        guard permissions.contains(.accessibility) else {
            completion()
            return
        }
        log.notice("Requesting Device Control and Data Access (Accessibility) permission")
        ActionExecutor.promptAccessibility()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            completion()
        }
    }

    /// Clears stale TCC records for the specified permissions and relaunches the app so the fresh process can
    /// register this build. If `.inputMonitoring` is reset, `.accessibility` is always reset alongside it so an
    /// existing Accessibility row does not suppress the Input Monitoring prompt.
    public static func resetAndRelaunch(permissions: [AppPermission], fallbackCompletion: (() -> Void)? = nil) {
        let toReset: [AppPermission] = permissions.contains(.inputMonitoring)
            ? [.inputMonitoring, .accessibility]
            : (permissions.contains(.accessibility) ? [.accessibility] : [])
        guard !toReset.isEmpty else { return }

        DispatchQueue.global(qos: .userInitiated).async {
            for p in toReset { _ = AppPermission.clearTCCRecord(for: p) }
            DispatchQueue.main.async {
                let defaults = UserDefaults.standard
                defaults.set(toReset.map(\.rawValue), forKey: pendingKey)
                defaults.set(false, forKey: AppPermission.reregisterKey)
                defaults.synchronize()
                if AppPermission.relaunchSelf() { return }
                defaults.removeObject(forKey: pendingKey)
                requestSequentially(toReset) { fallbackCompletion?() }
            }
        }
    }

    private static func scheduleRelaunchAfterExit() {
        let url = Bundle.main.bundleURL
        let pid = ProcessInfo.processInfo.processIdentifier
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [
            "-c",
            "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; /usr/bin/open -n \"$2\"",
            "_",
            "\(pid)",
            url.path
        ]
        try? p.run()
    }
}
