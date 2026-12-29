import AppKit
import SwiftUI
import UpdateInstaller
import UpdateSources

/// The privileged helper's switch, status and one-time approval banner. Opt-out: Patched registers the helper by
/// itself (at launch, after an update), and macOS then asks an administrator once to allow it in System Settings >
/// General > Login Items. Turning the switch off unregisters it. An organisation can force it either way with the
/// managed `AdminHelperEnabled` key, and pre-approve it with a managed login items payload.
@MainActor public final class AdminHelperController: ObservableObject {
    public static let bannerTitle = String(localized: "Let Patched update apps that need admin rights")
    public static let bannerText = String(localized: "Some apps, like Google Drive, are owned by the system. Allow Patched in Login Items once, and it updates them without asking for a password.")
    public static let bannerButton = String(localized: "Turn On…")
    public static let bannerDismiss = String(localized: "Not Now")
    public static let settingsLabel = String(localized: "Update apps that need admin rights")
    public static let settingsDetail = String(localized: "Patched's admin helper updates apps owned by the system, such as Google Drive, without a password. It only installs updates signed by the app's own developer, checked by Apple, and newer than what you have. Rolling one of these apps back asks for an administrator's password.")
    static let dismissedKey = "AdminHelperBannerDismissed"

    @Published public private(set) var status: PrivilegedHelperStatus
    @Published public private(set) var preference: PrivilegedHelperPreference
    @Published public private(set) var errorText: String?
    @Published public private(set) var bannerDismissed: Bool
    private let registration: any PrivilegedHelperRegistering
    private let readPreference: () -> PrivilegedHelperPreference
    private let defaults: UserDefaults

    public init(registration: any PrivilegedHelperRegistering, defaults: UserDefaults,
                preference: @escaping () -> PrivilegedHelperPreference) {
        self.registration = registration; self.defaults = defaults; self.readPreference = preference
        status = registration.status
        self.preference = preference()
        bannerDismissed = defaults.bool(forKey: Self.dismissedKey)
    }

    public static func system() -> AdminHelperController {
        let controller = AdminHelperController(registration: SystemPrivilegedHelperRegistration(), defaults: .standard,
                                               preference: { PrivilegedHelperPreference.read() })
        controller.watchForApproval()
        return controller
    }

    private var activeObserver: NSObjectProtocol?
    private var approvalTimer: Timer?

    /// macOS sends no event when an administrator allows the helper in Login Items, so the banner and Settings
    /// would keep saying "Almost on" until the next launch. Look again whenever Patched comes back to the front, and
    /// every few seconds while approval is pending (a status read is a cheap local call).
    @_spi(Testing) public func watchForApproval() {
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        updateApprovalTimer()
    }

