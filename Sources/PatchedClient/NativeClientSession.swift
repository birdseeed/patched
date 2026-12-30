import SwiftUI
import Combine
import UpdateInstaller
import PatchedShell
import UpdateSources

/// Retains display selection and controllers for the shared client session.
/// Construction and presentation do no work; Check and Update remain explicit actions.
@MainActor public final class NativeClientSession: ObservableObject {
    public let navigation: ShellNavigation
    public let firstRun: NativeFirstRunController
    public let appUpdates: AppUpdatesController
    /// The apps that can be installed: the organisation's catalogue, or Patched's own. It shares `appUpdates`' busy state. Nothing is read until `reload()`.
    public let selfService: SelfServiceController
    /// The History screen's runs, read from `appUpdates.history` when shown.
    public let history: HistoryController
    private var availableVisibility: AnyCancellable?
    /// Whether Patched's own catalogue is listed.
    public let installCatalogue: InstallCatalogueSettings
    /// The Homebrew switches, and the command-line packages listed while the second is on.
    public let homebrew: HomebrewSettings
    public let homebrewPackages: HomebrewPackagesController
    private var packagesVisibility: AnyCancellable?
    public let openAtLogin: OpenAtLoginController
    public let notificationStatus: NotificationStatusController
    /// The Install updates automatically setting, with any organisation override.
    public let automaticUpdates: AutomaticUpdateSettings
    /// "Remind me about macOS updates", off by default.
    public let macOSReminders: MacOSReminderSettings
    /// "Keep backups", default "Until the app's next update".
    public let backupRetention: BackupRetentionSettings
    /// "Wait before installing new versions", default 1 day.
    public let updateWait: AppUpdateWaitSettings
    let backgroundChecks: UpdateCheckScheduler?
    /// Enforced updates for open apps and their question window. nil for a fixture session.
    public let enforcedUpdates: EnforcedUpdates?
    private let enforcedUpdatesWindow: EnforcedUpdatePromptWindow?
    private var promptVisibility: AnyCancellable?
    let updateNotifier: SystemUpdateNotifier?
    /// The menu item and notification button for Update All; both end in `appUpdates.updateAll()`.
    public let updateAllEntry: UpdateAllEntryPoint
    /// Opens the Help & Support links and Notification Settings. The same opener the Updates screen uses for the App Store.
    @_spi(Testing) public let urlOpener: any ExternalURLOpening
    /// The once-per-version "You're running Patched X" line on the Updates screen. nil in test sessions.
    public let whatsNew: WhatsNewNotice?
    /// The privileged helper's switch and approval banner (opt-out; registered at launch).
    public let adminHelper: AdminHelperController
    /// Import from MacUpdater. nil in test sessions.
    public let macUpdaterImport: MacUpdaterImportController?

