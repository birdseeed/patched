import SwiftUI
import AppKit
import UserNotifications
import UpdateSources

/// What macOS currently allows for Patched's notifications.
public enum NotificationPermission: Equatable, Sendable { case unknown, notDetermined, denied, allowed }

/// Reads the notification permission only when Settings is shown or refreshed. It never asks for permission.
@MainActor public final class NotificationStatusController: ObservableObject {
    public typealias Reader = @MainActor (@escaping @MainActor (NotificationPermission) -> Void) -> Void
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
    @Published public private(set) var permission: NotificationPermission = .unknown
    private let reader: Reader
    public init(reader: @escaping Reader) { self.reader = reader }

    /// `UNUserNotificationCenter`, only from an installed .app bundle; otherwise always unknown.
    public static func system() -> NotificationStatusController {
        NotificationStatusController(reader: { deliver in
            guard runsFromAppBundle else { deliver(.unknown); return }
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                let permission: NotificationPermission
                switch settings.authorizationStatus {
                case .authorized, .provisional: permission = .allowed
                case .denied: permission = .denied
                case .notDetermined: permission = .notDetermined
                default: permission = .unknown
                }
                Task { @MainActor in deliver(permission) }
            }
        })
    }

    public func refresh() { reader { [weak self] in self?.permission = $0 } }

    public var statusText: String {
        switch permission {
        case .allowed: return String(localized: "Notifications are on. Patched tells you when updates are available.")
        case .denied: return String(localized: "Notifications are off, so Patched cannot tell you about updates. You can turn them on in System Settings.")
        case .notDetermined: return String(localized: "Patched asks for permission the first time it has an update to tell you about.")
        case .unknown: return String(localized: "Notification status is unavailable.")
        }
    }
}

/// The Settings window, laid out like System Settings: a sidebar of pages, each a grouped form. General (Open at
/// login, notifications, the version), Updates (how checking works, automatic updates) and macOS (macOS update
/// reminders). The window title follows the chosen page.
public struct SettingsView: View {
    /// The FAQ's automatic updates answer, which carries the detail these short lines leave out.
    static let updatesFAQURL = URL(string: "https://patched.im/faq#automatic-updates")!
    public static let scheduleText = String(localized: "Patched checks for updates when it opens and every 3 hours.")
    public static let automaticDetailText = String(localized: "Once a day, Patched installs updates it can make without admin rights. You can roll an update back while Patched has a backup, but not one that came as an installer package.")
    /// Under "Make open apps update".
    public static let openAppsDetailText = String(localized: "Open apps are skipped unless this is on. Then Patched asks you to quit them, updates them and reopens them. It never force quits.")
    /// Under "Make open apps update" while automatic updates are off, so the greyed out pickers say why.
    public static let openAppsNeedAutomaticText = String(localized: "Turn on Install updates automatically to use these settings. They only apply when Patched updates apps automatically.")
    @ObservedObject private var automaticUpdates: AutomaticUpdateSettings
    @Environment(\.openURL) private var openURL
    @ObservedObject private var openAtLogin: OpenAtLoginController
    @ObservedObject private var notifications: NotificationStatusController
    @ObservedObject private var macOSReminders: MacOSReminderSettings
    @ObservedObject private var backupRetention: BackupRetentionSettings
    @ObservedObject private var updateWait: AppUpdateWaitSettings
    /// The controller that measures and deletes backups. nil hides the Backups section.
    private let backups: AppUpdatesController?
    private let openNotificationSettings: () -> Void
    private let version: String?
    /// "Uninstall Patched…": asks in an alert, then removes Patched's files and the app. Nil hides the section.
    private let startUninstall: (() -> Void)?
    /// The admin helper's switch. Nil hides the section.
    private let adminHelper: AdminHelperController?
    /// The translation switch. Nil hides the section, as does a Mac with no Chinese among its languages.
    private let language: InterfaceLanguageSettings?
    /// Import from MacUpdater. Nil hides the section, as does a Mac where MacUpdater was never used.
    private let macUpdaterImport: MacUpdaterImportController?
    /// The Homebrew switches. Nil hides the section.
    private let homebrew: HomebrewSettings?
    /// The app catalogue's switch, and whether an organisation's list replaces it. Nil hides the section.
    private let catalogue: InstallCatalogueSettings?
    private let organisationList: Bool

