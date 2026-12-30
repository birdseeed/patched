import Foundation
import Darwin
import UpdateSources
import UpdateInstaller

// Everything here runs a stand-in `brew`: a small script in a temporary folder that notes how it was called and answers
// from files beside it. The real Homebrew is never found or run.

private let script = """
#!/bin/sh
root="$(cd "$(dirname "$0")/.." && pwd)"
echo "$*" >> "$root/log"
env > "$root/env"
case "$1" in
  --version) echo "Homebrew $(cat "$root/version")" ;;
  info) cat "$root/info.json" ;;
  outdated) cat "$root/outdated" ;;
  --cache) cat "$root/cachepath" ;;
  fetch) test ! -f "$root/fetch-fails" ;;
  uninstall) test -f "$root/uninstall-fails" || rm -rf "$root/Caskroom/example" ;;
  upgrade) if test -f "$root/upgrade.sh"; then . "$root/upgrade.sh"; fi ;;
esac
"""

final class FakeBrew {
    let prefix: String, home: String, target: String
    init(_ world: World, autoUpdates: Bool = true, version: String = "7.0.22", cask: String = "2.0", sha: String? = nil,
         artifacts: String = #"[{"app":["Example.app"],"target":"/Applications/Example.app"},{"zap":[{"trash":"~/x"}]}]"#, pinned: Bool = false, recorded: String = "1.0",
         recordedArtifacts: String = #"[{"app":["Example.app"]}]"#) throws {
        prefix = world.box.root + "/brew"; home = world.box.root; target = world.target
        try write("bin/brew", script); chmod(prefix + "/bin/brew", 0o755)
        try write("version", version); try write("outdated", ""); try write("cachepath", prefix + "/nowhere")
        let digest = try sha ?? sha256Hex(world.archive)
        try write("info.json", #"{"formulae":[],"casks":[{"token":"example","tap":"homebrew/cask","version":"\#(cask)","url":"https://example.test/v2.zip","sha256":"\#(digest)","auto_updates":\#(autoUpdates),"pinned":\#(pinned),"disabled":false,"depends_on":{"macos":{">=":["12"]}},"artifacts":\#(artifacts)}]}"#)
        try write("Caskroom/example/.metadata/\(recorded)/20260101000000.000/Casks/example.json", "{}")
        try write("Caskroom/example/.metadata/INSTALL_RECEIPT.json", #"{"source":{"tap":"homebrew/cask"},"uninstall_flight_blocks":false,"uninstall_artifacts":\#(recordedArtifacts)}"#)
        try FileManager.default.createDirectory(atPath: prefix + "/Caskroom/example/\(recorded)", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: prefix + "/Caskroom/example/\(recorded)/Example.app", withDestinationPath: target)
        try upgradeRecords()
    }
    func write(_ path: String, _ text: String) throws {
        let file = prefix + "/" + path
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: file))
    }
    /// `brew upgrade` writes the new record, after whatever `first` does.
    func upgradeRecords(first: String = "") throws {
        try write("upgrade.sh", first + "\nd=\"$root/Caskroom/example/.metadata/2.0/20270101000000.000/Casks\"; mkdir -p \"$d\"; echo '{}' > \"$d/example.json\"\n")
    }
    var log: [String] { ((try? String(contentsOfFile: prefix + "/log", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    var recorded: String? { HomebrewInventory.record(token: "example", prefix: prefix)?.version }
    func service(on: Bool = true, uid: uid_t = geteuid()) -> HomebrewService {
        HomebrewService(prefixes: [prefix], uid: uid, home: home, environment: HostEnvironment(arch: .arm64, osVersion: "15.1"), wantsRecords: { on })
    }
}

func brewInstaller(_ world: World, _ service: HomebrewService?, running: FakeRunningApps = FakeRunningApps()) -> UpdateInstaller {
    UpdateInstaller(locations: world.box.locations, downloader: world.downloader, verifier: FakeVerifier(), runningApps: running,
                    teamIDReader: fakeTeamReader, quitTimeout: 1, homebrew: service)
}
private let v2 = "https://example.test/v2.zip"
private func expectNoCopies(_ world: World) throws {
    let left = try FileManager.default.contentsOfDirectory(atPath: world.box.apps).filter { $0 != "Example.app" }
    try expect(left.isEmpty, "left behind: \(left)")
    try expectClean(world.box)
}

func registerHomebrewChecks() {
    check("homebrew: an app that updates itself is only recorded, and says nothing") {
        let w = try world(), brew = try FakeBrew(w)
        let report = try await brewInstaller(w, brew.service()).update(appAt: w.target, offer: offer(v2))
        try expectEqual(report.status, .installed); try expectEqual(report.note, nil)
        try expectEqual(try version(w.target), "2.0"); try expectEqual(brew.recorded, "2.0")
        try expectEqual(brew.log, ["update --quiet", "info --json=v2 --cask example", "--version",
                                   "outdated --cask --quiet --greedy-auto-updates example", "upgrade --cask example"])
        let environment = try String(contentsOfFile: brew.prefix + "/env", encoding: .utf8)
        for line in ["HOMEBREW_NO_AUTO_UPDATE=1", "HOMEBREW_NO_ASK=1", "SUDO_ASKPASS=/usr/bin/false", "HOME=" + brew.home] {
            try expect(environment.contains(line + "\n"), "environment lacks \(line)")
        }
        try expectNoCopies(w)
    }
    check("homebrew: if Homebrew thinks the app is out of date, it is not asked to upgrade it") {
        let w = try world(), brew = try FakeBrew(w)
        try brew.write("outdated", "example\n")
        let report = try await brewInstaller(w, brew.service()).update(appAt: w.target, offer: offer(v2))
        try expectEqual(report.note, nil); try expectEqual(brew.recorded, "1.0")
        try expect(!brew.log.contains { $0.hasPrefix("upgrade") }, "\(brew.log)")
    }
    check("homebrew: an older Homebrew is left alone for an app that updates itself") {
        let w = try world(), brew = try FakeBrew(w, version: "7.0.15-3-gabcdef0")
        let report = try await brewInstaller(w, brew.service()).update(appAt: w.target, offer: offer(v2))
        try expectEqual(report.note, nil); try expect(!brew.log.contains { $0.hasPrefix("upgrade") }, "\(brew.log)")
    }
    check("homebrew: any other app is put in place again by Homebrew from the verified download, before it reopens") {
        let w = try world(), brew = try FakeBrew(w, autoUpdates: false), running = FakeRunningApps()
        let cache = brew.home + "/Library/Caches/Homebrew/downloads"
        try FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
        try brew.write("cachepath", cache + "/abc--v2.zip\n")
        running.set(running: w.target, willQuit: true)
        let report = try await brewInstaller(w, brew.service(), running: running)
            .update(appAt: w.target, offer: offer(v2), options: UpdateOptions(quitIfRunning: true))
        try expectEqual(report.note, nil); try expectEqual(brew.recorded, "2.0"); try expectEqual(running.relaunched, [w.target])
        try expectEqual(Array(brew.log.suffix(3)), ["--cache --cask example", "fetch --cask example", "upgrade --cask example"])
        try expectEqual(try sha256Hex(cache + "/abc--v2.zip"), try sha256Hex(w.archive))
        try expectNoCopies(w)
    }
    check("homebrew: whatever Homebrew does to the app, the verified copy goes back") {
        for (name, damage) in [("tampered", #"echo TAMPERED >> "TARGET/Contents/MacOS/Example""#), ("removed", #"rm -rf "TARGET""#),
                               ("other signer", #"printf BBBBBBBBBB > "TARGET/Contents/Resources/fake-team""#),
                               ("quarantined", #"/usr/bin/xattr -w com.apple.quarantine "0081;0;Homebrew;" "TARGET""#)] {
            let w = try world(), brew = try FakeBrew(w, autoUpdates: false)
            try brew.upgradeRecords(first: damage.replacingOccurrences(of: "TARGET", with: w.target))
            let report = try await brewInstaller(w, brew.service()).update(appAt: w.target, offer: offer(v2))
            try expectEqual(report.status, .installed, name); try expectEqual(try version(w.target), "2.0", name)
            try FakeVerifier().verifySignature(ofBundleAt: w.target, teamID: teamA)
            try expect(getxattr(w.target, "com.apple.quarantine", nil, 0, 0, 0) < 0, "\(name): still quarantined")
            try expectNoCopies(w)
        }
    }
    check("homebrew: a cask that needs more than copying an app is never reinstalled, and the row says so") {
        let cases: [(String, (World) throws -> FakeBrew)] = [
            ("package", { try FakeBrew($0, autoUpdates: false, artifacts: #"[{"pkg":["a.pkg"]},{"app":["Example.app"]}]"#) }),
            ("script", { try FakeBrew($0, autoUpdates: false, artifacts: #"[{"app":["Example.app"]},{"postflight":null}]"#) }),
            ("old uninstaller", { try FakeBrew($0, autoUpdates: false, recordedArtifacts: #"[{"app":["Example.app"]},{"uninstall":[{"launchctl":"x"}]}]"#) }),
            ("renamed app", { try FakeBrew($0, autoUpdates: false, artifacts: #"[{"app":["Example 2.app"],"target":"/Applications/Example 2.app"}]"#) }),
            ("app elsewhere", { try FakeBrew($0, autoUpdates: false, artifacts: #"[{"app":["Example.app",{"target":"/elsewhere/Example.app"}],"target":"/elsewhere/Example.app"}]"#) }),
            ("command elsewhere", { try FakeBrew($0, autoUpdates: false, artifacts: #"[{"app":["Example.app"]},{"binary":["x"],"target":"/usr/local/bin/x"}]"#) }),
            ("no checksum", { try FakeBrew($0, autoUpdates: false, sha: "no_check") }),
            ("download refused", { let brew = try FakeBrew($0, autoUpdates: false); try brew.write("fetch-fails", ""); return brew })]
        for (name, make) in cases {
            let w = try world(), brew = try make(w)
            let report = try await brewInstaller(w, brew.service()).update(appAt: w.target, offer: offer(v2))
            try expectEqual(report.status, .installed, name); try expectEqual(report.note, UpdateInstaller.homebrewStaleNote, name)
            try expect(!brew.log.contains { $0.hasPrefix("upgrade") }, "\(name): \(brew.log)")
        }
    }
    check("homebrew: a failed record leaves the update installed with a note") {
        let w = try world(), brew = try FakeBrew(w, autoUpdates: false)
        try brew.write("upgrade.sh", "exit 1\n")
        let report = try await brewInstaller(w, brew.service()).update(appAt: w.target, offer: offer(v2))
        try expectEqual(report.note, UpdateInstaller.homebrewStaleNote); try expectEqual(try version(w.target), "2.0")
        try expectNoCopies(w)
    }
    check("homebrew: nothing is upgraded for another version, a pinned cask, another account, the switch off or no record") {
        let variants: [(String, (World) throws -> (FakeBrew, HomebrewService))] = [
            ("behind", { let b = try FakeBrew($0, cask: "1.5"); return (b, b.service()) }),
            ("ahead", { let b = try FakeBrew($0, cask: "3.0"); return (b, b.service()) }),
            ("already recorded", { let b = try FakeBrew($0, recorded: "2.0"); return (b, b.service()) }),
            ("pinned", { let b = try FakeBrew($0, pinned: true); return (b, b.service()) }),
            ("other owner", { let b = try FakeBrew($0); return (b, b.service(uid: geteuid() + 1)) }),
            ("switched off", { let b = try FakeBrew($0); return (b, b.service(on: false)) }),
            ("not from Homebrew", { let b = try FakeBrew($0); try FileManager.default.removeItem(atPath: b.prefix + "/Caskroom"); return (b, b.service()) })]
        for (name, make) in variants {
            let w = try world(), (brew, service) = try make(w)
            let report = try await brewInstaller(w, service).update(appAt: w.target, offer: offer(v2))
            try expectEqual(report.status, .installed, name); try expectEqual(report.note, nil, name)
            try expect(!brew.log.contains { $0.hasPrefix("upgrade") || $0.hasPrefix("fetch") }, "\(name): \(brew.log)")
            if ["other owner", "switched off", "not from Homebrew"].contains(name) { try expectEqual(brew.log, [], name) }
        }
    }
    check("homebrew: only a brew inside its own folder, owned by this account, is run") {
        let w = try world(), brew = try FakeBrew(w), me = geteuid()
        try expectEqual(HomebrewInstallation.find(prefix: brew.prefix, uid: me), .found(HomebrewInstallation.found(brew.prefix)))
        try expectEqual(HomebrewInstallation.find(prefix: brew.prefix, uid: me + 1), .otherOwner(prefix: brew.prefix))
        try expectEqual(HomebrewInstallation.find(prefix: brew.prefix, uid: 0), .otherOwner(prefix: brew.prefix))
        try expectEqual(HomebrewInstallation.find(prefix: w.box.root + "/none", uid: me), .notInstalled)
        chmod(brew.prefix + "/bin/brew", 0o757)
        try expectEqual(HomebrewInstallation.find(prefix: brew.prefix, uid: me), .notInstalled)
        chmod(brew.prefix + "/bin/brew", 0o755)
        try FileManager.default.moveItem(atPath: brew.prefix + "/bin/brew", toPath: w.box.root + "/outside")
        try FileManager.default.createSymbolicLink(atPath: brew.prefix + "/bin/brew", withDestinationPath: w.box.root + "/outside")
        try expectEqual(HomebrewInstallation.find(prefix: brew.prefix, uid: me), .notInstalled)
        if RealStateTripwire.isActive { try expectEqual(HomebrewService().search(), .notInstalled) }
    }
    check("homebrew packages: the outdated list is read, and only named packages are upgraded") {
        let w = try world(), brew = try FakeBrew(w), service = brew.service()
        try brew.write("outdated", #"{"formulae":[{"name":"git","installed_versions":["2.50","2.51"],"current_version":"2.52","pinned":false},{"name":"--force","installed_versions":["1"],"current_version":"2","pinned":false},{"name":"someone/tap/tool","installed_versions":["1"],"current_version":"2","pinned":true}],"casks":[]}"#)
        let packages = try await service.outdatedPackages()
        try expectEqual(packages, [HomebrewPackage(name: "git", installedVersion: "2.51", latestVersion: "2.52"),
                                   HomebrewPackage(name: "someone/tap/tool", installedVersion: "1", latestVersion: "2", isPinned: true)])
        try await service.upgradePackages(["git"])
        try expectEqual(brew.log, ["update --quiet", "outdated --json=v2 --formula", "upgrade --formula git"])
        for names in [["--force"], ["git", "a b"], [], ["../x"]] {
            do { try await service.upgradePackages(names); throw CheckFailure(description: "\(names) accepted") } catch is HomebrewFailure {}
        }
        try expectEqual(brew.log.count, 3)
        try brew.write("outdated", "not json")
        do { _ = try await service.outdatedPackages(); throw CheckFailure(description: "bad answer accepted") } catch is HomebrewFailure {}
        do { _ = try await brew.service(uid: geteuid() + 1).outdatedPackages(); throw CheckFailure(description: "other owner accepted") }
        catch let failure as HomebrewFailure { try expectEqual(failure, .otherOwner) }
    }
}

private extension HomebrewInstallation {
    static func found(_ prefix: String) -> HomebrewInstallation { HomebrewInstallation(prefix: prefix, brew: prefix + "/bin/brew") }
}
