import OSLog
import SwiftUI
import PatchedShell
import UpdateSources
import UpdateInstaller

// "Uninstall…" on an app's row in Applications, and in the Catalogue for an app installed just now. Every uninstall
// starts with a click on one app and a question. Update All, automatic updates and notifications never uninstall
// anything. The work is in AppUninstall.swift.

/// The one alert: the question, and then how it went.
public struct UninstallPrompt: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case ask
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

    static func ask(_ row: AppUpdateRow, isOpen: Bool, needsPassword: Bool, epoch: Int) -> Self {
        var parts = [String(localized: "Patched moves the app to the Bin. Your settings and documents stay on this Mac, and so does anything the app installed outside itself.")]
        if isOpen { parts.append(String(localized: "\(row.name) is open. Patched will quit it first.")) }
        if needsPassword { parts.append(String(localized: "macOS will ask for an administrator's password.")) }
        return Self(kind: .ask, path: row.path, title: String(localized: "Uninstall \(row.name)?"), message: parts.joined(separator: "\n\n"),
                    quits: isOpen, epoch: epoch, installedVersion: row.installedVersion)
    }

    static func notice(path: String, title: String, message: String) -> Self {
        Self(kind: .notice, path: path, title: title, message: message, quits: false, epoch: 0, installedVersion: nil)
    }
}

extension AppUpdatesController {
    /// Never for Patched, which has its own Uninstall Patched…, and never for an app the organisation has a policy for.
    public func offersUninstall(_ row: AppUpdateRow) -> Bool {
        guard !row.isPatchedItself, !row.path.hasPrefix("/System/"), let bundleID = row.bundleID else { return false }
        return !appPolicies.names(bundleID)
    }

    public func canUninstall(_ row: AppUpdateRow) -> Bool {
        !isWorking && phase == .idle && !installBlocked && row.activity == .idle && offersUninstall(row)
    }

    /// A click on Uninstall…: asks first.
    public func askToUninstall(id: String) {
        guard let row = row(id: id), canUninstall(row) else { return }
        let needsPassword = likelyNeedsAdmin(row.path)
        guard !needsPassword || helperActive() else {
            uninstallPrompt = .notice(path: id, title: String(localized: "Patched needs its admin helper"), message: Self.uninstallHelperText(row.name))
            return
        }
        uninstallPrompt = .ask(row, isOpen: row.bundleID.map { appIsRunning($0, row.path) } ?? false, needsPassword: needsPassword, epoch: epoch)
    }

    public func dismissUninstallPrompt() { uninstallPrompt = nil }

    /// Acts only if the question is still about the current state of the same row.
    public func confirmUninstall(_ prompt: UninstallPrompt) {
        uninstallPrompt = nil
        guard prompt.kind == .ask, prompt.epoch == epoch, let row = row(id: prompt.path), canUninstall(row),
              row.installedVersion == prompt.installedVersion else { return }
        var finished: UninstallPrompt?
        launch {
            finished = await self.performUninstall(row, quit: prompt.quits)
        } then: {
            self.uninstallPrompt = finished
        }
    }

    private func performUninstall(_ row: AppUpdateRow, quit: Bool) async -> UninstallPrompt {
        let path = row.path
        mutate(path) { $0.activity = .uninstalling; $0.result = nil }
        do {
            let report = try await installer.uninstall(appAt: path, quitIfRunning: quit)
            rows.removeAll { $0.id == path }
            countAgain()
            didUninstall?(path)
            var parts = [String(localized: "It's in the Bin. To get it back, drag it from the Bin to your Applications folder before you empty the Bin.")]
            if let command = report.homebrewCommand {
                parts.append(String(localized: "Homebrew still lists \(row.name). To tidy that up, run this in Terminal: \(command)"))
            }
            return .notice(path: path, title: String(localized: "\(row.name) was uninstalled"), message: parts.joined(separator: "\n\n"))
        } catch {
            // The alert is in plain words; the log has the exact reason.
            Self.uninstallLog.error("uninstall refused: \(String(describing: error), privacy: .public)")
            let text = Self.uninstallFailure(name: row.name, error)
            mutate(path) { $0.result = .init(kind: .failure, text: text); $0.activity = .idle }
            return .notice(path: path, title: String(localized: "\(row.name) wasn't uninstalled"), message: text)
        }
    }

