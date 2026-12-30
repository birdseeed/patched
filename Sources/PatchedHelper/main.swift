// Licensed under GPL-3.0-only. See LICENSE.
// Patched's privileged helper: an on-demand launch daemon (SMAppService) inside Patched.app. It serves one Mach
// service to Patched's own app and command line tool, signed by the helper's own Developer ID team, and exits when
// idle so launchd starts the copy inside the current Patched.app next time. See THREAT-MODEL.md.
import Foundation
import Darwin
import UpdateInstaller
import UpdateSources

guard getuid() == 0, geteuid() == 0 else {
    FileHandle.standardError.write(Data("PatchedHelper must be started by launchd as root\n".utf8))
    exit(78) // EX_CONFIG
}
guard let team = PrivilegedHelperIdentity.ownTeamID(), let requirement = try? PrivilegedHelperIdentity.clientRequirement(team: team) else {
    FileHandle.standardError.write(Data("PatchedHelper is not signed with a Developer ID; it serves nobody\n".utf8))
    exit(78)
}
// A fixed, minimal environment for everything it runs.
umask(0o022)
setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin", 1)
for name in ["DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH", "TMPDIR"] { unsetenv(name) }

/// Exits after a quiet minute with nothing in progress.
final class IdleExit: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var generation = 0
    func begin() { lock.withLock { active += 1; generation += 1 } }
    func end() { lock.withLock { active -= 1; generation += 1 }; schedule() }
    func schedule() {
        let mine = lock.withLock { generation }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { [self] in
            let quiet = lock.withLock { active == 0 && generation == mine }
            if quiet { exit(0) }
        }
    }
}

let idle = IdleExit()
let service = HelperService()
let helperVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
let work = DispatchQueue(label: "im.patched.helper.work")

final class Exported: NSObject, PatchedHelperProtocol, @unchecked Sendable {
    let caller: uid_t
    init(caller: uid_t) { self.caller = caller }

    func hello(reply: @escaping @Sendable (Int, String) -> Void) { reply(PrivilegedHelperIdentity.protocolVersion, helperVersion) }

    func replaceApplication(at target: String, withStagedBundleAt staged: String, reply: @escaping @Sendable (String?) -> Void) {
        let caller = caller
        idle.begin()
        work.async {
            defer { idle.end() }
            do { try service.replaceApplication(at: target, withStagedBundleAt: staged, caller: caller); reply(nil) }
            catch { reply(HelperPolicy.reply(error)) }
        }
    }

    func installPackage(at package: String, forApplicationAt target: String, reply: @escaping @Sendable (String?) -> Void) {
        let caller = caller
        idle.begin()
        work.async {
            defer { idle.end() }
            do { try service.installPackage(at: package, forApplicationAt: target, caller: caller); reply(nil) }
            catch { reply(HelperPolicy.reply(error)) }
        }
    }

    func installPackage(at package: String, forApplicationAt target: String, list: Data, signature: String,
                        reply: @escaping @Sendable (String?) -> Void) {
        let caller = caller
        idle.begin()
        work.async {
            defer { idle.end() }
            do {
                try service.installPackage(at: package, forApplicationAt: target,
                                           list: SignedInstallCatalogue(data: list, signatureText: signature), caller: caller)
                reply(nil)
            } catch { reply(HelperPolicy.reply(error)) }
        }
    }

    func rollBackApplication(at target: String, toBundleAt staged: String, grant: Data, reply: @escaping @Sendable (String?) -> Void) {
        let caller = caller
        idle.begin()
        work.async {
            defer { idle.end() }
            do { try service.rollBackApplication(at: target, toBundleAt: staged, grant: grant, caller: caller); reply(nil) }
            catch { reply(HelperPolicy.reply(error)) }
        }
    }

    func installCatalogueApp(_ bundleID: String, fromPackageAt package: String, list: Data, signature: String, grant: Data,
                             reply: @escaping @Sendable (String?) -> Void) {
        let caller = caller
        idle.begin()
        work.async {
            defer { idle.end() }
            do {
                try service.installCatalogueApp(bundleID, fromPackageAt: package,
                                                list: SignedInstallCatalogue(data: list, signatureText: signature), grant: grant, caller: caller)
                reply(nil)
            } catch { reply(HelperPolicy.reply(error)) }
        }
    }

    func replaceAppStoreApplication(at target: String, withStagedBundleAt staged: String, reply: @escaping @Sendable (String?) -> Void) {
        let caller = caller
        idle.begin()
        work.async {
            defer { idle.end() }
            do { try service.replaceAppStoreApplication(at: target, withStagedBundleAt: staged, caller: caller); reply(nil) }
            catch { reply(HelperPolicy.reply(error)) }
        }
    }

    func restoreAppStoreApplication(at target: String, toBundleAt staged: String, reply: @escaping @Sendable (String?) -> Void) {
        let caller = caller
        idle.begin()
        work.async {
            defer { idle.end() }
            do { try service.restoreAppStoreApplication(at: target, toBundleAt: staged, caller: caller); reply(nil) }
            catch { reply(HelperPolicy.reply(error)) }
        }
    }

    func releaseApplication(at target: String, bundleID: String, grant: Data, reply: @escaping @Sendable (String?) -> Void) {
        let caller = caller
        idle.begin()
        work.async {
            defer { idle.end() }
            do { try service.releaseApplication(at: target, bundleID: bundleID, grant: grant, caller: caller); reply(nil) }
            catch { reply(HelperPolicy.reply(error)) }
        }
    }
}

final class Delegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The connection's code signing requirement is enforced by the system on its audit token (set on the listener).
        connection.exportedInterface = NSXPCInterface(with: PatchedHelperProtocol.self)
        connection.exportedObject = Exported(caller: connection.effectiveUserIdentifier)
        connection.resume()
        idle.schedule()
        return true
    }
}

let listener = NSXPCListener(machServiceName: PrivilegedHelperIdentity.label)
listener.setConnectionCodeSigningRequirement(requirement)
let delegate = Delegate()
listener.delegate = delegate
listener.resume()
idle.schedule()
dispatchMain()
