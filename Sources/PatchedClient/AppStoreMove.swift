import SwiftUI
import PatchedShell
import UpdateSources
import UpdateInstaller

// "Move to Developer's Version…" and "Go Back to the App Store…" in an app's … menu, the Move… button on its row in
// Applications, and the note there that says which apps can move. The rules and the list are in AppStoreSwap.swift.
// Every move starts with a click on one app and a question: the note only filters the list, and Update All, automatic
// updates and notifications never move anything.

/// Which apps were moved on this Mac, by bundle ID, so that only those offer the way back.
public protocol AppStoreMoveStoring: AnyObject {
    var moved: Set<String> { get set }
    /// The note above the Applications list has been used or dismissed, and does not come back.
    var noteSeen: Bool { get set }
}

public final class MemoryAppStoreMoveStore: AppStoreMoveStoring {
    public var moved: Set<String> = []
    public var noteSeen = false
    public init() {}
}

/// In the user's defaults; in memory under the test tripwire.
public final class DefaultsAppStoreMoveStore: AppStoreMoveStoring {
    private static let key = "im.patched.movedFromAppStore"
    private static let noteKey = "im.patched.appStoreMoveNoteSeen"
    private let memory = MemoryAppStoreMoveStore()
    public init() {}
    public var moved: Set<String> {
        get { RealStateTripwire.isActive ? memory.moved : Set(UserDefaults.standard.stringArray(forKey: Self.key) ?? []) }
        set {
            if RealStateTripwire.isActive { memory.moved = newValue; return }
            UserDefaults.standard.set(newValue.sorted(), forKey: Self.key)
        }
    }
    public var noteSeen: Bool {
        get { RealStateTripwire.isActive ? memory.noteSeen : UserDefaults.standard.bool(forKey: Self.noteKey) }
        set {
            if RealStateTripwire.isActive { memory.noteSeen = newValue; return }
            UserDefaults.standard.set(newValue, forKey: Self.noteKey)
        }
    }
}

/// What the sheet behind both actions says: the question, and then how it went.
public struct AppStoreMovePrompt: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case move(AppStoreSwap)
        case goBack(AppStoreSwap)
        /// Something to read, with only an OK button.
        case notice
    }
    /// How a notice went, for its symbol.
    public enum Tone: Equatable, Sendable { case plain, success, problem }
    /// One thing to know before saying yes, with its SF Symbol.
    public struct Point: Equatable, Sendable {
        let symbol: String
        let text: String
        var isWarning = false
    }
    public let kind: Kind
    public let path: String
    public let title: String
    /// The first paragraph, then the points, then the small print.
    let lead: String
    var points: [Point] = []
    var footnotes: [String] = []
    var tone: Tone = .plain
    /// Which way the header's arrow points; nil for a notice that isn't about a finished move.
    enum Route: Equatable, Sendable { case toDeveloper, toAppStore }
    var route: Route? {
        switch kind {
        case .move: return .toDeveloper
        case .goBack: return .toAppStore
        case .notice: return tone == .success ? .toDeveloper : nil
        }
    }
    /// Everything it says, in order.
    public var message: String { ([lead] + points.map(\.text) + footnotes).joined(separator: "\n\n") }
    /// The question said that the app is open and will be quit.
    let quits: Bool
    /// The controller state this was raised in; any later check, action or row change voids a question.
    let epoch: Int
    let installedVersion: String?

    static func move(_ swap: AppStoreSwap, row: AppUpdateRow, isOpen: Bool, epoch: Int) -> Self {
        var points: [Point] = []
        switch swap.data {
        case .stays:
            points.append(Point(symbol: "checkmark.circle", text: String(localized: "Your settings and files stay as they are.")))
        case .signInAgain:
            points.append(Point(symbol: "person.crop.circle", text: String(localized: "The developer's version keeps its own settings, so you will need to sign in again and choose your settings again. The App Store copy's data stays on this Mac, but the new copy can't see it."), isWarning: true))
        case .settingsStartAgain:
            points.append(Point(symbol: "gearshape", text: String(localized: "The developer's version keeps its own settings, so you will need to choose them again."), isWarning: true))
        }
        switch swap.caution {
        case .secretChats:
            points.append(Point(symbol: "lock", text: String(localized: "Secret chats are kept only on this Mac, so they may not appear in the developer's version."), isWarning: true))
        case .microsoftSubscription:
            points.append(Point(symbol: "creditcard", text: String(localized: "If you pay for Microsoft 365 through Apple, check first that the subscription shows in your Microsoft account. The developer's version may not recognise it otherwise."), isWarning: true))
        case nil: break
        }
        if isOpen { points.append(Point(symbol: "arrow.clockwise", text: String(localized: "\(row.name) is open. Patched will quit it and reopen it."))) }
        return Self(kind: .move(swap), path: row.path, title: String(localized: "Move \(row.name) to its developer's version?"),
                    lead: String(localized: "Patched replaces the App Store copy with the version \(row.name)'s developer offers on its website, and keeps it up to date from then on."),
                    points: points,
                    footnotes: [String(localized: "A subscription you bought in the App Store stays on your Apple Account."),
                                String(localized: "To go back later, choose Go Back to the App Store… in the app's … menu.")],
                    quits: isOpen, epoch: epoch, installedVersion: row.installedVersion)
    }

    static func goBack(_ swap: AppStoreSwap, row: AppUpdateRow, epoch: Int) -> Self {
        let lead = String(localized: "Patched shows \(row.name) in Finder and opens its page in the App Store. Quit \(row.name), move it to the Bin, then click the download button in the App Store.")
        let points = swap.data == .stays ? []
            : [Point(symbol: "gearshape", text: String(localized: "The App Store copy uses the settings it had before you moved."))]
        return Self(kind: .goBack(swap), path: row.path, title: String(localized: "Go back to the App Store version of \(row.name)?"),
                    lead: lead, points: points, quits: false, epoch: epoch, installedVersion: row.installedVersion)
    }

    static func notice(path: String, title: String, message: String, tone: Tone = .plain) -> Self {
        Self(kind: .notice, path: path, title: title, lead: message, tone: tone, quits: false, epoch: 0, installedVersion: nil)
    }
}