    public init() {
        let resolvedNavigation = ShellNavigation(destination: .updates)
        navigation = resolvedNavigation
        // Reads only the setup-completed flag, so a finished setup is not shown again.
        firstRun = NativeFirstRunController(navigation: resolvedNavigation)
        let live = AppUpdatesController.live()
        // Resolved and read on first use only; under the test tripwire it stays in memory.
        live.history = FileHistoryStore.standard()
        // Here and not in `live()`, which checks also run with the tripwire lifted: it writes to the real folder.
        live.statusReporter = StatusReporter.system(patchedVersion: Self.appVersion)
        appUpdates = live
        history = HistoryController(store: { [weak live] in live?.history })
        let catalogue = InstallCatalogueSettings.system()
        installCatalogue = catalogue
        selfService = SelfServiceController.live(updates: live, publicSettings: catalogue)
        homebrew = HomebrewSettings.system()
        homebrewPackages = HomebrewPackagesController(manager: HomebrewService.system)
        urlOpener = live.urlOpener
        macUpdaterImport = MacUpdaterImportController.system(updates: live)
        whatsNew = WhatsNewNotice.system(opener: live.urlOpener)
        // Construction touches nothing else real: the login item, notification centre and stored check time
        // are only used once `startBackgroundChecks` runs (from the app) or Settings is shown.
        openAtLogin = OpenAtLoginController.system()
        adminHelper = AdminHelperController.system()
        notificationStatus = NotificationStatusController.system()
        let notifier = SystemUpdateNotifier.shared
        updateNotifier = notifier
        let automatic = AutomaticUpdateSettings.system()
        automaticUpdates = automatic
        let reminders = MacOSReminderSettings.system()
        macOSReminders = reminders
        let retention = BackupRetentionSettings.system()
        backupRetention = retention
        live.backupRetention = retention
        let wait = AppUpdateWaitSettings.system()
        updateWait = wait
        live.updateWait = wait
        live.skippedVersions = SkippedVersions.system()
        // Nothing is observed until the schedule starts; the question window opens only when there is a question.
        let enforced = EnforcedUpdates.system(controller: live, settings: automatic, summaryNotifier: notifier)
        enforcedUpdates = enforced
        enforcedUpdatesWindow = EnforcedUpdatePromptWindow(enforced: enforced)
        backgroundChecks = UpdateCheckScheduler.system(controller: live, notifier: notifier, automatic: automatic,
                                                       macOSReminders: reminders, enforcement: enforced)
        updateAllEntry = UpdateAllEntryPoint(controller: live, summaryNotifier: notifier)
        bindAvailableVisibility()
        // The menu lists "Show the update question" only while a question is on screen.
        promptVisibility = enforced.$prompt.map { $0 != nil }.removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        offerSelfUpdatesAfterConfirmedSelfUpdate()
    }
    /// The Help menu's "Patched Release Notes": this version's notes, or the index when none can be built.
    public func openReleaseNotes() {
        _ = urlOpener.open(Self.appVersion.flatMap(PatchedReleaseNotes.url(for:)) ?? PatchedReleaseNotes.indexURL)
    }
    /// The Help menu's "User Guide and FAQ": the help page on patched.im.
    public func openHelpPage() { _ = urlOpener.open(PublicLinks.help) }
    /// The menu's "Show the update question": the panel forward, with keyboard focus. Answers nothing itself.
    public func showUpdateQuestion() { enforcedUpdatesWindow?.bringForwardAndFocus() }
    // Testing-only injection must retain the exact fixture owners. The nil
    // default suppresses setup to preserve every older fixture's paint contract.
    @_spi(Testing) public init(navigation: ShellNavigation, firstRun: NativeFirstRunController? = nil,
        appUpdates: AppUpdatesController? = nil, urlOpener: (any ExternalURLOpening)? = nil,
        notificationStatus: NotificationStatusController? = nil, selfService: SelfServiceController? = nil,
        automaticUpdates: AutomaticUpdateSettings? = nil, macOSReminders: MacOSReminderSettings? = nil,
        enforcedUpdates: EnforcedUpdates? = nil, backupRetention: BackupRetentionSettings? = nil,
        updateWait: AppUpdateWaitSettings? = nil, homebrew: HomebrewSettings? = nil,
        homebrewPackages: HomebrewPackagesController? = nil, installCatalogue: InstallCatalogueSettings? = nil) {
        let setup = firstRun ?? NativeFirstRunController(navigation: navigation, completion: MemorySetupCompletion(completed: true))
        precondition(setup.navigation === navigation, "Testing first-run owners must match the session")
        self.navigation = navigation
        self.firstRun = setup
        self.appUpdates = appUpdates ?? AppUpdatesController.inert()
        let updates = self.appUpdates
        self.history = HistoryController(store: { [weak updates] in updates?.history })
        self.installCatalogue = installCatalogue ?? InstallCatalogueSettings.inMemory(false)
        // Unless a fixture gives one, Self Service sees no catalogue and installs nothing.
        self.selfService = selfService ?? SelfServiceController(
            updates: self.appUpdates, catalogue: { .notManaged }, scan: { [] }, teamID: { _ in nil },
            installer: UnavailableSelfServiceInstaller())
        self.homebrew = homebrew ?? HomebrewSettings.inMemory()
        // Unless a fixture gives one, there is no Homebrew.
        self.homebrewPackages = homebrewPackages ?? HomebrewPackagesController(manager: HomebrewService(prefixes: []))
        // A given opener serves the support links, Notification Settings and the App Store; otherwise nothing is ever opened.
        let opener = urlOpener ?? InertURLOpener()
        if urlOpener != nil { self.appUpdates.urlOpener = opener }
        self.urlOpener = opener
        self.whatsNew = nil
        self.macUpdaterImport = nil
        self.openAtLogin = OpenAtLoginController(item: UnavailableLoginItem())
        self.adminHelper = AdminHelperController.unavailable()
        self.notificationStatus = notificationStatus ?? NotificationStatusController(reader: { $0(.unknown) })
        self.automaticUpdates = automaticUpdates ?? AutomaticUpdateSettings(store: MemoryAutomaticUpdateStore(), managed: ManagedPreferences(reader: NoManagedPreferences()))
        self.macOSReminders = macOSReminders ?? MacOSReminderSettings(store: MemoryMacOSReminderStore())
        self.backupRetention = backupRetention ?? BackupRetentionSettings(store: MemoryBackupRetentionStore())
        if let backupRetention { self.appUpdates.backupRetention = backupRetention }
        self.updateWait = updateWait ?? AppUpdateWaitSettings(store: MemoryAppUpdateWaitStore(), managed: ManagedPreferences(reader: NoManagedPreferences()))
        if let updateWait { self.appUpdates.updateWait = updateWait }
        self.backgroundChecks = nil
        self.enforcedUpdates = enforcedUpdates
        self.enforcedUpdatesWindow = nil
        self.updateNotifier = nil
        self.updateAllEntry = UpdateAllEntryPoint(controller: self.appUpdates, summaryNotifier: nil)
        bindAvailableVisibility()
        offerSelfUpdatesAfterConfirmedSelfUpdate()
    }
    /// A confirmed self-update marks the one-time "Patched can update itself next time" offer, which the reopened
    /// copy shows on the Updates screen (see `AutomaticUpdateSettings.showsSelfUpdateNote`).
    private func offerSelfUpdatesAfterConfirmedSelfUpdate() {
        appUpdates.onConfirmedSelfUpdateInstalled = { [weak automatic = automaticUpdates] in automatic?.markSelfUpdateNotePending() }
        // An automatic self-update leaves its version for the reopened copy, which announces it once.
        appUpdates.onAutomaticSelfUpdateInstalled = { [weak automatic = automaticUpdates] version in automatic?.noteSelfUpdateInstalled(version) }
    }
    /// Available is listed in the sidebar while a catalogue is managed on this Mac (valid or not), and as Catalogue while
    /// there is none and Patched's own is on. Homebrew is listed only while its setting is on.
    private func bindAvailableVisibility() {
        let navigation = navigation, controller = selfService
        let organisation = controller.isManaged || controller.catalogueProblem != nil
        navigation.setAvailableShown(organisation || installCatalogue.isOn, isCatalogue: !organisation)
        availableVisibility = Publishers.CombineLatest3(controller.$isManaged, controller.$catalogueProblem, installCatalogue.$isOn)
            .map { managed, problem, own in
                let organisation = managed || problem != nil
                return [organisation || own, !organisation]
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { navigation.setAvailableShown($0[0], isCatalogue: $0[1]) }
        navigation.setPackagesShown(homebrew.packages.isOn)
        packagesVisibility = homebrew.$packages.map(\.isOn).removeDuplicates().receive(on: DispatchQueue.main)
            .sink { navigation.setPackagesShown($0) }
    }
    /// Reads the catalogue and the installed apps again (no network). The window calls this when it opens.
    public func reloadSelfService() async { await selfService.reload() }
    /// What the Help & Support screen shows.
    public var supportContent: SupportContent { SupportContent.make() }
    /// A click on a Help & Support link. Returns whether it opened.
    @discardableResult public func openSupportLink(_ link: SupportContent.Link) -> Bool { urlOpener.open(link.url) }
    /// The Settings button. Returns whether System Settings opened.
    @discardableResult public func openNotificationSettings() -> Bool { urlOpener.open(NotificationStatusController.settingsURL) }
    static var appVersion: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
}

/// Composes existing read-only views over the session's stable owners.
public struct NativeClientRootView: View {
    @ObservedObject private var session: NativeClientSession
    @ObservedObject private var firstRun: NativeFirstRunController
    /// The stacked Help & Support links' shared width, which the donation button takes too. 0: not stacked.
    @State private var stackedLinksWidth: CGFloat = 0
    /// Beside the widest sidebar (280), this leaves the lists room for a row with every button.
    @_spi(Testing) public static let minimumWidth: CGFloat = 820

