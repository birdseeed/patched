import Darwin
import Foundation
import UpdateInstaller
import UpdateSources

/// Whether whoever manages this Mac also installs new versions of Patched. Then Patched offers, downloads and installs
/// nothing for itself: the person using the Mac can't replace the app, and being told about it daily helps nobody.
///
/// Both must hold:
/// - the running Patched.app belongs to another user (root, for an app an MDM or the .pkg put in /Applications), so
///   Patched could not replace it anyway; and
/// - an organisation manages at least one of Patched's settings.
///
/// A copy the user can replace always keeps updating itself, whatever is managed. So does someone's own install of the
/// .pkg: it belongs to root too, but nobody else would ever tell them about a new version.
public enum OrganisationInstall {
    @_spi(Testing) public static func updatesPatched(bundleOwner: uid_t?, user: uid_t, managesSettings: Bool) -> Bool {
        guard let bundleOwner, bundleOwner != user else { return false }
        return managesSettings
    }

    /// The real answer, read once at launch. Never true under the test tripwire or outside an installed Patched.app.
    public static let current: Bool = {
        let bundle = Bundle.main
        guard !RealStateTripwire.isActive, bundle.bundlePath.hasSuffix(".app"),
              bundle.bundleIdentifier == PatchedReleaseKey.bundleID else { return false }
        let managed = SystemManagedPreferences()
        var info = stat()
        let owner = lstat(bundle.bundlePath, &info) == 0 ? info.st_uid : nil
        return updatesPatched(bundleOwner: owner, user: geteuid(),
                              managesSettings: ManagedPreferenceKeys.all.contains(where: managed.isForced))
    }()
}
