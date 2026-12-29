import SwiftUI
import UpdateSources

// "Import from MacUpdater": hides in Patched the apps someone ignored in MacUpdater, and lists the apps MacUpdater
// found that Patched can't check. MacUpdater's files are opened only on a click, and never changed.

/// What an import would do, worked out from MacUpdater's files and the last check's rows.
@_spi(Testing) public struct MacUpdaterImportPlan: Equatable, Sendable {
    public struct AppToHide: Identifiable, Equatable, Sendable {
        /// The row's.
        public let id: String
        public let name: String
    }
    public struct Uncovered: Identifiable, Equatable, Sendable {
        public enum Reason: Equatable, Sendable { case noSource, unconfirmed, failing, notFound }
        /// The app's path.
        public let id: String
        public let name: String
        public let reason: Reason
        public var text: String {
            switch reason {
            case .noSource: return String(localized: "No update source")
            case .unconfirmed: return String(localized: "Found, but not confirmed")
            case .failing: return String(localized: "Its update source doesn't work")
            case .notFound: return String(localized: "In a folder Patched doesn't look in")
            }
        }
    }
    public let toHide: [AppToHide]
    public let uncovered: [Uncovered]

    public init(_ settings: MacUpdaterSettings, rows: [AppUpdateRow], userSources: [String: UpdateSource] = [:],
                exists: (String) -> Bool) {
        let byPath = Dictionary(rows.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let byID = Dictionary(rows.compactMap { row in row.bundleID.map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        // Hiding goes by bundle ID, so two copies of an app are one entry. An app the user gave a source is wanted here.
        toHide = settings.ignoredPaths.compactMap { path in
            guard let row = byPath[path], let bundleID = row.bundleID, !row.isIgnored, !row.isPatchedItself,
                  userSources[bundleID] == nil, seen.insert(bundleID).inserted else { return nil }
            return AppToHide(id: row.id, name: row.name)
        }.sorted { AppUpdatesController.ordered($0.name, $1.name) }

        let ignored = Set(settings.ignoredPaths)
        var listed: Set<String> = []
        uncovered = settings.apps.compactMap { app in
            // macOS updates Apple's own apps.
            if let id = app.bundleID, id.hasPrefix("com.apple.") || id == MacUpdaterSettings.bundleID || id == NoSourceReason.patchedBundleID { return nil }
            guard !ignored.contains(app.path), exists(app.path), listed.insert(app.path).inserted else { return nil }
            guard let row = byPath[app.path] ?? app.bundleID.flatMap({ byID[$0] }) else {
                return Uncovered(id: app.path, name: app.name, reason: .notFound)
            }
            guard !row.isIgnored, !row.isPatchedItself, !row.isHiddenBackgroundHelper else { return nil }
            switch row.status {
            case .noSource where row.outcome?.noSourceReason == .noPublicFeed: return Uncovered(id: app.path, name: row.name, reason: .noSource)
            case .notInstallable: return Uncovered(id: app.path, name: row.name, reason: .unconfirmed)
            case .refused: return Uncovered(id: app.path, name: row.name, reason: .failing)
            default: return nil
            }
        }.sorted { AppUpdatesController.ordered($0.name, $1.name) }
    }
}

/// Remembers that the offer on the Updates screen was dealt with. Under the test tripwire, in memory only.
@MainActor @_spi(Testing) public final class MacUpdaterOfferStore {
    private static let key = "im.patched.macUpdaterOfferAnswered"
    private var memory = false
    public init() {}
    public var answered: Bool {
        get { RealStateTripwire.isActive ? memory : UserDefaults.standard.bool(forKey: Self.key) }
        set { if RealStateTripwire.isActive { memory = newValue } else { UserDefaults.standard.set(newValue, forKey: Self.key) } }
    }
}

@MainActor public final class MacUpdaterImportController: ObservableObject {
    /// Which window shows the sheet.
    public enum Host: Sendable { case updates, settings }
    @_spi(Testing) public enum Stage: Equatable { case review(MacUpdaterImportPlan), hiding, hidden(Int, failed: [String]), unreadable }

    /// MacUpdater was used on this Mac.
    @Published public private(set) var isAvailable: Bool
    @Published private(set) var answered: Bool
    @Published public private(set) var host: Host?
    @Published @_spi(Testing) public private(set) var stage: Stage?
    /// The apps ticked to be hidden.
    @Published private(set) var chosen: Set<String> = []
    private let files: MacUpdaterSettings.Files?
    private let store: MacUpdaterOfferStore
    private let exists: @Sendable (String) -> Bool
    private weak var updates: AppUpdatesController?
    private var loading: Task<Void, Never>?

    @_spi(Testing) public init(updates: AppUpdatesController, files: MacUpdaterSettings.Files?, store: MacUpdaterOfferStore = MacUpdaterOfferStore(),
                               exists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        self.updates = updates; self.files = files; self.store = store; self.exists = exists
        isAvailable = files?.exist ?? false
        answered = store.answered
    }
    public static func system(updates: AppUpdatesController) -> MacUpdaterImportController {
        MacUpdaterImportController(updates: updates, files: .standard())
    }

    public var showsOffer: Bool { isAvailable && !answered }
    /// The import compares MacUpdater's lists with a finished check.
    public var canOpen: Bool {
        guard let updates else { return false }
        return isAvailable && host == nil && updates.hasChecked && updates.phase == .idle && !updates.isWorking && updates.catalogueError == nil
    }

    public func dismissOffer() { store.answered = true; answered = true }

    public func open(in host: Host) {
        guard canOpen, let files else { return }
        self.host = host
        loading = Task { [weak self] in
            let settings = await Task.detached { try? MacUpdaterSettings.load(files) }.value
            guard let self, self.host != nil, let updates = self.updates else { return }
            guard let settings else { self.stage = .unreadable; return }
            let plan = MacUpdaterImportPlan(settings, rows: updates.rows, userSources: updates.userSources, exists: self.exists)
            self.chosen = Set(plan.toHide.map(\.id))
            self.stage = .review(plan)
        }
    }

    @_spi(Testing) public func tick(_ id: String, _ on: Bool) {
        if on { chosen.insert(id) } else { chosen.remove(id) }
    }

    public func hideChosen() {
        guard case .review(let plan)? = stage, let updates else { return }
        let ids = plan.toHide.map(\.id).filter(chosen.contains)
        guard !ids.isEmpty else { return }
        let started = updates.ignore(ids: ids) { [weak self] failed in
            // Counted even if the sheet has been closed meanwhile: the apps are hidden all the same.
            self?.stage = .hidden(ids.count - failed.count, failed: failed)
        }
        if started { stage = .hiding }
    }

    /// The sheet closed. Having seen it answers the offer.
    public func close() {
        guard host != nil else { return }
        host = nil; stage = nil; chosen = []
        dismissOffer()
    }

    @_spi(Testing) public func waitUntilIdle() async { await loading?.value; await updates?.waitUntilIdle() }
}

/// The offer at the top of the Updates screen, for someone who used MacUpdater.
struct MacUpdaterOfferBanner: View {
    @ObservedObject var importer: MacUpdaterImportController
    @ObservedObject var updates: AppUpdatesController

    var body: some View {
        if importer.showsOffer, updates.hasChecked || importer.host == .updates {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "square.and.arrow.down").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Moving from MacUpdater?").font(.headline)
                    Text("Patched can hide the apps you ignored there, and show which of your apps it can't check.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Not Now") { importer.dismissOffer() }
                Button("Review…") { importer.open(in: .updates) }.disabled(!importer.canOpen)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.08)))
            .macUpdaterImportSheet(importer, host: .updates)
        }
    }
}

