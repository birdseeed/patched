import Foundation
import Darwin
import UpdateSources
@_spi(Testing) import UpdateInstaller

// Uninstalling an app (AppUninstall.swift). The Bin here is a folder in the check's own sandbox, and the admin helper,
// its password prompt and `brew` are stand-ins.

private final class FakeBin: @unchecked Sendable {
    let folder: String
    private let lock = NSLock()
    private var _moved: [String] = []
    var moved: [String] { lock.withLock { _moved } }
    init(_ box: Sandbox) throws {
        folder = box.root + "/Bin"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    func put(_ path: String) throws {
        try FileManager.default.moveItem(atPath: path, toPath: folder + "/" + (path as NSString).lastPathComponent)
        lock.withLock { _moved.append(path) }
    }
}

private struct FakeGrantCheck: RollbackGrantChecking {
    let approves: Bool
    func check(_ grant: Data) throws { if !approves { throw InstallRefusal.adminDenied("nobody approved this") } }
}

func registerUninstallAppChecks() {
    check("uninstall app: only the app goes to the Bin, and nothing else changes") {
        let w = try world(), bin = try FakeBin(w.box)
        let other = try makeApp(at: w.box.apps + "/Other.app", id: "test.mac-updater.Other", short: "1.0", build: "1")
        let report = try await installer(w.box).uninstall(appAt: w.target, quitIfRunning: false, trash: bin.put)
        try expectEqual(report, AppUninstallReport()); try expectEqual(bin.moved, [w.target])
        try expectEqual(try version(bin.folder + "/Example.app"), "1.0"); try expectEqual(try version(other), "1.0")
        try expect(!FileSafety.exists(w.target), "still there")
        try expectClean(w.box)
    }
    check("uninstall app: an unsigned app can go too") {
        let box = try Sandbox(), bin = try FakeBin(box)
        let target = try makeApp(at: box.apps + "/Example.app", short: "1.0", build: "1", team: nil)
        _ = try await installer(box).uninstall(appAt: target, quitIfRunning: false, trash: bin.put)
        try expectEqual(bin.moved, [target])
    }
    check("uninstall app: Patched, a link, a file, a path outside the rules and a held app are refused") {
        let w = try world(), bin = try FakeBin(w.box), apps = w.box.apps
        let patched = try makeApp(at: apps + "/Patched.app", id: "im.patched.app", short: "1.0", build: "1")
        try FileManager.default.createSymbolicLink(atPath: apps + "/Link.app", withDestinationPath: w.target)
        try Data().write(to: URL(fileURLWithPath: apps + "/File.app"))
        for path in [patched, apps + "/Link.app", apps + "/File.app", apps + "/Missing.app", apps + "/../Applications/Example.app", apps, "Example.app"] {
            try await expectRefusal("unsafe_path") { _ = try await installer(w.box).uninstall(appAt: path, quitIfRunning: true, trash: bin.put) }
        }
        let managed = installer(w.box, policies: AppPolicies(policies: [AppPolicy(bundleID: bundleID)]))
        try await expectRefusal("held_by_organisation") { _ = try await managed.uninstall(appAt: w.target, quitIfRunning: true, trash: bin.put) }
        try expect(bin.moved.isEmpty, "\(bin.moved)")
    }
    check("uninstall app: an open app is quit only when that was agreed, and one that stays open is left alone") {
        let w = try world(), bin = try FakeBin(w.box), running = FakeRunningApps()
        running.set(running: w.target, willQuit: true)
        try await expectRefusal("app_running") { _ = try await installer(w.box, running: running).uninstall(appAt: w.target, quitIfRunning: false, trash: bin.put) }
        try expectEqual(running.quitRequests, 0)
        running.set(running: w.target, willQuit: false)
        try await expectRefusal("app_would_not_quit") { _ = try await installer(w.box, running: running).uninstall(appAt: w.target, quitIfRunning: true, trash: bin.put) }
        try expect(bin.moved.isEmpty, "moved")
        running.set(running: w.target, willQuit: true)
        _ = try await installer(w.box, running: running).uninstall(appAt: w.target, quitIfRunning: true, trash: bin.put)
        try expectEqual(bin.moved, [w.target])
    }
    check("uninstall app: an app that changes while it quits is not moved") {
        let w = try world(), bin = try FakeBin(w.box), running = FakeRunningApps(), target = w.target
        running.set(running: target, willQuit: true, duringQuit: {
            try? FileManager.default.removeItem(atPath: target)
            _ = try? makeApp(at: target, id: "test.mac-updater.Other", short: "1.0", build: "1")
        })
        try await expectRefusal("io_error") { _ = try await installer(w.box, running: running).uninstall(appAt: target, quitIfRunning: true, trash: bin.put) }
        try expect(bin.moved.isEmpty, "moved")
    }
    check("uninstall app: a failure to move it is reported, and the real Bin is out of reach here") {
        let w = try world()
        struct Blocked: Error {}
        try await expectRefusal("io_error") { _ = try await installer(w.box).uninstall(appAt: w.target, quitIfRunning: false, trash: { _ in throw Blocked() }) }
        try await expectRefusal("io_error") { _ = try await installer(w.box).uninstall(appAt: w.target, quitIfRunning: false, trash: { _ in }) }
        try expectEqual(try version(w.target), "1.0")
    }
    check("uninstall app: someone else's app needs the helper and a password each time; cancelling leaves it open") {
        let w = try world(), bin = try FakeBin(w.box), helper = FakeHelper(), authorizer = FakeRollbackAuthorizer(), running = FakeRunningApps()
        running.set(running: w.target, willQuit: true)
        let path = helperPath(helper, session: FakeSession(problem: nil), authorizer: authorizer)
        _ = try await adminInstaller(w.box, admin: path, running: running).uninstall(appAt: w.target, quitIfRunning: true, trash: bin.put)
        try expectEqual(helper.releases.map(\.target), [w.target]); try expectEqual(helper.releases[0].bundleID, bundleID)
        try expectEqual(helper.releases[0].grant, FakeRollbackAuthorizer.grant)
        try expectEqual(authorizer.prompts, ["Patched wants to uninstall Example."]); try expectEqual(authorizer.ended, 1)
        try expectEqual(bin.moved, [w.target])

        let other = try world(), otherBin = try FakeBin(other.box), untouched = FakeHelper(), stillOpen = FakeRunningApps()
        stillOpen.set(running: other.target, willQuit: true)
        let refusing = helperPath(untouched, session: FakeSession(problem: nil), authorizer: FakeRollbackAuthorizer(refusal: .adminDenied("cancelled")))
        try await expectRefusal("admin_denied") {
            _ = try await adminInstaller(other.box, admin: refusing, running: stillOpen).uninstall(appAt: other.target, quitIfRunning: true, trash: otherBin.put)
        }
        try expect(untouched.releases.isEmpty && stillOpen.quitRequests == 0 && otherBin.moved.isEmpty, "something happened without a password")
        let off = FakeHelper(); off.active = false
        try await expectRefusal("admin_replace_unavailable") {
            _ = try await adminInstaller(other.box, admin: helperPath(off)).uninstall(appAt: other.target, quitIfRunning: true, trash: otherBin.put)
        }
        let failing = FakeHelper(); failing.failRelease = .unsafePath("no")
        try await expectRefusal("unsafe_path") {
            _ = try await adminInstaller(other.box, admin: helperPath(failing, session: FakeSession(problem: nil)))
                .uninstall(appAt: other.target, quitIfRunning: true, trash: otherBin.put)
        }
        try expect(otherBin.moved.isEmpty, "moved after the helper refused")
    }
    check("uninstall app: Homebrew forgets the app once it is gone, and otherwise the command is given") {
        let w = try world(), bin = try FakeBin(w.box), brew = try FakeBrew(w)
        let report = try await brewInstaller(w, brew.service()).uninstall(appAt: w.target, quitIfRunning: false, trash: bin.put)
        try expectEqual(report.homebrewCommand, nil); try expectEqual(brew.recorded, nil)
        try expectEqual(brew.log, ["uninstall --cask --force example"]); try expectEqual(bin.moved, [w.target])
        let command = "brew uninstall --cask --force example"
        let cases: [(String, Bool, (World) throws -> FakeBrew)] = [
            ("switched off", false, { try FakeBrew($0) }),
            ("runs a script", true, { try FakeBrew($0, recordedArtifacts: #"[{"app":["Example.app"]},{"uninstall":[{"script":"x"}]}]"#) }),
            ("removes files", true, { try FakeBrew($0, recordedArtifacts: #"[{"app":["Example.app"]},{"uninstall":[{"delete":"/x"}]}]"#) }),
            ("fails", true, { let brew = try FakeBrew($0); try brew.write("uninstall-fails", ""); return brew }),
            ("holds another app", true, { world in
                let brew = try FakeBrew(world)
                try FileManager.default.createSymbolicLink(atPath: brew.prefix + "/Caskroom/example/1.0/Second.app", withDestinationPath: world.box.apps + "/Second.app")
                return brew
            })]
        for (name, on, make) in cases {
            let w = try world(), bin = try FakeBin(w.box), brew = try make(w)
            let report = try await brewInstaller(w, brew.service(on: on)).uninstall(appAt: w.target, quitIfRunning: false, trash: bin.put)
            try expectEqual(report.homebrewCommand, command, name); try expectEqual(bin.moved, [w.target], name)
            try expectEqual(brew.log, name == "fails" ? ["uninstall --cask --force example"] : [], name)
        }
    }
    check("uninstall app: the helper asks macOS about the password first, and only takes apps in /Applications") {
        let target = "/Applications/Patched Check \(UUID().uuidString).app"
        func release(_ path: String, approves: Bool) throws {
            try HelperService(grants: FakeGrantCheck(approves: approves)).releaseApplication(at: path, bundleID: bundleID, grant: Data(), caller: getuid())
        }
        for path in [target, "/etc", "relative"] { try await expectRefusal("admin_denied") { try release(path, approves: false) } }
        let w = try world()
        for path in [w.target, target, "/System/Applications/Mail.app", "/Applications/../Applications/A.app", "/Applications/A.app/Contents/B.app"] {
            try await expectRefusal("unsafe_path") { try release(path, approves: true) }
        }
        try expectEqual(try version(w.target), "1.0")
    }
    check("uninstall app: the helper gives an app only to someone who can already take things out of the folder") {
        func can(_ mode: mode_t, caller: uid_t, groups: Set<gid_t>) -> Bool {
            HelperPolicy.canTakeOut(ofFolderOwnedBy: 0, group: 80, mode: mode, caller: caller, groups: groups)
        }
        try expect(can(0o775, caller: 501, groups: [20, 80]), "an administrator was refused")
        try expect(!can(0o775, caller: 502, groups: [20]), "a standard user was allowed")
        try expect(!can(0o755, caller: 501, groups: [20, 80]), "a folder closed to the group")
        try expect(HelperPolicy.canTakeOut(ofFolderOwnedBy: 502, group: 20, mode: 0o755, caller: 502, groups: [20]), "the folder's owner")
    }
    check("uninstall app: the helper refuses an app with a file that is also linked from outside it") {
        let w = try world(), inside = w.target + "/Contents/Resources/fake-team"
        try HelperPolicy.requireSelfContained(w.target)
        guard link(inside, w.target + "/Contents/Resources/second") == 0 else { throw CheckFailure(description: "link") }
        try HelperPolicy.requireSelfContained(w.target)
        guard link(inside, w.box.root + "/outside") == 0 else { throw CheckFailure(description: "link") }
        try await expectRefusal("unsafe_path") { try HelperPolicy.requireSelfContained(w.target) }
    }
    check("uninstall app: the helper refuses an app that holds a pipe, which a copy would wait on for ever") {
        let w = try world()
        guard mkfifo(w.target + "/Contents/Resources/pipe", 0o600) == 0 else { throw CheckFailure(description: "mkfifo") }
        try await expectRefusal("unsafe_path") { try HelperPolicy.requireSelfContained(w.target) }
    }
    check("uninstall app: the helper swaps in a whole copy without set-user-ID bits, and never changes the original") {
        for wrapped in [false, true] {
            let box = try Sandbox(), target = box.apps + "/Example.app"
            _ = wrapped ? try makeWrappedApp(at: target) : try makeApp(at: target, short: "1.0", build: "1", team: nil)
            let program = target + (wrapped ? "/Wrapper/Inner.app/Inner" : "/Contents/MacOS/Example")
            // A set-user-ID, group-writable program must not reach the copy; the original keeps it.
            guard chmod(program, 0o4775) == 0 else { throw CheckFailure(description: "chmod") }
            let was = try stamp(target)
            _ = try HelperService.checkRelease(of: target, bundleID: bundleID)
            try release(target, box)
            let original = box.root + "/work/Example.app"
            try expectEqual(try stamp(original), was)
            try HelperPolicy.requireSameApp(target, as: original)
            try expect(try stamp(target).first != was.first, "the original is still in place")
            try expectEqual(FileSafety.mode(target + program.dropFirst(target.count)), 0o755)
            try expectEqual(FileSafety.mode(original + program.dropFirst(target.count)), 0o4775)
        }
    }
    check("uninstall app: when the copy fails, or the app is replaced after the checks, what is there stays unchanged") {
        let w = try world(), was = try stamp(w.target), work = w.box.root + "/work"
        // The copy can't be made, because something is there already.
        try FileManager.default.createDirectory(atPath: work + "/Example.app", withIntermediateDirectories: true)
        try await expectRefusal("io_error") { try release(w.target, w.box) }
        try expectEqual(try stamp(w.target), was)
        try FileManager.default.removeItem(atPath: work)
        // Neither can one of a file that can't be read.
        let hidden = w.target + "/Contents/Resources/fake-team"
        guard chmod(hidden, 0) == 0 else { throw CheckFailure(description: "chmod") }
        let locked = try stamp(w.target)
        try await expectRefusal("io_error") { try release(w.target, w.box) }
        try expectEqual(try stamp(w.target), locked)
        // Another app takes its place once it has been checked: that one is neither copied nor replaced.
        try FileManager.default.removeItem(atPath: work)
        let checked = try HelperService.checkRelease(of: w.target, bundleID: bundleID)
        try FileManager.default.moveItem(atPath: w.target, toPath: w.box.root + "/Aside.app")
        _ = try makeApp(at: w.target, id: "test.mac-updater.Other", short: "3.0", build: "3")
        let other = try stamp(w.target)
        try await expectRefusal("io_error") { try release(w.target, checked, root: w.box.root) }
        try expectEqual(try stamp(w.target), other)
        try expect(!FileSafety.exists(work + "/Example.app"), "the other app was copied")
        try await expectRefusal("not_enough_space") { try HelperService.requireSpace(free: 5_000_000_000, size: 4_500_000_000) }
        try await expectRefusal("not_enough_space") { try HelperService.requireSpace(free: nil, size: 0) }
        try HelperService.requireSpace(free: 5_000_000_000, size: 4_000_000_000)
    }
    check("uninstall app: a copy with anything missing, added or different is not the same app") {
        let changes: [(String, (String) throws -> Void)] = [
            ("missing", { try FileManager.default.removeItem(atPath: $0 + "/Contents/Resources/fake-team") }),
            ("added", { try Data().write(to: URL(fileURLWithPath: $0 + "/Contents/more")) }),
            ("shorter", { try Data().write(to: URL(fileURLWithPath: $0 + "/Contents/MacOS/Example")) }),
            ("another kind", { try FileManager.default.removeItem(atPath: $0 + "/Contents/Resources/fake-team")
                try FileManager.default.createDirectory(atPath: $0 + "/Contents/Resources/fake-team", withIntermediateDirectories: false) }),
            ("another version", { _ = try makeApp(at: $0 + ".new", short: "2.0", build: "1")
                try FileManager.default.removeItem(atPath: $0 + "/Contents/Info.plist")
                try FileManager.default.moveItem(atPath: $0 + ".new/Contents/Info.plist", toPath: $0 + "/Contents/Info.plist") }),
            ("another link", { try FileManager.default.removeItem(atPath: $0 + "/Contents/Frameworks/Lib.framework/Versions/Current")
                try FileManager.default.createSymbolicLink(atPath: $0 + "/Contents/Frameworks/Lib.framework/Versions/Current", withDestinationPath: "B") })]
        for (name, change) in changes {
            let w = try world(), copy = w.box.root + "/Copy.app"
            try FileManager.default.copyItem(atPath: w.target, toPath: copy)
            try HelperPolicy.requireSameApp(copy, as: w.target)
            try change(copy)
            do { try HelperPolicy.requireSameApp(copy, as: w.target) } catch { continue }
            throw CheckFailure(description: "\(name): accepted")
        }
    }
    check("uninstall app: the helper takes only the approved app, unlocked, and never Patched") {
        let w = try world()
        try await expectRefusal("io_error") { _ = try HelperService.checkRelease(of: w.target, bundleID: "test.other") }
        try await expectRefusal("bundle_not_found") { _ = try HelperService.checkRelease(of: w.box.apps + "/None.app", bundleID: bundleID) }
        let patched = try makeApp(at: w.box.apps + "/Patched.app", id: "im.patched.app", short: "1.0", build: "1")
        try await expectRefusal("unsafe_path") { _ = try HelperService.checkRelease(of: patched, bundleID: "im.patched.app") }
        let file = w.target + "/Contents/Resources/fake-team"
        guard chflags(file, UInt32(UF_IMMUTABLE)) == 0 else { throw CheckFailure(description: "chflags") }
        defer { chflags(file, 0) }
        try await expectRefusal("unsafe_path") { _ = try HelperService.checkRelease(of: w.target, bundleID: bundleID) }
    }
    check("uninstall app: an iPhone or iPad app is read through its Wrapper folder, only for uninstalling") {
        let box = try Sandbox(), bin = try FakeBin(box), running = FakeRunningApps()
        let target = try makeWrappedApp(at: box.apps + "/Phone.app")
        running.set(running: target, willQuit: true)
        _ = try await installer(box, running: running).uninstall(appAt: target, quitIfRunning: true, trash: bin.put)
        try expectEqual(bin.moved, [target]); try expectEqual(running.quitRequests, 1)
        let again = try makeWrappedApp(at: target)
        try await expectRefusal("unsafe_path") { _ = try BundleFacts.read(bundleAt: again) }
        // Two apps inside, or a link for the folder, say nothing certain.
        try FileManager.default.copyItem(atPath: again + "/Wrapper/Inner.app", toPath: again + "/Wrapper/Second.app")
        try await expectRefusal("unsafe_path") { _ = try await installer(box).uninstall(appAt: again, quitIfRunning: true, trash: bin.put) }
        try FileManager.default.removeItem(atPath: again + "/Wrapper/Second.app")
        try FileManager.default.moveItem(atPath: again + "/Wrapper", toPath: box.root + "/Wrapper")
        try FileManager.default.createSymbolicLink(atPath: again + "/Wrapper", withDestinationPath: box.root + "/Wrapper")
        try await expectRefusal("unsafe_path") { _ = try await installer(box).uninstall(appAt: again, quitIfRunning: true, trash: bin.put) }
        try expectEqual(bin.moved, [target])
    }
    check("uninstall app: a running iPhone or iPad app is matched by its inner name, any other app only by its path") {
        let box = try Sandbox(), phone = try makeWrappedApp(at: box.apps + "/Phone.app"), mac = try makeApp(at: box.apps + "/Mac.app", short: "1.0", build: "1")
        let elsewhere = "/private/var/folders/zz/X/1234/d/Wrapper/"
        for running in [phone, phone + "/Wrapper/Inner.app", elsewhere + "Inner.app"] {
            try expect(WorkspaceRunningApps.isInstance(runningAt: running, ofAppAt: phone), running)
        }
        try expect(!WorkspaceRunningApps.isInstance(runningAt: elsewhere + "Other.app", ofAppAt: phone), "another app")
        try expect(WorkspaceRunningApps.isInstance(runningAt: mac, ofAppAt: mac), "its own path")
        try expect(!WorkspaceRunningApps.isInstance(runningAt: "/Applications/Copy.app/Wrapper/Inner.app", ofAppAt: phone), "another installed copy")
        for running in [phone, elsewhere + "Mac.app", "/Applications/Mac.app"] {
            try expect(!WorkspaceRunningApps.isInstance(runningAt: running, ofAppAt: mac), running)
        }
    }
    check("uninstall app: the helper's own words come through, and a failed move after the swap says the app is there") {
        func code(_ reply: String) -> String { HelperPolicy.uninstallRefusal(fromReply: reply).code }
        for same in ["bundle_not_found", "not_enough_space", "unsafe_path", "busy", "admin_denied"] { try expectEqual(code(same + "\twhy"), same) }
        for failure in ["io_error", "swap_failed", "new_code"] {
            try expectEqual(code(failure + "\twhy"), "privileged_replace_failed")
            try expect(HelperPolicy.uninstallRefusal(fromReply: failure + "\twhy").message.contains(failure + ": the admin helper refused: why"), failure)
        }
        // The helper did its part and the Bin didn't take it.
        let w = try world(), box = w.box, target = w.target, helper = FakeHelper()
        let root = box.root
        helper.onRelease = { try release($0, root: root) }
        struct Blocked: Error {}
        try await expectRefusal("io_error") {
            _ = try await adminInstaller(box, admin: helperPath(helper, session: FakeSession(problem: nil), authorizer: FakeRollbackAuthorizer()))
                .uninstall(appAt: target, quitIfRunning: false, trash: { _ in throw Blocked() })
        }
        try expectEqual(try version(target), "1.0")
        try HelperPolicy.requireSameApp(target, as: box.root + "/work/Example.app")
    }
}

/// What the helper does as root, here for this account in the sandbox: the original ends up in `work`.
private func release(_ target: String, _ box: Sandbox) throws { try release(target, root: box.root) }
private func release(_ target: String, root: String) throws {
    try release(target, FileSafety.directoryIdentity(target).unwrapped(), root: root)
}
private func release(_ target: String, _ identity: FileSafety.Identity, root: String) throws {
    let work = root + "/work"
    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    let parent = open((target as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY)
    guard parent >= 0 else { throw CheckFailure(description: "open") }
    defer { close(parent) }
    try HelperService.handOver(target, identity, in: parent, work: work, to: getuid())
}
private extension Optional {
    func unwrapped() throws -> Wrapped { if let self { return self }; throw CheckFailure(description: "nil") }
}

/// Every item's inode, owner, mode, size and change time (the root's own change time moves with a rename).
private func stamp(_ root: String) throws -> [String] {
    try ([""] + FileManager.default.subpathsOfDirectory(atPath: root).sorted()).map { relative in
        var info = stat()
        guard lstat(root + "/" + relative, &info) == 0 else { throw CheckFailure(description: "lstat \(relative)") }
        let changed = relative.isEmpty ? "" : " \(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        return "\(relative) \(info.st_ino) \(info.st_uid) \(info.st_gid) \(info.st_mode) \(info.st_size)" + changed
    }
}

/// Laid out like an iPhone or iPad app from the App Store: `Wrapper/Inner.app` and a link to it, and no `Contents`.
private func makeWrappedApp(at path: String) throws -> String {
    let fm = FileManager.default, inner = path + "/Wrapper/Inner.app"
    try fm.createDirectory(atPath: inner, withIntermediateDirectories: true)
    let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "Inner", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1"]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    try data.write(to: URL(fileURLWithPath: inner + "/Info.plist"))
    try data.write(to: URL(fileURLWithPath: path + "/Wrapper/iTunesMetadata.plist"))
    try Data("program".utf8).write(to: URL(fileURLWithPath: inner + "/Inner"))
    try fm.createSymbolicLink(atPath: path + "/WrappedBundle", withDestinationPath: "Wrapper/Inner.app")
    return path
}
