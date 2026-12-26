import SwiftUI
import UpdateSources
import UpdateInstaller

// "Move to Developer's Version…" and "Go Back to the App Store…" in an app's … menu. The rules and the list are in
// AppStoreSwap.swift. Everything here starts with a click on one app: nothing suggests it, and Update All, automatic
// updates and notifications never do it.

/// Which apps were moved on this Mac, by bundle ID, so that only those offer the way back.
public protocol AppStoreMoveStoring: AnyObject {
    var moved: Set<String> { get set }
}

public final class MemoryAppStoreMoveStore: AppStoreMoveStoring {
    public var moved: Set<String> = []
    public init() {}
}

/// In the user's defaults; in memory under the test tripwire.
public final class DefaultsAppStoreMoveStore: AppStoreMoveStoring {
    private static let key = "im.patched.movedFromAppStore"
    private let memory = MemoryAppStoreMoveStore()
    public init() {}
    public var moved: Set<String> {
        get { RealStateTripwire.isActive ? memory.moved : Set(UserDefaults.standard.stringArray(forKey: Self.key) ?? []) }
        set {
            if RealStateTripwire.isActive { memory.moved = newValue; return }
            UserDefaults.standard.set(newValue.sorted(), forKey: Self.key)
        }
    }
}

/// The one alert behind both actions: the question, and then how it went.
public struct AppStoreMovePrompt: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case move(AppStoreSwap)
        case goBack(AppStoreSwap)
        /// Something to read, with only an OK button.
        case notice
    }
    public let kind: Kind
    public let path: String
    public let title: String
    public let message: String
    /// The question said that the app is open and will be quit.
    let quits: Bool
    /// The controller state this was raised in; any later check, action or row change voids a question.
    let epoch: Int
    let installedVersion: String?

    static func move(_ swap: AppStoreSwap, row: AppUpdateRow, isOpen: Bool, epoch: Int) -> Self {
        let data: String
        switch swap.data {
        case .stays:
            data = String(localized: "Your settings and files stay as they are.")
        case .signInAgain:
            data = String(localized: "The developer's version keeps its own settings, so you will need to sign in again and choose your settings again. The App Store copy's data stays on this Mac, but the new copy can't see it.")
        case .settingsStartAgain:
            data = String(localized: "The developer's version keeps its own settings, so you will need to choose them again.")
        }
        let caution: String? = swap.caution == .secretChats
            ? String(localized: "Secret chats are kept only on this Mac, so they may not appear in the developer's version.") : nil
        var parts = [String(localized: "Patched replaces the App Store copy with the version \(row.name)'s developer offers on its website, and keeps it up to date from then on."),
                     data, caution,
                     String(localized: "A subscription you bought in the App Store stays on your Apple Account."),
                     String(localized: "To go back later, choose Go Back to the App Store… in this menu.")].compactMap { $0 }
        if isOpen { parts.append(String(localized: "\(row.name) is open. Patched will quit it and reopen it.")) }
        return Self(kind: .move(swap), path: row.path, title: String(localized: "Move \(row.name) to its developer's version?"),
                    message: parts.joined(separator: "\n\n"), quits: isOpen, epoch: epoch, installedVersion: row.installedVersion)
    }

    static func goBack(_ swap: AppStoreSwap, row: AppUpdateRow, epoch: Int) -> Self {
        var parts = [String(localized: "Patched shows \(row.name) in Finder and opens its page in the App Store. Quit \(row.name), move it to the Bin, then click the download button in the App Store.")]
        if swap.data != .stays {
            parts.append(String(localized: "The App Store copy uses the settings it had before you moved."))
        }
        return Self(kind: .goBack(swap), path: row.path, title: String(localized: "Go back to the App Store version of \(row.name)?"),
                    message: parts.joined(separator: "\n\n"), quits: false, epoch: epoch, installedVersion: row.installedVersion)
    }

    static func notice(path: String, title: String, message: String) -> Self {
        Self(kind: .notice, path: path, title: title, message: message, quits: false, epoch: 0, installedVersion: nil)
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
                                   SelfServiceCatalogue.preferenceKey,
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

extension View {
    /// The questions and results of moving an app, on whichever screen its … menu was used.
    func appStoreMoveAlert(_ controller: AppUpdatesController) -> some View {
        alert(Text(verbatim: controller.appStorePrompt?.title ?? ""),
              isPresented: Binding(get: { controller.appStorePrompt != nil }, set: { if !$0 { controller.dismissAppStorePrompt() } }),
              presenting: controller.appStorePrompt) { prompt in
            switch prompt.kind {
            case .move:
                Button("Cancel", role: .cancel) { controller.dismissAppStorePrompt() }
                Button(prompt.quits ? "Quit and Move" : "Move") { controller.confirmAppStorePrompt(prompt) }
            case .goBack:
                Button("Cancel", role: .cancel) { controller.dismissAppStorePrompt() }
                Button("Continue") { controller.confirmAppStorePrompt(prompt) }
            case .notice:
                Button("OK", role: .cancel) { controller.dismissAppStorePrompt() }
            }
        } message: { prompt in
            Text(verbatim: prompt.message)
        }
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