    public init(openAtLogin: OpenAtLoginController, notifications: NotificationStatusController,
                automaticUpdates: AutomaticUpdateSettings,
                macOSReminders: MacOSReminderSettings = MacOSReminderSettings(store: MemoryMacOSReminderStore()),
                backupRetention: BackupRetentionSettings = BackupRetentionSettings(store: MemoryBackupRetentionStore()),
                updateWait: AppUpdateWaitSettings = AppUpdateWaitSettings(store: MemoryAppUpdateWaitStore(),
                                                                          managed: ManagedPreferences(reader: NoManagedPreferences())),
                backups: AppUpdatesController? = nil,
                version: String?, openNotificationSettings: @escaping () -> Void,
                startUninstall: (() -> Void)? = nil, adminHelper: AdminHelperController? = nil,
                language: InterfaceLanguageSettings? = nil, homebrew: HomebrewSettings? = nil,
                catalogue: InstallCatalogueSettings? = nil, organisationList: Bool = false,
                macUpdaterImport: MacUpdaterImportController? = nil) {
        self.macUpdaterImport = macUpdaterImport
        self.homebrew = homebrew
        self.catalogue = catalogue
        self.organisationList = organisationList
        self.language = language
        self.adminHelper = adminHelper
        self.automaticUpdates = automaticUpdates
        self.backupRetention = backupRetention
        self.updateWait = updateWait
        self.backups = backups
        self.macOSReminders = macOSReminders
        self.openAtLogin = openAtLogin
        self.notifications = notifications
        self.version = version
        self.openNotificationSettings = openNotificationSettings
        self.startUninstall = startUninstall
    }

    /// The pages in the sidebar, in order. General is first, so the window opens on it.
    @_spi(Testing) public enum Pane: Hashable, CaseIterable, Sendable {
        case general, updates, macOS
        /// Shown in the sidebar and, for the chosen page, as the window title, as System Settings does.
        public var title: String {
            switch self {
            case .general: return String(localized: "General")
            case .updates: return String(localized: "Updates")
            case .macOS: return String(localized: "macOS")
            }
        }
        var symbol: String {
            switch self { case .general: return "gearshape.fill"; case .updates: return "arrow.triangle.2.circlepath"; case .macOS: return "desktopcomputer" }
        }
        var tint: Color {
            switch self { case .general: return .gray; case .updates: return .blue; case .macOS: return .indigo }
        }
    }
    @State private var pane: Pane = .general