    public init(session: NativeClientSession) {
        self.session = session
        self.firstRun = session.firstRun
    }

    public var body: some View {
        Group {
            if firstRun.isPresented {
                NativeFirstRunView(controller: session.firstRun, automaticUpdates: session.automaticUpdates)
            } else {
                shell
            }
        }
        .frame(minWidth: Self.minimumWidth, minHeight: 520)
        .reloadsSelfServiceWhenShown(session)
    }

    private var shell: some View {
        OpensSettings { openSettings in
            ShellView(navigation: session.navigation, openSettings: openSettings, version: NativeClientSession.appVersion,
                destinationContent: { destination in AnyView(destinationView(destination)) })
        }
            .frame(minWidth: Self.minimumWidth, minHeight: 520)
    }

    @ViewBuilder private func destinationView(_ destination: ShellDestination) -> some View {
        switch destination {
        case .applications:
            AppsListView(controller: session.appUpdates, showUpdate: { session.showUpdate(id: $0) })
                .frame(minHeight: 440)
        case .updates:
            AppUpdatesView(controller: session.appUpdates, automaticUpdates: session.automaticUpdates, whatsNew: session.whatsNew,
                           adminHelper: session.adminHelper, macUpdaterImport: session.macUpdaterImport)
                .frame(minHeight: 440)
        case .available:
            AvailableView(controller: session.selfService)
                .frame(minHeight: 440)
        case .packages:
            HomebrewPackagesView(controller: session.homebrewPackages)
                .frame(minHeight: 440)
        case .history:
            HistoryView(history: session.history, updates: session.appUpdates)
                .frame(minHeight: 440)
        case .support:
            ScrollView { supportPanel }
        }
    }

