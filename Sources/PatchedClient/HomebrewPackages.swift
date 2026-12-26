import SwiftUI
import Combine
import PatchedShell
import UpdateInstaller

/// What the Homebrew screen needs from Homebrew. `HomebrewService` in the app; a fake in checks.
public protocol HomebrewPackageManaging: Sendable {
    func outdatedPackages(refreshing: Bool) async throws -> [HomebrewPackage]
    func upgradePackages(_ names: [String]) async throws
}
extension HomebrewService: HomebrewPackageManaging {}

/// Command-line packages with a newer version. It looks only when the screen is opened or Check Now is clicked, and
/// updates only what is clicked: nothing here is part of Update All on the Updates screen, automatic updates or
/// notifications.
@MainActor public final class HomebrewPackagesController: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case idle, checking
        case updating([String])
    }

    @Published public private(set) var packages: [HomebrewPackage] = []
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var hasChecked = false
    /// Why the last check or update did not work.
    @Published public private(set) var problem: String?

    private let manager: any HomebrewPackageManaging
    public init(manager: any HomebrewPackageManaging) { self.manager = manager }

    public var isBusy: Bool { phase != .idle }
    /// What Update All here covers: everything not held back with `brew pin`.
    public var updatable: [HomebrewPackage] { packages.filter { !$0.isPinned } }
    public func isUpdating(_ package: HomebrewPackage) -> Bool {
        if case .updating(let names) = phase { return names.contains(package.name) }
        return false
    }

    public var summaryText: String {
        switch phase {
        case .checking: return String(localized: "Checking Homebrew…")
        case .updating(let names):
            return names.count == 1 ? String(localized: "Updating \(names[0])…") : String(localized: "Updating \(names.count) packages…")
        case .idle:
            guard hasChecked else { return String(localized: "Not checked yet") }
            switch packages.count {
            case 0: return String(localized: "All packages are up to date")
            case 1: return String(localized: "1 package update")
            default: return String(localized: "\(packages.count) package updates")
            }
        }
    }

    /// The first time the screen is shown.
    public func checkIfNeeded() async { if !hasChecked && problem == nil { await check() } }

    public func check() async {
        guard !isBusy else { return }
        phase = .checking; problem = nil
        await reload(refreshing: true)
        phase = .idle
    }

    public func update(_ package: HomebrewPackage) async { await update([package.name]) }
    public func updateAllPackages() async { await update(updatable.map(\.name)) }

    private func update(_ names: [String]) async {
        guard !isBusy, !names.isEmpty else { return }
        phase = .updating(names); problem = nil
        var failure: String?
        do { try await manager.upgradePackages(names) } catch { failure = Self.text(error) }
        // Homebrew may have updated some of them, and others that depend on them, so the list is read again either way.
        await reload(refreshing: false)
        if let failure { problem = failure }
        phase = .idle
    }

    private func reload(refreshing: Bool) async {
        do {
            packages = try await manager.outdatedPackages(refreshing: refreshing)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            hasChecked = true
        } catch { problem = Self.text(error) }
    }

    static func text(_ error: any Error) -> String {
        switch error as? HomebrewFailure {
        case .notInstalled: return String(localized: "Homebrew isn't installed on this Mac.")
        case .otherOwner: return String(localized: "Homebrew on this Mac belongs to another account, so Patched can't update its packages from this one.")
        case .failed(let detail): return String(localized: "Homebrew reported a problem: \(detail)")
        case nil: return String(localized: "Homebrew reported a problem: \(error.localizedDescription)")
        }
    }
}

/// The Homebrew screen, listed in the sidebar only while its setting is on.
public struct HomebrewPackagesView: View {
    static let sourceNote = String(localized: "Homebrew supplies these updates. Patched doesn't check them for a developer's signature, and never installs them automatically. Updating one can also update other packages it works with.")
    @ObservedObject private var controller: HomebrewPackagesController
    public init(controller: HomebrewPackagesController) { self.controller = controller }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: controller.summaryText).font(.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if controller.isBusy { ProgressView().controlSize(.small) }
                Spacer(minLength: 8)
                Button("Check Now") { Task { await controller.check() } }.disabled(controller.isBusy)
                if controller.updatable.count > 1 {
                    Button("Update All") { Task { await controller.updateAllPackages() } }.disabled(controller.isBusy)
                }
            }
            Text(verbatim: Self.sourceNote).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = controller.problem {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.octagon").accessibilityHidden(true)
                    Text(verbatim: problem).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Spacer(minLength: 8)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.red.opacity(0.16)))
            }
            Divider()
            if controller.packages.isEmpty {
                Spacer(minLength: 0)
            } else {
                MarginScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(controller.packages) { package in
                            row(package)
                            Divider()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(MarginScrollView<EmptyView>.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await controller.checkIfNeeded() }
    }

    private func row(_ package: HomebrewPackage) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "terminal").font(.title2).foregroundStyle(.secondary).frame(width: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: package.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(verbatim: package.installedVersion + " → " + package.latestVersion).font(.callout).foregroundStyle(.secondary)
                    .accessibilityLabel(Text("Installed \(package.installedVersion), latest \(package.latestVersion)"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if controller.isUpdating(package) {
                ProgressView().controlSize(.small)
            } else if package.isPinned {
                Text("Pinned in Homebrew").font(.callout).foregroundStyle(.secondary)
            } else {
                Button("Update") { Task { await controller.update(package) } }.disabled(controller.isBusy)
                    .accessibilityLabel(Text("Update \(package.name)"))
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }
}
