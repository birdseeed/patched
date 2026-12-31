import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PatchedShell

private typealias AppsListState<Value> = State<Value>

/// Reveals an installed app in Finder.
@MainActor @_spi(Testing) public protocol FileRevealing: AnyObject {
    func reveal(path: String)
}

@MainActor final class WorkspaceFileRevealer: FileRevealing {
    func reveal(path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
}

/// The segmented filter above the list.
@_spi(Testing) public enum AppsListFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All", updates = "Updates", upToDate = "Up to date", noSource = "No source", hidden = "Hidden"
    public var id: String { rawValue }
    /// The segment's localisable title.
    var title: LocalizedStringKey {
        switch self {
        case .all: return "All"
        case .updates: return "Updates"
        case .upToDate: return "Up to date"
        case .noSource: return "No source"
        case .hidden: return "Hidden"
        }
    }

    func matches(_ row: AppUpdateRow) -> Bool {
        // Hidden (ignored) apps appear only under Hidden.
        if self == .hidden { return row.isIgnored }
        if row.isIgnored { return false }
        switch self {
        case .all, .hidden: return true   // .hidden returned above
        case .updates: return row.hasUpdateToShow
        case .upToDate: return row.status == .upToDate
        case .noSource: return row.status == .noSource
        }
    }
}

extension AppUpdateRow {
    /// A background-only helper with nothing to offer: kept out of the Updates and Applications lists and counts.
    var isHiddenBackgroundHelper: Bool { isBackgroundOnly && !hasUpdateToShow && !isSkipped }

    /// An update exists, whoever installs it (Patched, the App Store, or nobody yet), or while the organisation holds it.
    var hasUpdateToShow: Bool {
        switch status {
        case .updateAvailable, .notInstallable, .packageUnsupported, .appStoreUpdate, .held: return true
        default: return false
        }
    }

    /// Where the Updates screen lists this row: installable updates, then other updates (App Store, manual),
    /// then everything else.
    var updatesRank: Int {
        if hasUpdate { return 0 }
        return hasUpdateToShow ? 1 : 2
    }

    /// An App Store copy whose newest version is looked up elsewhere, because the curated catalogue names a source
    /// for the app (Microsoft's apps, for one). The App Store still updates the copy, so that is what the list says.
    var isAppStoreCopyCheckedElsewhere: Bool {
        guard let outcome, outcome.app.isAppStore, let source = outcome.source else { return false }
        return !source.isAppStore
    }

    /// The badge text, or nil when the app has no source. "?" marks a low-confidence match.
    @_spi(Testing) public var sourceBadge: String? {
        if isAppStoreCopyCheckedElsewhere { return String(localized: "App Store") }
        let unconfirmed = source.hasSuffix("?")
        let kind = unconfirmed ? String(source.dropLast()) : source
        let name: String
        switch kind {
        case "sparkle": name = "Sparkle"
        case "electron": name = "Electron"
        case "homebrew": name = "Homebrew"
        case "github": name = "GitHub"
        case "App Store", "appstore": return String(localized: "App Store")
        default: return nil
        }
        return unconfirmed ? String(localized: "\(name) (unconfirmed)") : name
    }

    /// The cask this app was installed with, from Homebrew's own record.
    public var homebrewToken: String? { outcome?.homebrewToken }

    /// What the list says instead of the status while something is happening to the app.
    @_spi(Testing) public var listActivity: String? {
        switch activity {
        case .idle: return nil
        case .checking: return String(localized: "Checking…")
        case .updating: return String(localized: "Updating…")
        case .rollingBack: return String(localized: "Rolling back…")
        case .moving: return String(localized: "Moving…")
        case .uninstalling: return String(localized: "Uninstalling…")
        }
    }