/// Where the actions come from. nil on a controller (fixtures): neither is ever offered.
@MainActor public struct AppStoreMoveSupport {
    /// The list entry for the App Store copy at a path, or nil when it cannot move.
    public var swap: @MainActor (_ path: String, _ bundleID: String?) -> AppStoreSwap?
    /// The list entry for a bundle ID, whichever copy is installed.
    public var entry: @MainActor (_ bundleID: String) -> AppStoreSwap?
    public var store: any AppStoreMoveStoring
    public var reveal: @MainActor (_ path: String) -> Void

    public init(swap: @escaping @MainActor (String, String?) -> AppStoreSwap?, entry: @escaping @MainActor (String) -> AppStoreSwap?,
                store: any AppStoreMoveStoring, reveal: @escaping @MainActor (String) -> Void) {
        self.swap = swap; self.entry = entry; self.store = store; self.reveal = reveal
    }

    /// Any of these set by an organisation means that it manages Patched, and its app licences may come through the App
    /// Store. Moving an app is then not offered.
    static let organisationKeys = [PrivilegedHelperPreference.managedKey, AutomaticUpdateSettings.enabledKey, AutomaticUpdateSettings.timeKey,
                                   AutomaticUpdateSettings.selfUpdatesKey, AppUpdateWaitSettings.managedKey,
                                   AutomaticUpdateSettings.openAppDeferralsKey, AutomaticUpdateSettings.openAppCountdownKey,
                                   SelfServiceCatalogue.preferenceKey, AppPolicies.preferenceKey, StatusReporter.managedKey,
                                   HomebrewPreference.records.key, HomebrewPreference.packages.key]
    @_spi(Testing) public static func isManaged(_ reader: any ManagedPreferenceReading) -> Bool { organisationKeys.contains { reader.isForced($0) } }

    static func live(managed: any ManagedPreferenceReading = SystemManagedPreferences()) -> Self {
        Self(swap: { isManaged(managed) ? nil : UpdateInstaller.appStoreSwap(forAppAt: $0, bundleID: $1) },
             entry: { id in AppStoreSwaps.all.first { $0.bundleID == id } },
             store: DefaultsAppStoreMoveStore(),
             reveal: { if !RealStateTripwire.isActive { WorkspaceFileRevealer().reveal(path: $0) } })
    }
}

extension AppUpdatesController {
    /// The entry behind "Move to Developer's Version…", or nil when the row does not offer it.
    public func appStoreMove(_ row: AppUpdateRow) -> AppStoreSwap? {
        guard !row.isPatchedItself else { return nil }
        return appStoreMoves?.swap(row.path, row.bundleID)
    }