    private func updateApprovalTimer() {
        let waiting = preference.wanted && status == .requiresApproval
        if waiting, approvalTimer == nil {
            approvalTimer = Timer.scheduledTimer(withTimeInterval: Self.approvalPollInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        } else if !waiting, let timer = approvalTimer {
            timer.invalidate(); approvalTimer = nil
        }
    }

    static let approvalPollInterval: TimeInterval = 3

    /// Never registers anything: for fixtures and test sessions.
    public static func unavailable() -> AdminHelperController {
        AdminHelperController(registration: UnavailableHelperRegistration(), defaults: UserDefaults(suiteName: "im.patched.unavailable-helper") ?? .standard,
                              preference: { PrivilegedHelperPreference(wanted: false, locked: false) })
    }

    /// In use: registered, approved and wanted.
    public var isActive: Bool { preference.wanted && status == .enabled }
    /// This copy of Patched can have a helper at all (the installed, Developer ID signed app).
    public var isAvailable: Bool { status != .unavailable }
    public var showsBanner: Bool { preference.wanted && status == .requiresApproval && !bannerDismissed }

    public var statusText: String {
        if let errorText { return errorText }
        if !preference.wanted { return String(localized: "Off. Apps owned by the system are listed, and you update them yourself.") }
        switch status {
        case .enabled: return String(localized: "On. Patched updates apps owned by the system without a password.")
        case .requiresApproval: return String(localized: "Almost on: allow Patched in System Settings > General > Login Items. You only do this once.")
        case .notRegistered: return String(localized: "Turning on…")
        case .unavailable: return String(localized: "Only available in the installed Patched app.")
        }
    }

    public func refresh() {
        let latest = registration.status
        if latest != status { status = latest }
        let latestPreference = readPreference()
        if latestPreference != preference { preference = latestPreference }
        if status == .enabled || status == .requiresApproval, errorText != nil, preference.wanted { errorText = nil }
        if activeObserver != nil { updateApprovalTimer() }
    }

    /// At launch and when Patched becomes active: register when wanted and not registered yet, unregister when not
    /// wanted. A helper the user switched off in Login Items stays registered and is never switched back on here.
    public func reconcile() {
        refresh()
        guard isAvailable else { return }
        if preference.wanted && status == .notRegistered {
            do { try registration.register(); errorText = nil }
            catch { errorText = String(localized: "Couldn't turn on the admin helper: \(error.localizedDescription)") }
            refresh()
            // macOS registers it and still throws ("Operation not permitted") while it waits for an administrator's
            // approval: that is the expected next step, not a failure.
            if status == .requiresApproval || status == .enabled { errorText = nil }
        } else if !preference.wanted && (status == .enabled || status == .requiresApproval) {
            Task { await self.unregister() }
        }
    }

    /// The Settings switch. The organisation's managed value wins and greys it out.
    public func setWanted(_ on: Bool) {
        guard !preference.locked else { return }
        defaults.set(on, forKey: PrivilegedHelperPreference.userKey)
        if on { defaults.removeObject(forKey: Self.dismissedKey); bannerDismissed = false }
        reconcile()
    }

    public func openLoginItems() { registration.openLoginItemsSettings() }

    public func dismissBanner() {
        defaults.set(true, forKey: Self.dismissedKey)
        bannerDismissed = true
    }

    private func unregister() async {
        do { try await registration.unregister(); errorText = nil }
        catch { errorText = String(localized: "Couldn't turn off the admin helper: \(error.localizedDescription)") }
        refresh()
    }
}

struct UnavailableHelperRegistration: PrivilegedHelperRegistering {
    var status: PrivilegedHelperStatus { .unavailable }
    func register() throws {}
    func unregister() async throws {}
    func openLoginItemsSettings() {}
}

/// The one-time "Turn On…" banner at the top of Updates while macOS waits for an administrator's approval.
public struct AdminHelperBanner: View {
    @ObservedObject var controller: AdminHelperController
    public init(controller: AdminHelperController) { self.controller = controller }

    public var body: some View {
        if controller.showsBanner {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.shield").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: AdminHelperController.bannerTitle).font(.headline)
                    Text(verbatim: AdminHelperController.bannerText).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(AdminHelperController.bannerDismiss) { controller.dismissBanner() }
                Button(AdminHelperController.bannerButton) { controller.openLoginItems() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.08)))
        }
    }
}

/// The switch and its status, on Settings > Updates.
struct AdminHelperSettingsSection: View {
    @ObservedObject var controller: AdminHelperController

    var body: some View {
        Section(header: Text("Apps owned by the system")) {
            Toggle(isOn: Binding(get: { controller.preference.wanted }, set: { controller.setWanted($0) })) {
                Text(verbatim: AdminHelperController.settingsLabel)
            }
            .disabled(controller.preference.locked || !controller.isAvailable)
            if controller.preference.locked {
                Text(verbatim: AutomaticUpdateSettings.lockedNote).font(.callout).foregroundStyle(.secondary)
            }
            Text(verbatim: controller.statusText).fixedSize(horizontal: false, vertical: true)
            if controller.preference.wanted && controller.status == .requiresApproval {
                Button("Open Login Items Settings") { controller.openLoginItems() }
            }
            Text(verbatim: AdminHelperController.settingsDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
