import SwiftUI

public enum ShellDestination: String, CaseIterable, Hashable, Sendable {
    case updates, available, applications, packages, history, support
}

/// Main-actor display selection only. Callbacks convey no operational authority.
@MainActor public final class ShellNavigation: ObservableObject {
    @Published public private(set) var destination: ShellDestination
    /// Whether the Available destination is listed. Display only: the owner sets it from whether there is a list of apps to
    /// install; with none, the sidebar is exactly Updates, Applications and History.
    @Published public private(set) var availableShown = false
    /// Whether that list is Patched's own catalogue rather than an organisation's, which changes its name.
    @Published public private(set) var availableIsCatalogue = false
    /// Whether Homebrew's command-line packages are listed. Display only: the owner sets it from the user's setting.
    @Published public private(set) var packagesShown = false
    private let onSelection: (ShellDestination) -> Void

    public init(destination: ShellDestination, onSelection: @escaping (ShellDestination) -> Void = { _ in }) {
        // These two are listed only once the owner says so, so a new navigation never starts on one.
        self.destination = destination == .available || destination == .packages ? .updates : destination
        self.onSelection = onSelection
    }
    public var mainDestinations: [ShellDestination] {
        [.updates] + (availableShown ? [.available] : []) + [.applications] + (packagesShown ? [.packages] : []) + [.history]
    }
    /// Lists or hides Available. Hiding it while it is selected returns to Updates.
    public func setAvailableShown(_ shown: Bool, isCatalogue: Bool = false) {
        if availableIsCatalogue != isCatalogue { availableIsCatalogue = isCatalogue }
        guard availableShown != shown else { return }
        availableShown = shown
        if !shown && destination == .available { select(.updates) }
    }
    /// Lists or hides Homebrew's packages. Hiding them while they are selected returns to Updates.
    public func setPackagesShown(_ shown: Bool) {
        guard packagesShown != shown else { return }
        packagesShown = shown
        if !shown && destination == .packages { select(.updates) }
    }
    public var lowerDestinations: [ShellDestination] { [.support] }
    /// Declared traversal, not evidence of native focus or VoiceOver routing.
    public var focusOrder: [String] {
        (mainDestinations + lowerDestinations).map { "destination:" + $0.rawValue }
    }
    public func label(for destination: ShellDestination) -> String {
        switch destination {
        case .updates: return String(localized: "Updates")
        case .available: return availableIsCatalogue ? String(localized: "Catalogue") : String(localized: "Available")
        case .applications: return String(localized: "Applications")
        case .packages: return String(localized: "Homebrew")
        case .history: return String(localized: "History")
        case .support: return String(localized: "Help & Support")
        }
    }
    @discardableResult public func select(_ destination: ShellDestination) -> Bool {
        guard self.destination != destination else { return false }
        // These two exist only while they are listed; a stray route cannot reach them otherwise.
        guard destination != .available || availableShown, destination != .packages || packagesShown else { return false }
        self.destination = destination
        onSelection(destination)
        return true
    }
    @discardableResult public func selectRaw(_ value: String) -> Bool {
        guard let destination = ShellDestination(rawValue: value) else { return false }
        return select(destination)
    }
}