    public var body: some View {
        // Laid out like System Settings: a sidebar of pages with coloured icons, and the chosen page beside it,
        // so no page outgrows a small laptop screen.
        HStack(spacing: 0) {
            List(selection: Binding(get: { pane }, set: { if let new = $0 { pane = new } })) {
                ForEach(Pane.allCases, id: \.self) { item in
                    Label {
                        Text(verbatim: item.title)
                    } icon: {
                        Image(systemName: item.symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(item.tint.gradient))
                    }
                    .tag(item)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 180)
            Divider()
            Group {
                switch pane {
                case .general: general
                case .updates: updates
                case .macOS: macOS
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(SettingsWindowTitle(title: pane.title))
        .onAppear {
            openAtLogin.refresh(); notifications.refresh(); automaticUpdates.refresh(); macOSReminders.refresh(); backupRetention.refresh()
            updateWait.refresh(); adminHelper?.refresh(); homebrew?.refresh(); catalogue?.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            openAtLogin.refresh(); notifications.refresh(); automaticUpdates.refresh(); updateWait.refresh(); adminHelper?.refresh(); homebrew?.refresh()
            catalogue?.refresh()
        }
    }

    /// Open at login, notifications, the version and Uninstall.
    private var general: some View {
        Form {
            Section(header: Text("Open at login")) {
                OpenAtLoginView(controller: openAtLogin)
            }
            Section(header: Text("Notifications")) {
                Text(verbatim: notifications.statusText).fixedSize(horizontal: false, vertical: true)
                Button(action: openNotificationSettings) { Text("Open Notification Settings") }
            }
            if let catalogue { InstallCatalogueSettingsSection(settings: catalogue, organisationList: organisationList) }
            if let language, language.isOffered { InterfaceLanguageSection(settings: language) }
            if let macUpdaterImport, let backups { MacUpdaterSettingsSection(importer: macUpdaterImport, updates: backups) }
            if version != nil || startUninstall != nil {
                Section {
                    if let version {
                        LabeledContent { Text(verbatim: version).textSelection(.enabled) } label: { Text("Version") }
                    }
                    if let startUninstall {
                        // Lives here rather than the menu bar menu, away from everyday commands.
                        Button(action: startUninstall) { Text("Uninstall Patched…") }
                            .disabled(!runsFromAppBundle)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Directly under a setting that the organisation manages, so it is clear which one is locked.
    @ViewBuilder private func lockedNote(_ locked: Bool) -> some View {
        if locked { Text(verbatim: AutomaticUpdateSettings.lockedNote).font(.callout).foregroundStyle(.secondary) }
    }

    /// How checking works and automatic updates.
    private var updates: some View {
        Form {
            Section(header: Text("Checking for updates")) {
                Text(verbatim: Self.scheduleText).fixedSize(horizontal: false, vertical: true)
            }
            Section(header: Text("Automatic updates")) {
                Toggle(isOn: Binding(get: { automaticUpdates.isEnabled }, set: { automaticUpdates.setEnabled($0) })) {
                    Text("Install updates automatically")
                }
                .disabled(automaticUpdates.enabledLocked)
                lockedNote(automaticUpdates.enabledLocked)
                // Independent of the switch above: it can be on while app updates are not automatic.
                Toggle(isOn: Binding(get: { automaticUpdates.selfUpdatesEnabled }, set: { automaticUpdates.setSelfUpdatesEnabled($0) })) {
                    Text("Also update Patched itself")
                }
                .disabled(!automaticUpdates.canChangeSelfUpdates)
                lockedNote(automaticUpdates.selfUpdatesLocked && !automaticUpdates.organisationInstall)
                DatePicker(selection: timeBinding, displayedComponents: .hourAndMinute) { Text("Time") }
                    .disabled(automaticUpdates.timeLocked || !(automaticUpdates.isEnabled || automaticUpdates.selfUpdatesEnabled))
                lockedNote(automaticUpdates.timeLocked)
                if automaticUpdates.managedValueIgnored {
                    Text(verbatim: AutomaticUpdateSettings.invalidNote).foregroundStyle(.secondary)
                }
                Text(verbatim: Self.automaticDetailText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: automaticUpdates.organisationInstall ? AutomaticUpdateSettings.organisationInstallText
                        : AutomaticUpdateSettings.selfUpdatesDetailText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section(header: Text("New versions")) {
                Picker(selection: Binding(get: { updateWait.days }, set: { value in
                    updateWait.setDays(value)
                    // The Updates screen and Update All follow the new choice at once, not only at the next check.
                    backups?.refreshUpdateWaits()
                })) {
                    ForEach(Self.choices(AppUpdateWaitRule.choices, including: updateWait.days), id: \.self) { value in
                        Text(verbatim: AppUpdateWaitRule.title(value)).tag(value)
                    }
                } label: { Text("Wait before installing new versions") }
                .disabled(updateWait.locked)
                lockedNote(updateWait.locked)
                if updateWait.managedValueIgnored {
                    Text(verbatim: AppUpdateWaitSettings.invalidNote).foregroundStyle(.secondary)
                }
                Text(verbatim: AppUpdateWaitSettings.detailText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section(header: Text("Open apps")) {
                // Only while automatic updates are on; off by default.
                Picker(selection: Binding(get: { automaticUpdates.openAppDeferrals }, set: { automaticUpdates.setOpenAppDeferrals($0) })) {
                    ForEach(Self.choices(OpenAppEnforcement.deferralChoices, including: automaticUpdates.openAppDeferrals), id: \.self) { value in
                        Text(verbatim: OpenAppEnforcement.deferralTitle(value)).tag(value)
                    }
                } label: { Text("Make open apps update") }
                .disabled(!automaticUpdates.canChangeOpenAppDeferrals)
                lockedNote(automaticUpdates.openAppDeferralsLocked)
                // A disabled picker gives no reason by itself; say why when it is automatic updates being off.
                if !automaticUpdates.isEnabled && !automaticUpdates.openAppDeferralsLocked {
                    Text(verbatim: Self.openAppsNeedAutomaticText).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Picker(selection: Binding(get: { automaticUpdates.openAppCountdownMinutes },
                                          set: { automaticUpdates.setOpenAppCountdownMinutes($0) })) {
                    ForEach(Self.choices(OpenAppEnforcement.countdownChoices, including: automaticUpdates.openAppCountdownMinutes), id: \.self) { value in
                        Text(verbatim: OpenAppEnforcement.countdownTitle(value)).tag(value)
                    }
                } label: { Text("Countdown before quitting") }
                .disabled(!automaticUpdates.canChangeOpenAppCountdown)
                lockedNote(automaticUpdates.openAppCountdownLocked)
                if automaticUpdates.openAppValueIgnored {
                    Text(verbatim: AutomaticUpdateSettings.openAppInvalidNote).foregroundStyle(.secondary)
                }
                Text(verbatim: Self.openAppsDetailText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let adminHelper { AdminHelperSettingsSection(controller: adminHelper) }
            if let backups { OrganisationSettingsSection(controller: backups) }
            if let homebrew { HomebrewSettingsSection(settings: homebrew) }
            if let backups { BackupsSettingsSection(controller: backups, retention: backupRetention) }
            // The full rules (what is skipped, timing, the 24-hour wait for Patched itself) live in the FAQ.
            Section {
                LabeledContent {
                    Button("Learn More…") { openURL(Self.updatesFAQURL) }
                } label: { Text("How automatic updates work") }
            }
        }
        .formStyle(.grouped)
    }

    /// Reminders about macOS updates, which Patched never installs itself.
    private var macOS: some View {
        Form {
            Section(header: Text("macOS updates")) {
                Picker(selection: Binding(get: { macOSReminders.reminderDays ?? 0 },
                                          set: { macOSReminders.setReminderDays($0 == 0 ? nil : $0) })) {
                    Text(verbatim: MacOSReminderSettings.choiceTitle(nil)).tag(0)
                    ForEach(MacOSReminderSettings.choices, id: \.self) { days in
                        Text(verbatim: MacOSReminderSettings.choiceTitle(days)).tag(days)
                    }
                } label: { Text("Remind me about macOS updates") }
                Text(verbatim: MacOSReminderSettings.detailText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    /// A picker's choices, with a value set by an organisation added in order when it is not one of them.
    static func choices(_ base: [Int], including value: Int) -> [Int] {
        base.contains(value) ? base : (base + [value]).sorted()
    }

    /// The picker works in dates; the setting is an hour and minute.
    private var timeBinding: Binding<Date> {
        Binding(get: {
            let time = automaticUpdates.time
            return Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: Date()) ?? Date()
        }, set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            if let time = TimeOfDay(hour: parts.hour ?? 2, minute: parts.minute ?? 0) { automaticUpdates.setTime(time) }
        })
    }
}

/// Settings › Updates › Backups: what the kept backups use, how long to keep them, and a way to clear or look at them.
/// The size is measured off the main actor when the page appears (the publisher below delivers the current value at once) and again whenever an operation (a delete, an
/// update) ends.
struct BackupsSettingsSection: View {
    @ObservedObject var controller: AppUpdatesController
    @ObservedObject var retention: BackupRetentionSettings
    @State private var confirmingDelete = false

    private var deleteDisabledByActivity: Bool { controller.isWorking || controller.phase != .idle }

    /// Names the size when it is known, and says plainly that the delete cannot be undone.
    private var deleteMessage: Text {
        let consequence = String(localized: "You won't be able to roll back the apps Patched has updated, and this can't be undone.")
        guard let usage = controller.backupUsage, !usage.isEmpty else { return Text(verbatim: consequence) }
        let size = usage.sizeText
        return Text(verbatim: String(localized: "This frees \(size).") + " " + consequence)
    }

    var body: some View {
        let usage = controller.backupUsage
        Section(header: Text("Backups")) {
            LabeledContent { Text(verbatim: usage?.valueText ?? String(localized: "Measuring…")) } label: { Text("Space used") }
            Picker(selection: Binding(get: { retention.retention }, set: { value in
                retention.setRetention(value)
                // A shorter choice applies at once, not only at the next check.
                Task { await controller.applyBackupRetention(); await controller.refreshBackupUsage() }
            })) {
                ForEach(BackupRetention.allCases, id: \.self) { choice in Text(verbatim: choice.title).tag(choice) }
            } label: { Text("Keep backups") }
            HStack {
                Button { confirmingDelete = true } label: { Text("Delete Backups…") }
                    .disabled(deleteDisabledByActivity || usage?.isEmpty != false)
                    // A disabled button gives no reason by itself; say why when it is the activity that blocks it.
                    .help(deleteDisabledByActivity
                          ? String(localized: "Available when Patched isn't updating or checking.")
                          : String(localized: "Deletes every backup Patched keeps."))
                Button { controller.showBackupsInFinder() } label: { Text("Show in Finder") }
                    .disabled(usage?.isEmpty != false)
            }
            if let note = controller.backupCleanupNote {
                Text(verbatim: note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: BackupRetentionSettings.detailText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        // Measured once when the section appears, and again each time an operation ends. Not `onReceive` on
        // `$isWorking`: a publisher built in `body` is subscribed afresh on every update and replays `false`, so each
        // measurement re-rendered the section and started the next one (a full walk of the backups folder, nonstop).
        .task { await controller.refreshBackupUsage() }
        .onChange(of: controller.isWorking) { working in
            if !working { Task { await controller.refreshBackupUsage() } }
        }
        .alert(Text("Delete all backups?"), isPresented: $confirmingDelete) {
            Button(role: .destructive) { controller.deleteAllBackups() } label: { Text("Delete Backups") }
            Button(role: .cancel) {} label: { Text("Cancel") }
        } message: {
            deleteMessage
        }
    }
}

/// The Settings scene's content over the shared session. Showing it reads the login-item and notification
/// status only; it starts no check.
public struct NativeClientSettingsView: View {
    @ObservedObject private var session: NativeClientSession
    @StateObject private var language = InterfaceLanguageSettings.system()
    public init(session: NativeClientSession) { self.session = session }

    public var body: some View {
        SettingsView(openAtLogin: session.openAtLogin, notifications: session.notificationStatus,
                     automaticUpdates: session.automaticUpdates, macOSReminders: session.macOSReminders,
                     backupRetention: session.backupRetention, updateWait: session.updateWait, backups: session.appUpdates,
                     version: NativeClientSession.appVersion, openNotificationSettings: { session.openNotificationSettings() },
                     startUninstall: { Task { await UninstallFlow.system().run() } }, adminHelper: session.adminHelper, language: language,
                     homebrew: session.homebrew, catalogue: session.installCatalogue, organisationList: session.selfService.isManaged,
                     macUpdaterImport: session.macUpdaterImport)
            .frame(width: 640, height: 600)
    }
}

/// Sets the hosting window's title, as System Settings titles its window after the chosen page. SwiftUI's
/// navigationTitle does not reach a Settings scene's window on every supported macOS, so this sets it directly.
private struct SettingsWindowTitle: NSViewRepresentable {
    let title: String
    func makeNSView(context: Context) -> SettingsWindowTitleView { SettingsWindowTitleView(title: title) }
    func updateNSView(_ nsView: SettingsWindowTitleView, context: Context) { nsView.title = title }
}

private final class SettingsWindowTitleView: NSView {
    var title: String { didSet { window?.title = title } }
    init(title: String) { self.title = title; super.init(frame: .zero) }
    required init?(coder: NSCoder) { return nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.title = title
    }
}
