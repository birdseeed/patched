import Foundation
import Combine
import UpdateSources

/// Where Patched's release notes live on the website. GitHub's release body is untrusted and never read, so
/// every link is built from a fixed base and the version alone.
public enum PatchedReleaseNotes {
    /// The list of all releases; the fallback when a version has no usable anchor.
    public static let indexURL = URL(string: "https://patched.im/releases")!

    /// That version's notes. A version that is not dotted digits (a dev build, say) gives no link.
    public static func url(for version: String) -> URL? {
        guard version.range(of: #"^[0-9]+(\.[0-9]+)*\z"#, options: .regularExpression) != nil else { return nil }
        return URL(string: indexURL.absoluteString + "#v" + version.replacingOccurrences(of: ".", with: "-"))
    }
}

/// The last version whose "What's new" line the user has dealt with.
@MainActor public protocol WhatsNewStoring: AnyObject {
    var lastAcknowledgedVersion: String? { get set }
}

public final class MemoryWhatsNewStore: WhatsNewStoring {
    public var lastAcknowledgedVersion: String?
    public init(lastAcknowledgedVersion: String? = nil) { self.lastAcknowledgedVersion = lastAcknowledgedVersion }
}

/// UserDefaults-backed. Under the test tripwire it keeps the value in memory instead.
@MainActor public final class DefaultsWhatsNewStore: WhatsNewStoring {
    private static let key = "im.patched.whatsNewAcknowledgedVersion"
    private let memory = MemoryWhatsNewStore()
    private var useMemory: Bool { RealStateTripwire.isActive }
    public init() {}
    public var lastAcknowledgedVersion: String? {
        get { useMemory ? memory.lastAcknowledgedVersion : UserDefaults.standard.string(forKey: Self.key) }
        set {
            if useMemory { memory.lastAcknowledgedVersion = newValue } else { UserDefaults.standard.set(newValue, forKey: Self.key) }
        }
    }
}

/// A one-line "You're running Patched X" note on the Updates screen, shown once per version. The wording is
/// neutral on purpose: it also appears on a fresh install and for someone upgrading with nothing stored yet.
/// Nothing is shown for a version that cannot be linked (nil, or not dotted digits).
@MainActor public final class WhatsNewNotice: ObservableObject {
    private let store: any WhatsNewStoring
    private let opener: any ExternalURLOpening
    public let version: String?
    public let notesURL: URL?
    @Published public private(set) var isShowing: Bool

    public init(version: String?, store: any WhatsNewStoring, opener: any ExternalURLOpening) {
        self.version = version
        self.store = store
        self.opener = opener
        notesURL = version.flatMap(PatchedReleaseNotes.url(for:))
        isShowing = notesURL != nil && store.lastAcknowledgedVersion != version
    }

    public static func system(opener: any ExternalURLOpening,
                              version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) -> WhatsNewNotice {
        WhatsNewNotice(version: version, store: DefaultsWhatsNewStore(), opener: opener)
    }

    /// What's new: opens the notes and counts as seen.
    public func openNotes() {
        guard let notesURL else { return }
        _ = opener.open(notesURL)
        acknowledge()
    }

    /// Dismiss: counts as seen without opening anything.
    public func dismiss() { acknowledge() }

    private func acknowledge() {
        store.lastAcknowledgedVersion = version
        isShowing = false
    }
}