    /// The status on the right of the list: short, with the target version for an update.
    @_spi(Testing) public var listStatus: String {
        if hasUpdateToShow, !isHeld, let latest = latestVersion { return String(localized: "Update to \(latest)") }
        if isSkipped, let latest = latestVersion { return String(localized: "Skipping \(latest)") }
        return statusText      // Patched's own row reads "Update to X" through this when a release was announced
    }
}

/// What the list shows for a search and a segment. Pure, so it can be checked without a view.
@_spi(Testing) public enum AppsListModel {
    /// The segments on offer: Hidden only while at least one app is hidden.
    public static func availableFilters(_ rows: [AppUpdateRow]) -> [AppsListFilter] {
        let anyHidden = rows.contains { $0.isIgnored }
        return AppsListFilter.allCases.filter { $0 != .hidden || anyHidden }
    }
    /// The chosen segment, or All when it is no longer on offer (the last hidden app was unhidden).
    public static func effectiveFilter(_ chosen: AppsListFilter, rows: [AppUpdateRow]) -> AppsListFilter {
        availableFilters(rows).contains(chosen) ? chosen : .all
    }
    /// How many apps the header counts: hidden apps only on the Hidden segment.
    public static func countedRows(_ rows: [AppUpdateRow], filter: AppsListFilter) -> Int {
        rows.filter { filter == .hidden ? $0.isIgnored : !$0.isIgnored }.count
    }
    public static func visibleRows(_ rows: [AppUpdateRow], query: String, filter: AppsListFilter) -> [AppUpdateRow] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows
            .filter { filter.matches($0) }
            .filter { needle.isEmpty || $0.name.localizedCaseInsensitiveContains(needle)
                || ($0.bundleID?.localizedCaseInsensitiveContains(needle) ?? false) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Whether a path is safe to reveal: a real directory named `*.app`, not a symlink, with no symlinked parent.
@_spi(Testing) public enum AppRevealCheck {
    public static func isRevealable(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.hasSuffix(".app") else { return false }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path
    }
}

/// The two row actions. Neither installs, quits or opens an app.
@MainActor @_spi(Testing) public struct AppsListActions {
    let revealer: FileRevealing
    let showUpdate: (String) -> Void
    let currentRows: @MainActor () -> [AppUpdateRow]
    public init(revealer: FileRevealing, showUpdate: @escaping (String) -> Void,
                currentRows: @escaping @MainActor () -> [AppUpdateRow]) {
        self.revealer = revealer; self.showUpdate = showUpdate; self.currentRows = currentRows
    }
    /// Reveals only a row that is still listed and whose path is still a real app folder. False otherwise.
    @discardableResult public func showInFinder(_ row: AppUpdateRow) -> Bool {
        guard currentRows().contains(where: { $0.id == row.id }), AppRevealCheck.isRevealable(row.path) else { return false }
        revealer.reveal(path: row.path)
        return true
    }
    public func showInUpdates(_ row: AppUpdateRow) { if row.hasUpdateToShow { showUpdate(row.id) } }
}

/// The Applications screen: every installed app from the Updates controller's last check. Changing one (Move…, Uninstall…)
/// always asks first, through the controller.
public struct AppsListView: View {
    @ObservedObject private var controller: AppUpdatesController
    private let actions: AppsListActions
    @AppsListState private var query = ""
    @AppsListState private var filter = AppsListFilter.all
    /// Only the apps that can move from the App Store, after Show Them in the note above the list.
    @AppsListState private var onlyMovable = false
    @AppsListState private var revealNotice: String?
    @AppsListState private var exportNotice: String?

    public init(controller: AppUpdatesController, showUpdate: @escaping (String) -> Void) {
        self.controller = controller
        self.actions = AppsListActions(revealer: WorkspaceFileRevealer(), showUpdate: showUpdate, currentRows: { controller.rows })
    }

    @_spi(Testing) public init(controller: AppUpdatesController, revealer: FileRevealing, showUpdate: @escaping (String) -> Void) {
        self.controller = controller
        self.actions = AppsListActions(revealer: revealer, showUpdate: showUpdate, currentRows: { controller.rows })
    }

    private var activeFilter: AppsListFilter { AppsListModel.effectiveFilter(filter, rows: controller.applicationsRows) }
    private var visible: [AppUpdateRow] {
        AppsListModel.visibleRows(onlyMovable ? controller.movableAppStoreRows : controller.applicationsRows, query: query, filter: activeFilter)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let error = controller.catalogueError {
                CatalogueErrorBanner(message: error, retryEnabled: !controller.isWorking && controller.phase == .idle) {
                    Task { await controller.refreshInstallerState() }
                }
            }
            if let failure = controller.ignoreEditFailure {
                IgnoreEditFailureBanner(message: failure) { controller.dismissIgnoreEditFailure() }
            }
            if let notice = revealNotice {
                Text(verbatim: notice).font(.callout).foregroundStyle(.secondary)
            }
            if let report = controller.reportNotice {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: report).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Dismiss") { controller.dismissReportNotice() }.buttonStyle(.link).font(.callout)
                }
            }
            if onlyMovable || controller.showsAppStoreMoveNote {
                AppStoreMoveNote(count: controller.movableAppStoreRows.count, showing: onlyMovable, show: {
                    query = ""; filter = .all; onlyMovable = true
                    controller.finishAppStoreMoveNote()
                }, dismiss: {
                    onlyMovable = false
                    controller.finishAppStoreMoveNote()
                })
            }
            controls
            if let exportNotice { Text(verbatim: exportNotice).font(.callout).foregroundStyle(.secondary) }
            Divider()
            if visible.isEmpty { emptyState } else { list }
        }
        .padding(MarginScrollView<EmptyView>.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: Binding(get: { controller.sourceSheet }, set: { if $0 == nil { controller.cancelSourceEdit() } })) { _ in
            UpdateSourceSheetView(controller: controller)
        }
        // When the Hidden segment goes away (the last hidden app was unhidden), forget it, so hiding another app
        // later does not jump back to Hidden unasked.
        .onChange(of: AppsListModel.availableFilters(controller.applicationsRows)) { offered in
            if !offered.contains(filter) { filter = .all }
        }
        // Nothing left to move: back to every app.
        .onChange(of: controller.movableAppStoreRows.isEmpty) { none in if none { onlyMovable = false } }
        .appStoreMoveSheet(controller)
        .uninstallAlert(controller)
    }

    /// Laid out like the Updates screen's header: the summary first, then Cancel while checking, then the same
    /// prominent check button with the same titles, width and right-hand edge, all on the summary's first baseline.
    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: subtitle).font(.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if controller.phase == .checking {
                ProgressView().controlSize(.small)
                Button(action: { controller.cancelCheck() }) { Text("Cancel") }.borderedButton(prominent: false)
            }
            // Sized to the same column as on Updates, and at the same trailing edge, so the button sits in exactly the
            // same place on both screens.
            Button(action: { controller.check() }) {
                ColumnButtonLabel(Text(Self.checkButtonTitle(controller)), column: UpdatesButtonColumn.trailing)
            }
                .borderedButton(prominent: true)
                .disabled(!Self.checkNowEnabled(controller))
        }
    }

    /// On one line where everything fits; in a narrow window the segments go underneath, so nothing is squeezed.
    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { searchField; filterPicker; Spacer(minLength: 0); exportControls }
                .listControlsRow()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) { searchField; Spacer(minLength: 0); exportControls }
                    .listControlsRow()
                filterPicker
            }
        }
    }

    private var searchField: some View {
        TextField("Search by name or bundle ID", text: $query).textFieldStyle(.roundedBorder)
            .frame(minWidth: 180, idealWidth: 180, maxWidth: 260)
    }

    private var filterPicker: some View {
        Picker("Show", selection: Binding(get: { activeFilter }, set: { filter = $0 })) {
            ForEach(AppsListModel.availableFilters(controller.applicationsRows)) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }

    private var exportControls: some View {
        // The same column width as the check button above it, so both edges of the two line up.
        Button(action: export) { ColumnButtonLabel(Text("Export CSV…"), column: UpdatesButtonColumn.trailing) }
            .borderedButton(prominent: false)
            .disabled(!Self.exportEnabled(controller))
            .help(Text("Saves every app Patched found, with available updates marked, as a CSV file where you choose"))
    }

    /// The same titles as the Updates screen's check button.
    private static func checkButtonTitle(_ controller: AppUpdatesController) -> LocalizedStringKey {
        controller.phase == .checking ? "Checking…" : (controller.hasChecked ? "Check Again" : "Check for Updates")
    }

    @_spi(Testing) public static func checkNowEnabled(_ controller: AppUpdatesController) -> Bool {
        controller.canCheck && controller.phase == .idle && !controller.isWorking
    }

    /// Export needs a finished check: every app, whatever the search and segment.
    @_spi(Testing) public static func exportEnabled(_ controller: AppUpdatesController) -> Bool {
        controller.hasChecked && controller.phase != .checking && AppsListCSV.count(controller.rows) > 0
    }

    /// Runs only from the Export CSV… button: builds the CSV from every row, asks where to save it, and writes it there.
    private func export() {
        let rows = controller.rows
        let count = AppsListCSV.count(rows)
        // A byte order mark, so spreadsheet apps read non-ASCII app names as UTF-8.
        let data = Data(("\u{FEFF}" + AppsListCSV.text(rows)).utf8)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = AppsListCSV.fileName()
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
                exportNotice = count == 1 ? String(localized: "Exported 1 app") : String(localized: "Exported \(count) apps")
            } catch {
                exportNotice = String(localized: "Couldn't save the file: \(error.localizedDescription)")
            }
        }
    }

    private var subtitle: String {
        if controller.phase == .checking { return String(localized: "Checking…") }
        guard controller.hasChecked else { return String(localized: "Not checked yet") }
        let count = AppsListModel.countedRows(onlyMovable ? controller.movableAppStoreRows : controller.applicationsRows, filter: activeFilter)
        let noun = count == 1 ? String(localized: "1 app") : String(localized: "\(count) apps")
        guard let at = controller.lastCheckedAt else { return noun }
        return String(localized: "\(noun) · checked \(at.formatted(date: .omitted, time: .shortened))")
    }

    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 6) {
            Text(emptyTitle).font(.headline)
            Text(emptyDetail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 40)
    }

    private var emptyTitle: LocalizedStringKey {
        if controller.applicationsRows.isEmpty { return controller.hasChecked ? "No applications found" : "No apps to show yet" }
        return "No matching apps"
    }

    private var emptyDetail: LocalizedStringKey {
        if controller.applicationsRows.isEmpty {
            return controller.phase == .checking ? "Patched is looking through your applications."
                : (controller.hasChecked ? "Nothing was found in the application folders." : "Choose Check for Updates to list your applications.")
        }
        return "Try a different search or filter."
    }

    private func reveal(_ row: AppUpdateRow) {
        revealNotice = actions.showInFinder(row) ? nil : String(localized: "Couldn't find \(row.name). Check again.")
    }

    private var list: some View {
        MarginScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(visible) { row in
                    AppsListRowView(row: row, controller: controller, actions: actions, reveal: reveal)
                    Divider()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AppsListRowView: View {
    let row: AppUpdateRow
    @ObservedObject var controller: AppUpdatesController
    let actions: AppsListActions
    let reveal: (AppUpdateRow) -> Void

    private var versionLine: some View {
        HStack(spacing: 8) {
            Text(verbatim: row.installedVersion).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            if let badge = row.sourceBadge {
                Self.badge(Text(verbatim: badge)).accessibilityLabel(Text("Source \(badge)"))
            }
        }
    }

    private var homebrewBadge: some View {
        Self.badge(Text("Installed with Homebrew")).help(Text(verbatim: row.homebrewToken ?? ""))
    }

    private static func badge(_ text: Text) -> some View {
        text.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            AppIconView(path: row.path, fallback: row.icon, provider: controller.iconProvider, size: 32, revision: row.installedVersion)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.name).font(.headline).lineLimit(1).truncationMode(.tail)
                if row.homebrewToken == nil {
                    versionLine
                } else {
                    // Side by side where both fit in full; in a narrow window the second badge goes underneath.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { versionLine; homebrewBadge }
                        VStack(alignment: .leading, spacing: 3) { versionLine; homebrewBadge }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let doing = row.listActivity {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text(verbatim: doing).font(.callout).foregroundStyle(.secondary) }
                    .accessibilityElement(children: .combine)
            } else {
                Text(verbatim: row.listStatus).font(.callout)
                    .foregroundStyle((row.hasUpdateToShow && !row.isHeld) || row.selfUpdateVersion != nil ? BrandAccent.color : Color.secondary)
                    // Two lines, so that a reason such as "Can't tell if this is the regular or ESR version" is readable in full.
                    .lineLimit(2).truncationMode(.tail).multilineTextAlignment(.trailing).frame(maxWidth: 220, alignment: .trailing)
                if !row.isIgnored, controller.appStoreMove(row) != nil {
                    // The same question as the menu item: nothing moves on this click.
                    Button("Move…") { controller.askToMoveFromAppStore(id: row.id) }
                        .borderedButton(prominent: false)
                        .disabled(!controller.canMoveFromAppStore(row))
                        .help(Text("Replaces the App Store copy with the developer's version, so that Patched can keep it up to date"))
                        .accessibilityLabel(Text("Move \(row.name) to its developer's version"))
                }
                if controller.offersUninstall(row) { UninstallButton(row: row, controller: controller) }
            }
            Menu { menuItems } label: { MoreActionsIcon().accessibilityLabel(Text("Actions for \(row.name)")) }
                .moreActionsMenuStyle()
                // 12 pt from what is before it, as on Updates.
                .padding(.leading, 12 - 10)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var menuItems: some View {
        Button("Show in Finder") { reveal(row) }
        if row.hasUpdateToShow { Button("Show in Updates") { actions.showInUpdates(row) } }
        if row.canOpenInAppStore {
            Button("Open in App Store") { controller.openInAppStore(id: row.id) }.disabled(row.activity != .idle)
        }
        SkipVersionMenuItem(row: row, controller: controller)
        AppStoreMoveMenuItems(row: row, controller: controller)
        if controller.offersUninstall(row) {
            Button("Uninstall…") { controller.askToUninstall(id: row.id) }.disabled(!controller.canUninstall(row))
        }
        if controller.canIgnore(row) { Button("Hide") { controller.ignore(id: row.id) } }
        if controller.canStopIgnoring(row) { Button("Unhide") { controller.stopIgnoring(id: row.id) } }
        if controller.offersSourceEdit(row) || controller.offersMissingAppReport(row) { Divider() }
        if controller.offersSourceEdit(row) {
            Button(controller.hasUserSource(row) ? "Change Update Source…" : "Add Update Source…") { controller.editSource(id: row.id) }
                .disabled(!controller.canEditSource(row))
        }
        if controller.offersMissingAppReport(row) {
            Button("Report Missing App…") { controller.reportMissingApp(id: row.id) }.disabled(!controller.canReportMissingApp(row))
        }
    }
}

extension Array where Element == AppUpdateRow {
    /// Rows with updates first, keeping the existing (alphabetical) order within each group. Display only:
    /// `rows` and the order Update All works in are unchanged.
    @_spi(Testing) public var updatesFirst: [AppUpdateRow] {
        enumerated().sorted { ($0.element.updatesRank, $0.offset) < ($1.element.updatesRank, $1.offset) }.map(\.element)
    }
}