    private var supportPanel: some View {
        let content = session.supportContent
        let version = NativeClientSession.appVersion
        return VStack(alignment: .leading, spacing: 18) {
            GroupBox(label: Text("About").font(.headline)) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        BrandMarkView(size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "Patched").font(.title2.weight(.semibold))
                            if let version { Text("Version \(version)").foregroundStyle(.secondary) }
                        }
                    }
                    Text(verbatim: content.about).font(.body).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            GroupBox(label: Text("Support Patched").font(.headline)) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Patched is free. Donations help pay for the Apple Developer membership that signs and notarises each release.")
                        .font(.body).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    // One prominent action per group: the donation. The other links are ordinary buttons in a row,
                    // with their descriptions as the tooltip and VoiceOver hint.
                    ForEach(content.links.filter { $0.url == PublicLinks.coffee }, id: \.url) { link in
                        Button(action: { session.openSupportLink(link) }) {
                            Label { Text(verbatim: link.title) } icon: { Image(systemName: "cup.and.saucer") }
                                .frame(maxWidth: stackedLinksWidth > 0 ? .infinity : nil, alignment: .leading)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        // Lined up with the links below when they stack; its own width beside a row of them.
                        .frame(width: stackedLinksWidth > 0 ? stackedLinksWidth : nil)
                    }
                    Divider().padding(.vertical, 4)
                    // In a row when they fit, otherwise stacked (longer translations, larger text).
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { secondaryLinks(stacked: false) }
                        // Stacked, each is as wide as the widest, so they read as one column.
                        VStack(alignment: .leading, spacing: 8) { secondaryLinks(stacked: true) }
                            .fixedSize(horizontal: true, vertical: false)
                            .background(GeometryReader { proxy in
                                Color.clear.preference(key: StackedLinksWidthKey.self, value: proxy.size.width)
                            })
                    }
                    .onPreferenceChange(StackedLinksWidthKey.self) { stackedLinksWidth = $0 }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            Text("Patched sends no messages, analytics or diagnostic reports.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
        .padding(22)
        .frame(maxWidth: 520, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// Help & Support's ordinary link buttons: everything but the donation.
    private func secondaryLinks(stacked: Bool) -> some View {
        ForEach(session.supportContent.links.filter { $0.url != PublicLinks.coffee }, id: \.url) { link in
            Button(action: { session.openSupportLink(link) }) {
                Label { Text(verbatim: link.title) } icon: { Image(systemName: Self.symbol(for: link)) }
                    .frame(maxWidth: stacked ? .infinity : nil, alignment: .leading)
            }
            .buttonStyle(.bordered).controlSize(.large)
            .help(Text(verbatim: link.detail))
            .accessibilityHint(Text(verbatim: link.detail))
        }
    }

    /// A symbol for each link button in Help & Support.
    private static func symbol(for link: SupportContent.Link) -> String {
        if link.url == PublicLinks.repository { return "chevron.left.forwardslash.chevron.right" }
        if link.url == PublicLinks.contact { return "envelope" }
        if link.url == PublicLinks.help { return "book" }
        return "exclamationmark.bubble"
    }
}

/// For a session built without a real catalogue: nothing can be installed.
private struct UnavailableSelfServiceInstaller: SelfServiceInstalling {
    func install(_ entry: SelfServiceEntry, progress: UpdateProgressHandler?) async throws -> FreshInstallReport {
        throw InstallRefusal.needsAdmin("Self Service is not set up in this session.")
    }
}

/// The width of Help & Support's links when stacked; nothing reports it while they sit in a row.
private struct StackedLinksWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
