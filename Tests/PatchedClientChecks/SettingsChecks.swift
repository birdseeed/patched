import Foundation
import SwiftUI
import AppKit
import PatchedShell
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

@MainActor private final class SettingsOpener: ExternalURLOpening {
    var opened: [URL] = []
    func open(_ url: URL) -> Bool { opened.append(url); return true }
    func openApplication(bundleID: String) async -> Bool { false }
    func openApplication(atPath path: String, expectedBundleID: String, expectedTeamID: String?) async -> AppOpenResult { .failed }
}
@MainActor private final class PermissionAnswer { var value: NotificationPermission; var reads = 0
    init(_ value: NotificationPermission) { self.value = value } }
@MainActor private func settingsPaint(_ session: NativeClientSession) throws -> Data {
    let app = NSApplication.shared
    if app.activationPolicy() != .prohibited { _ = app.setActivationPolicy(.prohibited) }
    // Larger than the fixed Settings window, which opens on General with its notification and version sections.
    let host = NSHostingView(rootView: NativeClientSettingsView(session: session).frame(width: 900, height: 1000))
    host.frame = NSRect(x: 0, y: 0, width: 900, height: 1000)
    let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    defer { window.close() }
    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
    let deadline = Date().addingTimeInterval(0.15)
    while Date() < deadline { _ = RunLoop.current.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.01))) }
    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
    guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CheckFailure(description: "Settings bitmap unavailable") }
    host.cacheDisplay(in: host.bounds, to: bitmap)
    try expect(!window.isVisible && !app.isActive, "Settings capture became visible/active")
    guard let bytes = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure(description: "Settings pixels unavailable") }
    return bytes
}

/// macOS's behaviour on first registration: register() records the daemon, then throws while approval is pending.
private final class PendingApprovalRegistration: PrivilegedHelperRegistering, @unchecked Sendable {
    private let lock = NSLock()
    private var current: PrivilegedHelperStatus = .notRegistered
    var registers = 0
    var status: PrivilegedHelperStatus { lock.withLock { current } }
    func register() throws {
        lock.withLock { registers += 1; current = .requiresApproval }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
    }
    func unregister() async throws { lock.withLock { current = .notRegistered } }
    func openLoginItemsSettings() {}
    func approve() { lock.withLock { current = .enabled } }
}