    private static let uninstallLog = Logger(subsystem: "im.patched.app", category: "uninstall")

    private nonisolated static func uninstallHelperText(_ name: String) -> String {
        String(localized: "\(name) belongs to the system or to another account. Turn on “Update apps that need admin rights” in Patched's Settings, then try again.")
    }

    @_spi(Testing) public nonisolated static func uninstallFailure(name: String, _ error: any Error) -> String {
        switch error as? InstallRefusal {
        case .adminReplaceUnavailable: return uninstallHelperText(name)
        case .adminDenied: return String(localized: "\(name) needs an administrator's password to uninstall it, so nothing was changed.")
        case .needsAdmin, .needsInteractiveAdmin:
            return String(localized: "\(name) can only be uninstalled from an administrator's account, so nothing was changed.")
        case .appRunning: return String(localized: "\(name) is open. Quit it, then try again.")
        case .appWouldNotQuit: return String(localized: "\(name) didn't quit, so it wasn't uninstalled. Save your work in it, quit it, then try again.")
        case .heldByOrganisation: return String(localized: "Your organisation manages \(name), so Patched didn't uninstall it.")
        case .unresolved(let detail): return String(localized: "Patched couldn't put \(name) back after a problem. Nothing was deleted. \(detail)")
        case .io:
            return String(localized: "\(name) couldn't be moved to the Bin, so it's still installed. If macOS blocked it, allow Patched in System Settings > Privacy & Security > App Management, then try again.")
        case .privilegedReplaceFailed:
            return String(localized: "Patched's admin helper couldn't finish uninstalling \(name), so it's still installed. Try again, or drag it to the Bin in Finder.")
        case .notEnoughSpace: return String(localized: "There isn't enough free space to uninstall \(name). Free some space, then try again.")
        case .unsafePath, .unsafeSymlink:
            return String(localized: "Patched can't safely uninstall \(name), because it's locked or isn't laid out like an ordinary app. You can drag it to the Bin in Finder.")
        case .bundleNotFound: return String(localized: "\(name) isn't where it was. Check again to update the list.")
        case .busy: return String(localized: "\(name) wasn't uninstalled, because Patched is still working on an app. Try again in a moment.")
        case .unfinishedTransaction:
            return String(localized: "An earlier update didn't finish, so \(name) wasn't uninstalled. Choose Recover on the Updates screen, then try again.")
        default: return String(localized: "\(name) couldn't be uninstalled, and it is still in place.")
        }
    }
}

/// The button on a row. It only asks.
struct UninstallButton: View {
    let row: AppUpdateRow
    @ObservedObject var controller: AppUpdatesController

    var body: some View {
        Button("Uninstall…") { controller.askToUninstall(id: row.id) }
            .borderedButton(prominent: false)
            .disabled(!controller.canUninstall(row))
            .help(Text("Moves the app to the Bin, after asking you"))
            .accessibilityLabel(Text("Uninstall \(row.name)"))
    }
}

extension View {
    /// On a view of its own behind the screen, because a view shows only one of the alerts attached to it.
    func uninstallAlert(_ controller: AppUpdatesController) -> some View {
        background(Color.clear.accessibilityHidden(true).alert(
            Text(verbatim: controller.uninstallPrompt?.title ?? ""),
            isPresented: Binding(get: { controller.uninstallPrompt != nil }, set: { if !$0 { controller.dismissUninstallPrompt() } }),
            presenting: controller.uninstallPrompt) { prompt in
            switch prompt.kind {
            case .ask:
                Button("Cancel", role: .cancel) { controller.dismissUninstallPrompt() }
                Button(prompt.quits ? "Quit and Uninstall" : "Uninstall", role: .destructive) { controller.confirmUninstall(prompt) }
            case .notice:
                Button("OK", role: .cancel) { controller.dismissUninstallPrompt() }
            }
        } message: { prompt in
            Text(verbatim: prompt.message)
        })
    }
}