/// Settings > General, for as long as MacUpdater's settings are on this Mac.
struct MacUpdaterSettingsSection: View {
    @ObservedObject var importer: MacUpdaterImportController
    @ObservedObject var updates: AppUpdatesController

    var body: some View {
        if importer.isAvailable {
            Section(header: Text("MacUpdater")) {
                Text("Hide the apps you ignored in MacUpdater, and see which of your apps Patched can't check.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Import from MacUpdater…") { importer.open(in: .settings) }
                    .disabled(!importer.canOpen)
                    .help(Text(verbatim: importer.canOpen ? "" : String(localized: "Available when Patched has checked for updates and isn't busy.")))
                    .macUpdaterImportSheet(importer, host: .settings)
            }
        }
    }
}

extension View {
    func macUpdaterImportSheet(_ importer: MacUpdaterImportController, host: MacUpdaterImportController.Host) -> some View {
        sheet(isPresented: Binding(get: { importer.host == host }, set: { if !$0 { importer.close() } })) {
            MacUpdaterImportSheet(importer: importer)
        }
    }
}

@_spi(Testing) public struct MacUpdaterImportSheet: View {
    @ObservedObject private var importer: MacUpdaterImportController
    public init(importer: MacUpdaterImportController) { self.importer = importer }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import from MacUpdater").font(.headline)
            switch importer.stage {
            case nil, .hiding?: ProgressView().controlSize(.small)
            case .unreadable?: Text("Patched couldn't read MacUpdater's settings.").foregroundStyle(.secondary)
            case .hidden(let count, let failed)?:
                Text(verbatim: count == 1 ? String(localized: "Hidden 1 app. It's under Hidden on the Applications screen.")
                     : String(localized: "Hidden \(count) apps. They're under Hidden on the Applications screen."))
                    .fixedSize(horizontal: false, vertical: true)
                if !failed.isEmpty {
                    Text("Couldn't hide \(failed.joined(separator: ", ")).").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            case .review(let plan)?: review(plan)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if case .review(let plan)? = importer.stage, !plan.toHide.isEmpty {
                    Button("Cancel", role: .cancel) { importer.close() }.keyboardShortcut(.cancelAction)
                    Button("Hide Apps") { importer.hideChosen() }.keyboardShortcut(.defaultAction).disabled(importer.chosen.isEmpty)
                } else {
                    Button("Done") { importer.close() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    @ViewBuilder private func review(_ plan: MacUpdaterImportPlan) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Apps you ignored").font(.subheadline.weight(.semibold))
                if plan.toHide.isEmpty {
                    Text("There are no ignored apps left to hide.").foregroundStyle(.secondary)
                } else {
                    Text("Patched won't check or update the apps you hide. You can unhide them on the Applications screen.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ForEach(plan.toHide) { app in
                        Toggle(isOn: Binding(get: { importer.chosen.contains(app.id) },
                                             set: { importer.tick(app.id, $0) })) {
                            Text(verbatim: app.name)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                Divider().padding(.vertical, 4)
                Text("Apps Patched can't check").font(.subheadline.weight(.semibold))
                if plan.uncovered.isEmpty {
                    Text("Patched can check every app MacUpdater found.").foregroundStyle(.secondary)
                } else {
                    Text("Keep these up to date yourself, or choose Add Update Source… in the app's menu on the Applications screen.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ForEach(plan.uncovered) { app in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(verbatim: app.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(verbatim: app.text).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .help(Text(verbatim: app.id))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(400, 170 + 24 * CGFloat(plan.toHide.count + plan.uncovered.count)))
    }
}