    /// The entry behind "Go Back to the App Store…": only for an app that was moved here and has not gone back.
    public func appStoreReturn(_ row: AppUpdateRow) -> AppStoreSwap? {
        guard let moves = appStoreMoves, let bundleID = row.bundleID, moves.store.moved.contains(bundleID),
              row.outcome?.app.isAppStore != true, moves.swap(row.path, bundleID) == nil else { return nil }
        return moves.entry(bundleID)
    }

    public func canMoveFromAppStore(_ row: AppUpdateRow) -> Bool {
        !isWorking && phase == .idle && !installBlocked && row.activity == .idle && appStoreMove(row) != nil
    }

    /// The apps that can move, for the note above the Applications list and the view it opens. Never a hidden app.
    public var movableAppStoreRows: [AppUpdateRow] { applicationsRows.filter { !$0.isIgnored && appStoreMove($0) != nil } }

    /// Once: until its button or Dismiss is used. Not while a check is still finding apps.
    public var showsAppStoreMoveNote: Bool {
        guard let moves = appStoreMoves, !moves.store.noteSeen, hasChecked, phase == .idle else { return false }
        return !movableAppStoreRows.isEmpty
    }

    public func finishAppStoreMoveNote() {
        guard let moves = appStoreMoves, !moves.store.noteSeen else { return }
        objectWillChange.send()
        moves.store.noteSeen = true
    }

    /// What the sheet shows now, or nil for no sheet. A question turns into the progress and then the result in one sheet.
    @_spi(Testing) public var appStoreMoveStage: AppStoreMoveStage? {
        if let path = appStoreMoveShown { return .moving(path) }
        return appStorePrompt.map(AppStoreMoveStage.prompt)
    }

    static func moveFailure(name: String, _ error: any Error) -> String {
        guard let refusal = error as? InstallRefusal else {
            return String(localized: "\(name) couldn't be moved. The App Store copy is still in place.")
        }
        switch refusal {
        case .adminReplaceUnavailable, .appStoreManaged, .unsupportedFormat, .appStoreSwap(.notOffered, _):
            return String(localized: "\(name) couldn't be moved. The App Store copy is still in place.")
        default: return PlainRefusalText.text(name: name, refusal)
        }
    }
}

/// The note above the Applications list. It moves nothing: Show Them narrows the list to the apps that can move, each with
/// its own Move… button and question.
@_spi(Testing) public enum AppStoreMoveNoteText {
    public static func text(count: Int, showing: Bool) -> String {
        if showing {
            return count == 1 ? String(localized: "Showing the 1 App Store app that Patched could keep up to date.")
                : String(localized: "Showing the \(count) App Store apps that Patched could keep up to date.")
        }
        return count == 1 ? String(localized: "Patched can keep 1 of your App Store apps up to date, if you move it to its developer's version.")
            : String(localized: "Patched can keep \(count) of your App Store apps up to date, if you move them to their developers' versions.")
    }
}

struct AppStoreMoveNote: View {
    let count: Int
    /// The list is already narrowed, so this says so and offers the way out.
    let showing: Bool
    let show: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.left.arrow.right").foregroundStyle(BrandAccent.color).accessibilityHidden(true)
            Text(verbatim: AppStoreMoveNoteText.text(count: count, showing: showing)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if showing {
                Button("Show All Apps", action: dismiss).borderedButton(prominent: false)
            } else {
                Button("Dismiss", action: dismiss).borderedButton(prominent: false)
                Button("Show Them", action: show).borderedButton(prominent: true)
            }
        }
        .bannerInsetsAlignedWithRowButtons()
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(BrandAccent.color.opacity(0.08)))
    }
}

/// The two menu items, shared by the Updates and Applications screens.
struct AppStoreMoveMenuItems: View {
    let row: AppUpdateRow
    @ObservedObject var controller: AppUpdatesController

    var body: some View {
        if controller.appStoreMove(row) != nil {
            Button("Move to Developer's Version…") { controller.askToMoveFromAppStore(id: row.id) }
                .disabled(!controller.canMoveFromAppStore(row))
        }
        if controller.appStoreReturn(row) != nil {
            Button("Go Back to the App Store…") { controller.askToReturnToAppStore(id: row.id) }
                .disabled(row.activity != .idle || controller.isWorking)
        }
    }
}