@MainActor func registerSettingsChecks() {
    check("admin helper: a first launch registers it, shows the banner and says Almost on, not an error") {
        let registration = PendingApprovalRegistration()
        let defaults = UserDefaults(suiteName: "helper-reconcile-\(UUID().uuidString)")!
        let controller = AdminHelperController(registration: registration, defaults: defaults,
                                               preference: { PrivilegedHelperPreference(wanted: true, locked: false) })
        controller.reconcile()
        try expect(registration.registers == 1, "registers: \(registration.registers)")
        try expect(controller.showsBanner, "no Turn On banner while approval is pending")
        try expect(controller.errorText == nil, "approval pending reported as an error: \(controller.errorText ?? "")")
        try expect(controller.statusText.hasPrefix("Almost on"), "status text: \(controller.statusText)")
        controller.reconcile()
        try expect(registration.registers == 1, "registered again while approval was pending")
    }
    check("admin helper: approving it in Login Items clears the banner when Patched comes back, with no relaunch") {
        let registration = PendingApprovalRegistration()
        let defaults = UserDefaults(suiteName: "helper-approval-\(UUID().uuidString)")!
        let controller = AdminHelperController(registration: registration, defaults: defaults,
                                               preference: { PrivilegedHelperPreference(wanted: true, locked: false) })
        controller.watchForApproval()
        controller.reconcile()
        try expect(controller.showsBanner, "no banner while approval is pending")
        registration.approve()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try expect(!controller.showsBanner && controller.isActive, "banner still showing after approval: \(controller.status)")
        try expect(controller.statusText.hasPrefix("On."), "status text: \(controller.statusText)")
        let view = code(try source("Sources/PatchedClient/AdminHelper.swift"))
        try expect(view.contains("Timer.scheduledTimer(withTimeInterval: Self.approvalPollInterval"),
                   "no periodic look while approval is pending (Patched may stay in front)")
    }
    check("settings: notification status text covers every permission and never claims an unknown state") {
        let answer = PermissionAnswer(.unknown)
        let status = NotificationStatusController(reader: { deliver in answer.reads += 1; deliver(answer.value) })
        try expect(status.permission == .unknown && answer.reads == 0, "Construction read notification permission")
        var texts: [NotificationPermission: String] = [:]
        for permission in [NotificationPermission.allowed, .denied, .notDetermined, .unknown] {
            answer.value = permission; status.refresh()
            try expect(status.permission == permission, "Refresh did not publish \(permission)")
            texts[permission] = status.statusText
        }
        try expect(answer.reads == 4 && Set(texts.values).count == 4, "Permission states share wording")
        try expect(texts[.unknown] == "Notification status is unavailable." && texts[.allowed]!.contains("on")
                   && texts[.denied]!.contains("off"), "Notification wording is misleading")
    }
    check("settings: Open Notification Settings opens exactly the macOS Notifications pane") {
        let opener = SettingsOpener()
        let session = NativeClientSession(navigation: ShellNavigation(destination: .updates), urlOpener: opener)
        try expect(session.openNotificationSettings(), "Notification Settings did not open")
        try expect(opener.opened == [URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!],
                   "Opened the wrong place: \(opener.opened)")
        let inert = NativeClientSession(navigation: ShellNavigation(destination: .updates))
        try expect(!inert.openNotificationSettings(), "The inert opener opened something")
    }
    check("settings: the screen paints with each notification state and starts no check") {
        let answer = PermissionAnswer(.allowed)
        let status = NotificationStatusController(reader: { $0(answer.value) })
        let session = NativeClientSession(navigation: ShellNavigation(destination: .updates), notificationStatus: status)
        let allowed = try settingsPaint(session)
        answer.value = .denied; status.refresh()
        let denied = try settingsPaint(session)
        try expect(allowed != denied, "Notification state does not change the Settings screen")
        try expect(!session.appUpdates.hasChecked && session.appUpdates.phase != .checking, "Settings started a check")
    }
    check("settings: Make open apps update sits under automatic updates, locks when managed and says when a value was ignored") {
        let view = code(try source("Sources/PatchedClient/SettingsView.swift"))
        for token in ["Text(\"Make open apps update\")", ".disabled(!automaticUpdates.canChangeOpenAppDeferrals)",
                      "Text(\"Countdown before quitting\")", ".disabled(!automaticUpdates.canChangeOpenAppCountdown)",
                      "lockedNote(automaticUpdates.openAppDeferralsLocked)", "lockedNote(automaticUpdates.openAppCountdownLocked)",
                      "Button(\"Learn More…\") { openURL(Self.updatesFAQURL) }",
                      "AutomaticUpdateSettings.openAppInvalidNote", "Self.openAppsDetailText"] {
            try expect(view.contains(token), "Settings lacks \(token)")
        }
        let updatesBody = view.range(of: "private var updates: some View")!.lowerBound
        let openAt = view.range(of: "Text(\"Make open apps update\")")!.lowerBound, macOSBody = view.range(of: "private var macOS: some View")!.lowerBound
        try expect(updatesBody < openAt && openAt < macOSBody, "Make open apps update is not on the Updates page")
        try expect(SettingsView.openAppsDetailText.hasPrefix("Open apps are skipped unless this is on."), "detail text: \(SettingsView.openAppsDetailText)")
        // While automatic updates are off the pickers are greyed out, and a note under them says why.
        try expect(view.contains("if !automaticUpdates.isEnabled && !automaticUpdates.openAppDeferralsLocked {")
                   && view.contains("Text(verbatim: Self.openAppsNeedAutomaticText)"), "Settings does not explain the greyed out open app pickers")
        let noteAt = view.range(of: "Self.openAppsNeedAutomaticText)")!.lowerBound, countdownAt = view.range(of: "Text(\"Countdown before quitting\")")!.lowerBound
        try expect(openAt < noteAt && noteAt < countdownAt, "The note is not under Make open apps update")
        try expect(SettingsView.openAppsNeedAutomaticText.hasPrefix("Turn on Install updates automatically"), "note: \(SettingsView.openAppsNeedAutomaticText)")
        // A managed value is locked, and an invalid one is reported and turns enforcement off.
        struct Forced: ManagedPreferenceReading {
            let forced: [String: Any]
            func isForced(_ key: String) -> Bool { forced[key] != nil }
            func forcedValue(forKey key: String) -> Any? { forced[key] }
        }
        let store = MemoryAutomaticUpdateStore(); store.enabled = true
        let managed = AutomaticUpdateSettings(store: store, managed: ManagedPreferences(reader: Forced(forced: [AutomaticUpdateSettings.openAppDeferralsKey: 3])))
        try expect(managed.openAppDeferralsLocked && !managed.canChangeOpenAppDeferrals && managed.openAppDeferrals == 3, "managed value not locked")
        let ignored = AutomaticUpdateSettings(store: MemoryAutomaticUpdateStore(), managed: ManagedPreferences(reader: Forced(forced: [AutomaticUpdateSettings.openAppCountdownKey: "ten"])))
        try expect(ignored.openAppValueIgnored && !ignored.enforcesOpenApps, "an invalid value was not reported")
    }
    check("settings: the screen holds only Open at login, the schedule line, automatic updates, notifications and the version") {
        let view = code(try source("Sources/PatchedClient/SettingsView.swift"))
        for token in ["OpenAtLoginView(controller: openAtLogin)", "Self.scheduleText", "notifications.statusText",
                      "Open Notification Settings", "Text(\"Version\")", "Install updates automatically",
                      ".disabled(automaticUpdates.enabledLocked)", ".disabled(automaticUpdates.timeLocked || !(automaticUpdates.isEnabled || automaticUpdates.selfUpdatesEnabled))",
                      "AutomaticUpdateSettings.lockedNote", "AutomaticUpdateSettings.invalidNote", "Form {", ".formStyle(.grouped)", "Section(",
                      "Text(\"Also update Patched itself\")", ".disabled(!automaticUpdates.canChangeSelfUpdates)",
                      "automaticUpdates.setSelfUpdatesEnabled(", "AutomaticUpdateSettings.selfUpdatesDetailText"] {
            try expect(view.contains(token), "Settings lacks \(token)")
        }
        // Directly under "Install updates automatically", before the time.
        let automaticAt = view.range(of: "Text(\"Install updates automatically\")")!.lowerBound
        let selfAt = view.range(of: "Text(\"Also update Patched itself\")")!.lowerBound
        let timeAt = view.range(of: "DatePicker(")!.lowerBound
        try expect(automaticAt < selfAt && selfAt < timeAt, "The Patched-itself box is not between the automatic updates switch and the time")
        try expect(!SettingsView.automaticDetailText.contains("skips open apps, Patched itself"), "Detail text still says Patched itself is always skipped")
        try expect(SettingsView.scheduleText == "Patched checks for updates when it opens and every 3 hours.",
                   "Schedule line changed")
        for stale in ["Toggle(\"Automatic", "Pause", "Network", "Diagnostics", "Save schedule", "Reload saved", "requestAuthorization"] {
            try expect(!view.contains(stale), "Settings still has \(stale)")
        }
        // Laid out like System Settings, so no page outgrows a small laptop screen: a sidebar of General, Updates
        // and macOS, and the window titled after the chosen page. General opens first and holds notifications (the
        // paint check above relies on that); the schedule line's "below" points at automatic updates on Updates.
        try expect(view.contains("case general, updates, macOS") && view.contains("@State private var pane: Pane = .general")
                   && view.contains(".listStyle(.sidebar)") && view.contains("SettingsWindowTitle(title: pane.title)")
                   && view.contains("case .general: general") && view.contains("case .updates: updates") && view.contains("case .macOS: macOS"),
                   "Settings is not a General, Updates, macOS sidebar with a page title")
        try expect(SettingsView.Pane.allCases.map(\.title) == ["General", "Updates", "macOS"], "Sidebar titles changed")
        let generalBody = view.range(of: "private var general: some View")!.lowerBound, updatesBody = view.range(of: "private var updates: some View")!.lowerBound
        let notificationsAt = view.range(of: "Text(\"Notifications\")")!.lowerBound, scheduleAt = view.range(of: "Self.scheduleText")!.lowerBound
        let macOSBody = view.range(of: "private var macOS: some View")!.lowerBound, macOSAt = view.range(of: "Text(\"macOS updates\")")!.lowerBound
        try expect(generalBody < notificationsAt && notificationsAt < updatesBody && updatesBody < scheduleAt && scheduleAt < automaticAt
                   && automaticAt < macOSBody && macOSBody < macOSAt, "Sections are on the wrong pages")
        let root = code(try source("Sources/PatchedClient/NativeClientSession.swift"))
        try expect(!root.contains("case .settings") && !root.contains("SettingsView(") && !root.contains("NativeScheduleSettingsView")
                   && !root.contains("NativeNetworkSettingsView") && !root.contains("unavailable in this preview"), "Root still routes settings inside the main window")
        let app = code(try source("Sources/PatchedApp/PatchedApp.swift"))
        try expect(app.contains("Settings {") && app.contains("NativeClientSettingsView(session: session)"), "No standard Settings scene")
    }
}
