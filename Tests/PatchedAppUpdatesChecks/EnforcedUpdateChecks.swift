import Foundation
import UpdateSources
import UpdateInstaller
import PatchedShell
@_spi(Testing) import PatchedClient

// Enforced updates for open apps: deferrals counted per update, a fresh count for a new version, the question only for
// what the automatic run would install, the final countdown (paused while nobody is there) ending in the ordinary quit,
// update and reopen, an app that will not quit left running, the managed keys and their fail-safe, and no change at
// all while it is off. Everything is a fake: clock, timers, presence, running apps, preferences and installer.

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "GMT")!
    return calendar
}()
/// 2026-12-<day> at hour:minute GMT.
private func on(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    utc.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private struct Managed: ManagedPreferenceReading {
    var forced: [String: Any] = [:]
    func isForced(_ key: String) -> Bool { forced[key] != nil }
    func forcedValue(forKey key: String) -> Any? { forced[key] }
}

@MainActor private final class FakePresence: UserPresenceSourcing {
    /// The screen unlocked and awake.
    var present: Bool
    /// Seconds since the last keyboard or mouse input.
    var idle: TimeInterval = 0
    private var handler: (@MainActor () -> Void)?
    init(present: Bool) { self.present = present }
    var screenAvailable: Bool { present }
    var idleTime: TimeInterval { idle }
    private final class Token: CancellableToken { var onCancel: () -> Void = {}; func cancel() { onCancel() } }
    func observe(_ handler: @escaping @MainActor () -> Void) -> any CancellableToken {
        self.handler = handler
        let token = Token(); token.onCancel = { [weak self] in self?.handler = nil }; return token
    }
    /// Locks or unlocks the screen (or puts the Mac to sleep and wakes it).
    func set(_ present: Bool) { self.present = present; handler?() }
}

/// Which apps are running, and which ones stay open when asked to quit (an unsaved document).
private final class RunningSet: @unchecked Sendable {
    private let lock = NSLock()
    private var open: Set<String>
    private let stubborn: Set<String>
    init(open: Set<String>, stubborn: Set<String>) { self.open = open; self.stubborn = stubborn }
    func isOpen(_ name: String) -> Bool { lock.withLock { open.contains(name) } }
    func close(_ name: String) { _ = lock.withLock { open.remove(name) } }
    /// The polite quit: a stubborn app stays open. There is no other way to quit.
    func askToQuit(_ name: String) -> Bool {
        lock.withLock {
            if stubborn.contains(name) { return false }
            open.remove(name); return true
        }
    }
}

/// Apps named "Held…" are open and another app holds one of their helpers. `seenByEnforcement` false hides that from
/// the question (a holder that appeared after it was asked), so the installer's own refusal is what happens.
private final class HeldSet: @unchecked Sendable {
    private let lock = NSLock()
    private var held: Set<String> = []
    private var seen = true
    func set(_ names: Set<String>, seenByEnforcement: Bool = true) { lock.withLock { held = names; seen = seenByEnforcement } }
    func isHeld(_ name: String) -> Bool { lock.withLock { held.contains(name) } }
    func isSeen(_ name: String) -> Bool { lock.withLock { seen && held.contains(name) } }
}

@MainActor private final class EnforcedSummaries: UpdateSummaryNotifying {
    var automatic: [UpdateAllSummary] = []
    var runIDs: [UUID?] = []
    func notify(summary: UpdateAllSummary) {}
    func notify(automaticSummary: UpdateAllSummary) { automatic.append(automaticSummary) }
    func notify(automaticSummary: UpdateAllSummary, historyRunID: UUID?) { automatic.append(automaticSummary); runIDs.append(historyRunID) }
}

@MainActor private struct EnforcedRig {
    let rig: Rig
    let enforced: EnforcedUpdates
    let presence: FakePresence
    let ticks: FakeTimer
    let running: RunningSet
    let held: HeldSet
    let settings: AutomaticUpdateSettings
    let store: MemoryAutomaticUpdateStore
    let summaries: EnforcedSummaries
    let history: MemoryHistoryStore

    var prompt: EnforcedUpdatePrompt? { enforced.prompt }
    func record(_ name: String) -> OpenAppDeferralRecord? {
        store.openAppRecords.first { EnforcedUpdatesPath.of($0.key) == "/Fake/\(name).app" }?.value
    }
    /// The installer events: "update <name> quit=<bool>".
    var installs: [String] { updateEvents(rig.installer) }
    /// Fires the countdown's one-second timer `count` times, a second apart on the fake clock.
    func tick(_ count: Int) async throws {
        for _ in 0..<count {
            guard let token = ticks.active.first(where: { $0.delay == EnforcedUpdates.tickInterval }) else { break }
            rig.clock.advance(EnforcedUpdates.tickInterval)
            token.fired = true; token.fire()
        }
        await rig.settle()
    }
    /// The same, without waiting for anything the last tick started.
    func tickWithoutSettling(_ count: Int) async throws {
        for _ in 0..<count {
            guard let token = ticks.active.first(where: { $0.delay == EnforcedUpdates.tickInterval }) else { break }
            rig.clock.advance(EnforcedUpdates.tickInterval)
            token.fired = true; token.fire()
        }
    }
    /// The next day's automatic run at 02:00 (the 3-hour timer, then the check it starts).
    func nextDay(_ day: Int) async throws {
        rig.clock.date = on(day, 2, 0)
        try rig.timer.fireActive(); await rig.settle()
    }
    /// A later check the same day, 3 hours on.
    func laterCheck() async throws {
        rig.clock.advance(UpdateCheckScheduler.interval)
        try rig.timer.fireActive(); await rig.settle()
    }
}

private enum EnforcedUpdatesPath {
    static func of(_ key: String) -> String { String(key.split(separator: "\u{1F}", omittingEmptySubsequences: false).first ?? "") }
}

/// Apps named "Open…" or "Stubborn…" are running. An install while one runs is refused as open unless Patched was
/// allowed to quit it; then it is asked politely, and a stubborn one stays open.
@MainActor private func enforcedRig(_ outcomes: [AppCheckOutcome], deferrals: Int = 2, countdown: Int = 10, enabled: Bool = true,
                                    managed: [String: Any] = [:], present: Bool = true, now: Date = on(11, 2, 0),
                                    packageUpdates: Bool = false,
                                    configure: ((FakeInstaller) -> Void)? = nil) -> EnforcedRig {
    let store = MemoryAutomaticUpdateStore()
    store.enabled = enabled; store.openAppDeferrals = deferrals; store.openAppCountdownMinutes = countdown
    let settings = AutomaticUpdateSettings(store: store, managed: ManagedPreferences(reader: Managed(forced: managed)))
    let names = outcomes.map(\.app.name)
    let running = RunningSet(open: Set(names.filter { $0.hasPrefix("Open") || $0.hasPrefix("Stubborn") || $0.hasPrefix("Held") }),
                             stubborn: Set(names.filter { $0.hasPrefix("Stubborn") }))
    let held = HeldSet()
    let installer = FakeInstaller()
    installer.updateHandler = { outcome, quit in
        let name = outcome.app.name
        if running.isOpen(name) {
            guard quit else { throw InstallRefusal.appRunning("\(name) is running") }
            // Another app holds a helper: with quitting allowed, refused before anything is asked to quit.
            if held.isHeld(name) {
                throw InstallRefusal.heldByOtherApp(HeldRefusalDetail.make(name: name, helper: "Contents/Helpers/chrome-native-host (pid 4321)",
                                                                           parentApp: "Google Chrome"))
            }
            guard running.askToQuit(name) else { throw InstallRefusal.appWouldNotQuit("\(name) is still running after 30 s") }
        }
        var to = "?"
        if case .updateAvailable(let offer) = outcome.result { to = offer.displayVersion }
        return AppUpdateReport(status: "installed", fromVersion: "1.0", toVersion: to, backupFolder: "/b")
    }
    configure?(installer)
    let presence = FakePresence(present: present), ticks = FakeTimer(), summaries = EnforcedSummaries()
    let rig = Rig(outcomes, installer: installer, packageUpdates: packageUpdates, automatic: settings, summaryNotifier: summaries,
                  calendar: utc, enforcement: { controller, now in
                      EnforcedUpdates(controller: controller, settings: settings, presence: presence, timer: ticks, now: now,
                                      isOpen: { path, _ in running.isOpen(((path as NSString).lastPathComponent as NSString).deletingPathExtension) },
                                      isHeld: { path in held.isSeen(((path as NSString).lastPathComponent as NSString).deletingPathExtension) },
                                      summaryNotifier: summaries)
                  })
    let history = MemoryHistoryStore()
    rig.controller.history = history
    rig.clock.date = now
    return EnforcedRig(rig: rig, enforced: rig.enforcement!, presence: presence, ticks: ticks, running: running, held: held, settings: settings,
                       store: store, summaries: summaries, history: history)
}

private func available(_ name: String, _ version: String = "2.0") -> AppCheckOutcome {
    outcome(app(name), .updateAvailable(offer(version)))
}

@MainActor func registerEnforcedUpdateChecks() {
    check("enforced: off by default, unavailable while automatic updates are off, and when off open apps are skipped exactly as before") {
        let fresh = AutomaticUpdateSettings(store: MemoryAutomaticUpdateStore(), managed: ManagedPreferences(reader: Managed()))
        try expect(fresh.openAppDeferrals == 0 && !fresh.enforcesOpenApps && fresh.openAppCountdownMinutes == 10, "not off by default")
        // Automatic updates off: the setting cannot be turned on, and a stored value does nothing.
        let store = MemoryAutomaticUpdateStore()
        store.openAppDeferrals = 3
        let off = AutomaticUpdateSettings(store: store, managed: ManagedPreferences(reader: Managed()))
        try expect(!off.enforcesOpenApps && !off.canChangeOpenAppDeferrals && !off.canChangeOpenAppCountdown, "available while automatic updates are off")
        off.setOpenAppDeferrals(5)
        try expect(store.openAppDeferrals == 3, "changed while automatic updates are off")
        // Turned on with automatic updates: the user can choose, within range only.
        off.setEnabled(true)
        try expect(off.enforcesOpenApps && off.canChangeOpenAppDeferrals, "not available once automatic updates are on")
        off.setOpenAppDeferrals(11); off.setOpenAppDeferrals(-1)
        try expect(store.openAppDeferrals == 3, "an out-of-range value was stored")
        off.setOpenAppDeferrals(0)
        try expect(!off.enforcesOpenApps && !off.canChangeOpenAppCountdown, "0 should turn it off")

        // 0, and automatic updates off with a value set: the run behaves exactly as today.
        for (deferrals, enabled) in [(0, true), (3, false)] {
            let e = enforcedRig([available("Alpha"), available("OpenOne"), available("OpenTwo")], deferrals: deferrals, enabled: enabled)
            e.rig.scheduler.start(); await e.rig.settle()
            try expect(!e.installs.contains { $0.hasSuffix("quit=true") }, "\(deferrals): an app was quit: \(e.installs)")
            try expect(e.prompt == nil && e.store.openAppRecords.isEmpty && e.ticks.all.isEmpty, "\(deferrals): enforcement acted while off")
            if enabled {
                let summary = try e.summaries.automatic.first.unwrap()
                try expect(summary == UpdateAllSummary(updated: 1, failed: 0, skippedOpen: 2, needsAdmin: 0,
                                                       openPaths: ["/Fake/OpenOne.app", "/Fake/OpenTwo.app"]), "summary: \(summary)")
                try expect(summary.text == "Updated 1 app; 2 skipped because they are open", "text: \(summary.text)")
                let items = try e.history.runs().first.unwrap().items
                try expect(items.allSatisfy { $0.enforcement == nil }, "history marked items while off: \(items)")
            } else {
                try e.rig.noInstallerActivity()
            }
            // A later check asks nothing.
            try await e.laterCheck()
            try expect(e.prompt == nil, "asked while off")
        }
    }

    check("enforced: one question per update per automatic run; Not Now uses one deferral and it comes back only at the next run") {
        let e = enforcedRig([available("Alpha"), available("OpenOne")], deferrals: 2)
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.installs == ["update Alpha quit=false", "update OpenOne quit=false"], "the run: \(e.installs)")
        let summary = try e.summaries.automatic.first.unwrap()
        try expect(summary.waitingToQuit == 1 && summary.text == "Updated 1 app; 1 open, Patched will ask you to quit it", "summary: \(summary.text)")
        let first = try e.prompt.unwrap()
        try expect(first.message == "OpenOne needs to quit to update." && first.notNowTitle == "Not Now (2 left)" && !first.isFinal,
                   "question: \(first.message) \(first.notNowTitle)")
        try expect(e.record("OpenOne") == OpenAppDeferralRecord(used: 0, waiting: true), "record: \(String(describing: e.record("OpenOne")))")
        // The run's history line says it is waiting.
        let waitingItem = try e.history.runs().first.unwrap().items.first { $0.name == "OpenOne" }.unwrap()
        try expect(waitingItem.enforcement == .waiting && waitingItem.result == .skippedOpen, "waiting item: \(waitingItem)")
        e.enforced.notNow()
        try expect(e.prompt == nil && e.record("OpenOne") == OpenAppDeferralRecord(used: 1, waiting: false), "after Not Now: \(String(describing: e.record("OpenOne")))")
        let deferral = try e.history.runs().first.unwrap()
        try expect(deferral.trigger == .scheduled && deferral.items.first?.enforcement == .deferred
                   && deferral.items.first?.reason == "Not Now. 1 deferral left." && deferral.summary == "1 deferred",
                   "deferral history: \(deferral.summary) \(deferral.items)")
        // Later checks the same day ask nothing.
        try await e.laterCheck(); try await e.laterCheck()
        try expect(e.prompt == nil, "asked again the same day")
        // The next day's run asks again, with one fewer left.
        try await e.nextDay(12)
        try expect(e.prompt?.notNowTitle == "Not Now (1 left)", "day 2: \(String(describing: e.prompt?.notNowTitle))")
        e.enforced.notNow()
        try expect(e.record("OpenOne")?.used == 2, "day 2 count: \(String(describing: e.record("OpenOne")))")
        // Day 3: no deferrals left, the final countdown, with no Not Now.
        try await e.nextDay(13)
        let last = try e.prompt.unwrap()
        try expect(last.isFinal && last.message == "OpenOne will quit in 10:00 to update.", "final: \(last.message)")
        e.enforced.notNow()
        try expect(e.prompt?.isFinal == true && e.record("OpenOne")?.used == 2, "Not Now worked in the final countdown")
        try expect(!e.installs.contains { $0.hasSuffix("quit=true") }, "quit before the countdown ended: \(e.installs)")
    }

    check("enforced: a question left unanswered until the next run counts as Not Now") {
        let e = enforcedRig([available("OpenOne")], deferrals: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.prompt?.notNowTitle == "Not Now (1 left)", "no question")
        // The user is there with it on screen (input after it appeared), and does not answer.
        try await e.tick(2)
        try await e.nextDay(12)
        try expect(e.prompt?.isFinal == true && e.record("OpenOne")?.used == 1, "ignoring the window avoided the countdown: \(String(describing: e.record("OpenOne")))")
        let deferral = try e.history.runs().first { $0.count(.deferred) == 1 }.unwrap()
        try expect(deferral.items.first?.reason?.hasPrefix("No answer by the next automatic run") == true, "history: \(deferral.items)")
    }

    check("enforced: a question nobody saw uses no deferral and is asked again with the same count") {
        let e = enforcedRig([available("OpenOne")], deferrals: 2)
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.prompt?.notNowTitle == "Not Now (2 left)", "no question")
        // The user walks away at once: the screen locks before any input.
        e.presence.set(false)
        try await e.tick(600)
        e.presence.set(true)
        try await e.nextDay(12)
        try expect(e.prompt?.notNowTitle == "Not Now (2 left)" && e.record("OpenOne")?.used == 0,
                   "an unseen question used a deferral: \(String(describing: e.prompt?.notNowTitle)) \(String(describing: e.record("OpenOne")))")
        try expect(e.history.runs().allSatisfy { $0.count(.deferred) == 0 }, "a deferral was recorded")
        // Screen available but no input since it appeared also counts as unseen.
        let idle = enforcedRig([available("OpenOne")], deferrals: 2)
        idle.presence.idle = 200
        idle.rig.scheduler.start(); await idle.rig.settle()
        try expect(idle.prompt != nil, "not shown to someone idle under 5 minutes")
        try await idle.tick(30)
        idle.presence.idle = 0
        try await idle.nextDay(12)
        try expect(idle.record("OpenOne")?.used == 0, "a question with no input after it appeared used a deferral")
    }

    check("enforced: the final countdown needs recent input to run, and pauses when the user stops using the Mac") {
        let e = enforcedRig([available("OpenOne")], deferrals: 1, countdown: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        e.presence.idle = 120
        try await e.nextDay(12)
        try expect(e.prompt?.isFinal == true, "no final question for someone idle 2 minutes")
        try await e.tick(300)
        try expect(e.prompt?.countdownText == "1:00", "counted down with no recent input: \(String(describing: e.prompt?.countdownText))")
        e.presence.idle = 0
        try await e.tick(20)
        try expect(e.prompt?.countdownText == "0:40", "did not run with recent input: \(String(describing: e.prompt?.countdownText))")
        // The user walks away with the screen still unlocked: it stops within the idle limit, never reaching zero.
        e.presence.idle = 61
        try await e.tick(300)
        try expect(e.prompt?.countdownText == "0:40" && !e.installs.contains { $0.hasSuffix("quit=true") }, "ran with nobody using the Mac")
        // A dark wake (screen not available) never counts either.
        e.presence.idle = 0; e.presence.present = false
        try await e.tick(300)
        try expect(e.prompt?.countdownText == "0:40", "ran with the screen asleep")
    }

    check("enforced: a zero that waits for a busy Patched goes back to a short countdown when the user leaves or the wait is long") {
        @MainActor func atZeroWhileBusy() async throws -> (EnforcedRig, Gate) {
            let e = enforcedRig([available("OpenOne")], deferrals: 1, countdown: 2)
            e.rig.scheduler.start(); await e.rig.settle()
            e.enforced.notNow()
            try await e.nextDay(12)
            try await e.tick(119)
            let gate = e.rig.hold()
            e.rig.controller.check()
            try expect(e.rig.controller.phase == .checking, "the check did not start")
            try await e.tickWithoutSettling(1)
            try expect(e.prompt?.updating == true && !e.installs.contains { $0.hasSuffix("quit=true") }, "did not wait for the check")
            return (e, gate)
        }
        @MainActor func retry(_ e: EnforcedRig) throws {
            let token = try e.ticks.active.first { $0.delay == EnforcedUpdates.busyRetryDelay }.unwrap()
            token.fired = true; token.fire()
        }
        // Presence lost during the wait.
        do {
            let (e, gate) = try await atZeroWhileBusy()
            e.presence.set(false)
            e.rig.clock.advance(EnforcedUpdates.busyRetryDelay)
            try retry(e)
            try expect(e.prompt?.updating == false && e.prompt?.countdownText == "1:00", "stayed at zero: \(String(describing: e.prompt))")
            gate.open(); await e.rig.settle()
            try await e.tick(200)
            try expect(!e.installs.contains { $0.hasSuffix("quit=true") }, "quit with nobody there")
            e.presence.set(true)
            try await e.tick(60)
            try expect(e.installs.last == "update OpenOne quit=true", "did not finish once back: \(e.installs)")
        }
        // A long wait with the user there.
        do {
            let (e, gate) = try await atZeroWhileBusy()
            e.rig.clock.advance(11)
            try retry(e)
            try expect(e.prompt?.updating == false && e.prompt?.countdownText == "1:00", "stayed at zero after a long wait")
            gate.open(); await e.rig.settle()
            try await e.tick(60)
            try expect(e.installs.last == "update OpenOne quit=true", "did not finish: \(e.installs)")
        }
        // Enforcement, or automatic updates, turned off while the retry is pending: nothing is quit.
        for turnOff in [{ (s: AutomaticUpdateSettings) in s.setOpenAppDeferrals(0) }, { (s: AutomaticUpdateSettings) in s.setEnabled(false) }] {
            let (e, gate) = try await atZeroWhileBusy()
            turnOff(e.settings)
            e.rig.clock.advance(EnforcedUpdates.busyRetryDelay)
            try retry(e)
            gate.open(); await e.rig.settle()
            try await e.tick(120)
            try expect(e.prompt == nil && !e.installs.contains { $0.hasSuffix("quit=true") }, "quit after it was turned off: \(e.installs)")
        }
    }

    check("enforced: a question goes away when enforcement is turned off, and an app closed meanwhile is left to the normal run") {
        let e = enforcedRig([available("OpenOne")], deferrals: 2)
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.prompt != nil, "no question")
        e.settings.setOpenAppDeferrals(0)
        try await e.tick(1)
        try expect(e.prompt == nil, "the question stayed after enforcement was turned off")
        let a = enforcedRig([available("OpenOne")], deferrals: 2)
        a.rig.scheduler.start(); await a.rig.settle()
        a.settings.setEnabled(false)
        try await a.tick(1)
        try expect(a.prompt == nil, "the question stayed after automatic updates were turned off")
        // Two apps asked about; one is closed before Update Now. Only the open one goes through the enforced quit.
        let two = enforcedRig([available("OpenOne"), available("OpenTwo")], deferrals: 2)
        two.rig.scheduler.start(); await two.rig.settle()
        try expect(two.prompt?.detail.contains("Not Now puts off the update for every app listed.") == true, "detail: \(String(describing: two.prompt?.detail))")
        two.running.close("OpenTwo")
        two.enforced.updateNow(); await two.rig.settle()
        try expect(two.installs.filter { $0.hasSuffix("quit=true") } == ["update OpenOne quit=true"], "events: \(two.installs)")
        try expect(!two.installs.contains("update OpenTwo quit=true") && two.record("OpenTwo")?.waiting == false, "closed app: \(two.installs)")
        // The next run installs it normally.
        try await two.nextDay(12)
        try expect(two.installs.last == "update OpenTwo quit=false" && two.rig.controller.row(id: "/Fake/OpenTwo.app")?.status == .upToDate,
                   "the next run did not update the closed app: \(two.installs)")
    }

    check("enforced: History reads a version 1 file with and without the enforcement field") {
        let folder = NSTemporaryDirectory() + "patched-enforced-history-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let file = #"{"version":1,"runs":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","startedAt":"2026-12-04T02:00:00.000Z","finishedAt":"2026-12-04T02:01:00.000Z","trigger":"scheduled","appsChecked":2,"updatesFound":2,"outcome":"nothingInstalled","items":[{"name":"Old","result":"skippedOpen"},{"name":"New","result":"skippedOpen","enforcement":"deferred"}]}]}"#
        try Data(file.utf8).write(to: URL(fileURLWithPath: folder + "/history.json"))
        let store = FileHistoryStore(folder: { folder })
        let items = try store.runs().first.unwrap().items
        try expect(items.map(\.enforcement) == [nil, .deferred], "decoded: \(items)")
        // Written back, the field stays on the item that has it and is left out where it is nil; the version is unchanged.
        store.record(HistoryRun(startedAt: Date(), finishedAt: Date(), trigger: .scheduled, appsChecked: 1, updatesFound: 1,
                                items: [HistoryItem(name: "Plain", bundleID: nil, oldVersion: nil, newVersion: nil, result: .updated, reason: nil)]))
        let written = try String(contentsOfFile: folder + "/history.json", encoding: .utf8)
        try expect(written.hasPrefix(#"{"runs""#) && written.contains(#""version":1"#) && written.components(separatedBy: "enforcement").count == 2,
                   "written: \(written)")
    }

    check("enforced: deferrals belong to one update; a newer version starts a fresh count") {
        let e = enforcedRig([available("OpenOne", "2.0")], deferrals: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try expect(e.prompt?.isFinal == true, "the same update did not reach its countdown")
        // The developer ships 3.0 before the countdown is answered; Patched is reopened, say, and checks again.
        e.enforced.stop()
        e.rig.world["/Fake/OpenOne.app"] = available("OpenOne", "3.0")
        e.enforced.start()
        try await e.nextDay(13)
        let fresh = try e.prompt.unwrap()
        try expect(!fresh.isFinal && fresh.notNowTitle == "Not Now (1 left)", "a new version kept the old count: \(fresh.message)")
        try expect(e.store.openAppRecords.count == 1 && e.store.openAppRecords.keys.first?.contains("3.0") == true,
                   "the old version's record was kept: \(e.store.openAppRecords.keys)")
        // Two apps keep separate counts.
        let two = enforcedRig([available("OpenOne"), available("OpenTwo")], deferrals: 3)
        two.rig.scheduler.start(); await two.rig.settle()
        try expect(two.prompt?.message == "OpenOne and OpenTwo need to quit to update.", "one question for both: \(String(describing: two.prompt?.message))")
        two.enforced.notNow()
        try expect(two.record("OpenOne")?.used == 1 && two.record("OpenTwo")?.used == 1, "counts: \(two.store.openAppRecords)")
    }

    check("enforced: asks only about what the automatic run would install") {
        let patchedItself = app("OpenPatched", id: NoSourceReason.patchedBundleID)
        let ignored = AppCheckOutcome(app: app("OpenHidden", id: "com.vendor.hidden"), teamID: nil, source: nil, lowConfidence: false,
                                      installable: false, result: .noSource, noSourceReason: .ignored)
        let e = enforcedRig([available("OpenPlain"), outcome(patchedItself, .updateAvailable(offer("9.0"))),
                             outcome(app("OpenPkg"), .updateAvailable(offer("2.0", format: .pkg))), storeOutcome(storeApp("OpenStore")),
                             available("OpenAdmin"), ignored, outcome(app("OpenLow"), .updateAvailable(offer("2.0")), low: true)],
                            deferrals: 1, packageUpdates: true, configure: { installer in
            let base = installer.updateHandler
            installer.updateHandler = { outcome, quit in
                if outcome.app.name == "OpenAdmin" { throw InstallRefusal.needsAdmin("root-owned") }
                return try await base(outcome, quit)
            }
        })
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.prompt?.apps.map(\.name) == ["OpenPlain"], "asked about: \(String(describing: e.prompt?.apps.map(\.name)))")
        // Even told directly that every app was open, it keeps to the automatic run's scope.
        e.enforced.stop(); e.enforced.start()
        e.enforced.automaticRunFinished(openPaths: e.rig.controller.rows.map(\.path))
        e.enforced.considerPrompt()
        try expect(e.prompt?.apps.map(\.name) == ["OpenPlain"], "out of scope: \(String(describing: e.prompt?.apps.map(\.name)))")
        try expect(Set(e.store.openAppRecords.keys.map(EnforcedUpdatesPath.of)) == ["/Fake/OpenPlain.app"], "records: \(e.store.openAppRecords.keys)")
        // Update Now installs only that app, with the polite quit.
        e.enforced.updateNow(); await e.rig.settle()
        try expect(e.installs.filter { $0.hasSuffix("quit=true") } == ["update OpenPlain quit=true"], "quit: \(e.installs)")
        try expect(e.rig.opener.nothingOpened && adminEvents(e.rig.installer).isEmpty, "opened something or passed admin consent")
    }

    check("enforced: the countdown reaching zero quits politely, updates and reopens through quitAndUpdate, and is recorded") {
        let e = enforcedRig([available("OpenOne"), available("OpenTwo")], deferrals: 1, countdown: 2)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        let final = try e.prompt.unwrap()
        try expect(final.isFinal && final.message == "OpenOne and OpenTwo will quit in 2:00 to update." && final.apps.count == 2,
                   "one countdown for both: \(final.message)")
        try await e.tick(60)
        try expect(e.prompt?.countdownText == "1:00", "after a minute: \(String(describing: e.prompt?.countdownText))")
        try expect(!e.installs.contains { $0.hasSuffix("quit=true") }, "quit early")
        try await e.tick(60)
        try expect(e.installs.suffix(2) == ["update OpenOne quit=true", "update OpenTwo quit=true"], "at zero: \(e.installs)")
        try expect(e.prompt == nil, "the question stayed up")
        let run = try e.history.runs().first.unwrap()
        try expect(run.trigger == .scheduled && run.items.allSatisfy { $0.enforcement == .quitAfterFinalDeferral && $0.reason == "Quit after the final deferral" },
                   "history: \(run.items)")
        try expect(run.summary == "2 updated, 2 quit after the final deferral", "summary: \(run.summary)")
        let summary = try e.summaries.automatic.last.unwrap()
        try expect(summary.quitAfterFinalDeferral == 2 && summary.updated == 2 && summary.text == "Updated 2 apps; 2 quit after the final deferral",
                   "summary: \(summary.text)")
        try expect(e.summaries.runIDs.last == run.id, "the summary does not point at its history run")
        try expect(e.rig.controller.rows.allSatisfy { $0.status == .upToDate }, "rows: \(e.rig.controller.rows.map(\.status))")
    }

    check("enforced: the countdown quits nothing while the organisation's app policies can't be read") {
        let e = enforcedRig([available("OpenOne")], deferrals: 1, countdown: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try expect(e.prompt?.isFinal == true, "no final question")
        e.rig.controller.readAppPolicies = { AppPolicies(policies: [], problems: [AppPolicies.unreadableText], unreadable: true) }
        try await e.tick(60)
        try expect(!e.installs.contains { $0.hasSuffix("quit=true") } && e.prompt == nil, "at zero: \(e.installs), \(String(describing: e.prompt))")
        // Nor is the question asked again until they can be read.
        try await e.laterCheck()
        try expect(e.prompt == nil, "asked while the policies can't be read")
        e.rig.controller.readAppPolicies = { .none }
        try await e.laterCheck()
        try expect(e.prompt?.isFinal == true, "not asked again once they could be read")
    }

    check("enforced: Update Now with deferrals left quits and updates at once, and is not a final-deferral quit") {
        let e = enforcedRig([available("OpenOne")], deferrals: 3)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.updateNow(); await e.rig.settle()
        try expect(e.installs.last == "update OpenOne quit=true", "events: \(e.installs)")
        let run = try e.history.runs().first.unwrap()
        try expect(run.trigger == .scheduled && run.items.first?.result == .updated && run.items.first?.enforcement == nil, "history: \(run.items)")
        try expect(e.summaries.automatic.last?.quitAfterFinalDeferral == 0, "counted as a final-deferral quit")
    }

    check("enforced: the countdown pauses while nobody is there and resumes, and never reaches zero locked") {
        let e = enforcedRig([available("OpenOne")], deferrals: 1, countdown: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try await e.tick(30)
        try expect(e.prompt?.countdownText == "0:30", "30 s in: \(String(describing: e.prompt?.countdownText))")
        e.presence.set(false)
        try await e.tick(600)
        try expect(e.prompt?.countdownText == "0:30" && !e.installs.contains { $0.hasSuffix("quit=true") },
                   "counted down while locked: \(String(describing: e.prompt?.countdownText)) \(e.installs)")
        // A long sleep with no notice at all takes at most a few seconds off.
        e.presence.present = true
        e.rig.clock.advance(3600)
        try await e.tick(1)
        try expect((e.prompt?.remaining ?? 0) >= 30 - EnforcedUpdates.maxTickStep - 1, "a jump of the clock counted: \(String(describing: e.prompt?.remaining))")
        e.presence.set(true)
        try await e.tick(40)
        try expect(e.installs.last == "update OpenOne quit=true" && e.prompt == nil, "did not finish after resuming: \(e.installs)")
    }

    check("enforced: nobody there at 02:00 records the update as waiting and asks only once someone is back") {
        let e = enforcedRig([available("OpenOne")], deferrals: 2, present: false)
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.prompt == nil && e.record("OpenOne")?.waiting == true, "asked with nobody there: \(String(describing: e.record("OpenOne")))")
        let item = try e.history.runs().first.unwrap().items.first.unwrap()
        try expect(item.enforcement == .waiting && item.reason == "OpenOne is open. Patched will ask you to quit it so it can update.",
                   "history: \(item)")
        try await e.laterCheck()
        try expect(e.prompt == nil, "asked at a check with nobody there")
        e.presence.set(true)
        try expect(e.prompt == nil, "asked on unlock before a check")
        try await e.laterCheck()
        try expect(e.prompt?.notNowTitle == "Not Now (2 left)", "not asked at the first check once back")
        // An app closed meanwhile is not asked about; the next run installs it.
        let closed = enforcedRig([available("OpenOne")], deferrals: 2, present: false)
        closed.rig.scheduler.start(); await closed.rig.settle()
        closed.running.close("OpenOne")
        closed.presence.set(true)
        try await closed.laterCheck()
        try expect(closed.prompt == nil, "asked about an app that is no longer open")
    }

    check("enforced: an app that will not quit is left running and recorded, never forced; deferrals are not refunded") {
        let e = enforcedRig([available("StubbornDoc")], deferrals: 1, countdown: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try await e.tick(61)
        try expect(e.installs.last == "update StubbornDoc quit=true" && e.running.isOpen("StubbornDoc"), "events: \(e.installs)")
        let run = try e.history.runs().first.unwrap()
        let item = try run.items.first.unwrap()
        try expect(item.enforcement == .couldNotQuit && item.result == .skippedOpen && item.reason == "Couldn't quit, app is waiting for you"
                   && item.resultText == "Couldn't quit", "history: \(item)")
        try expect(run.summary == "1 couldn't quit, waiting for you" && !run.hasFailures, "run summary: \(run.summary)")
        let summary = try e.summaries.automatic.last.unwrap()
        try expect(summary.couldNotQuit == 1 && summary.failed == 0 && summary.text == "Updated 0 apps; 1 couldn't quit and is waiting for you",
                   "summary: \(summary.text)")
        try expect(e.record("StubbornDoc") == OpenAppDeferralRecord(used: 1, waiting: false), "record: \(String(describing: e.record("StubbornDoc")))")
        // Not asked again today; tried again at the next run, still with no deferrals left.
        try await e.tick(5); try await e.laterCheck()
        try expect(e.prompt == nil, "asked again the same day")
        try await e.nextDay(13)
        try expect(e.prompt?.isFinal == true, "the next run did not try again, or refunded a deferral")
    }

    check("enforced: an app another app holds open is never asked about; it stays waiting with no deferral used, and is asked once the holder is gone") {
        let e = enforcedRig([available("HeldDoc"), available("OpenOne")], deferrals: 2)
        e.held.set(["HeldDoc"])
        e.rig.scheduler.start(); await e.rig.settle()
        let first = try e.prompt.unwrap()
        try expect(first.apps.map(\.name) == ["OpenOne"] && first.message == "OpenOne needs to quit to update.", "question: \(first.message)")
        try expect(e.record("HeldDoc") == OpenAppDeferralRecord(used: 0, waiting: true), "record: \(String(describing: e.record("HeldDoc")))")
        e.enforced.notNow()
        try expect(e.prompt == nil, "a question was shown for a held app only: \(String(describing: e.prompt?.message))")
        try await e.laterCheck(); try await e.nextDay(12)
        try expect(e.prompt?.apps.map(\.name) == ["OpenOne"], "held app asked about: \(String(describing: e.prompt?.message))")
        e.enforced.notNow()
        try expect(!e.installs.contains { $0.hasSuffix("quit=true") }, "something was quit: \(e.installs)")
        try expect(e.record("HeldDoc") == OpenAppDeferralRecord(used: 0, waiting: true), "deferral used: \(String(describing: e.record("HeldDoc")))")
        // Only a held app: no question at all. Once the holder is gone it is asked.
        let only = enforcedRig([available("HeldDoc")], deferrals: 2)
        only.held.set(["HeldDoc"])
        only.rig.scheduler.start(); await only.rig.settle()
        try expect(only.prompt == nil && only.record("HeldDoc")?.waiting == true, "only held: \(String(describing: only.prompt?.message))")
        only.held.set([])
        try await only.laterCheck()
        try expect(only.prompt?.apps.map(\.name) == ["HeldDoc"], "not asked once free")
    }

    check("enforced: an app that becomes held before Update Now keeps waiting; the app updated with it stops waiting") {
        let e = enforcedRig([available("OpenA"), available("HeldB")], deferrals: 2)
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.prompt?.apps.map(\.name) == ["HeldB", "OpenA"], "question: \(String(describing: e.prompt?.apps.map(\.name)))")
        e.held.set(["HeldB"])
        e.enforced.updateNow(); await e.rig.settle()
        try expect(e.installs.contains("update OpenA quit=true") && !e.installs.contains("update HeldB quit=true"), "events: \(e.installs)")
        try expect(e.record("OpenA")?.waiting == false, "A still waiting: \(String(describing: e.record("OpenA")))")
        try expect(e.record("HeldB")?.waiting == true, "B stopped waiting: \(String(describing: e.record("HeldB")))")
    }

    check("enforced: the held check in the question runs at most every ten seconds") {
        let e = enforcedRig([available("HeldDoc"), available("OpenOne")], deferrals: 1, countdown: 10)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try expect(e.prompt?.apps.count == 2, "question: \(String(describing: e.prompt?.apps.map(\.name)))")
        try await e.tick(1)
        e.held.set(["HeldDoc"])
        try await e.tick(5)
        try expect(e.prompt?.apps.count == 2, "checked again within ten seconds")
        try await e.tick(6)
        try expect(e.prompt?.apps.map(\.name) == ["OpenOne"], "not checked after ten seconds: \(String(describing: e.prompt?.apps.map(\.name)))")
    }

    check("enforced: a holder that appears after the question is a skip, not a failure, with the plain text and no deferral refund") {
        let e = enforcedRig([available("HeldDoc")], deferrals: 1, countdown: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try expect(e.prompt?.isFinal == true, "no countdown")
        e.held.set(["HeldDoc"], seenByEnforcement: false)
        try await e.tick(61)
        try expect(e.installs.last == "update HeldDoc quit=true" && e.running.isOpen("HeldDoc"), "events: \(e.installs)")
        let run = try e.history.runs().first.unwrap()
        let item = try run.items.first.unwrap()
        let text = "Can't update HeldDoc while Google Chrome is using it (chrome-native-host). Quit Google Chrome, or restart your Mac, then try again."
        try expect(item.enforcement == .couldNotQuit && item.result == .skippedOpen && item.reason == text, "history: \(item)")
        try expect(item.detail == "held_by_other_app" && !run.hasFailures, "detail/failures: \(String(describing: item.detail))")
        let summary = try e.summaries.automatic.last.unwrap()
        try expect(summary.failed == 0 && summary.couldNotQuit == 1, "summary: \(summary.text)")
        try expect(e.record("HeldDoc") == OpenAppDeferralRecord(used: 1, waiting: false), "record: \(String(describing: e.record("HeldDoc")))")
    }

    check("enforced: a holder that appears during the final countdown takes the app out of it, and nothing is quit") {
        let e = enforcedRig([available("HeldDoc")], deferrals: 1, countdown: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try expect(e.prompt?.isFinal == true, "no countdown")
        e.held.set(["HeldDoc"])
        try await e.tick(2)
        try expect(e.prompt == nil && !e.installs.contains { $0.hasSuffix("quit=true") }, "still counting: \(e.installs)")
        try expect(e.record("HeldDoc") == OpenAppDeferralRecord(used: 1, waiting: true), "record: \(String(describing: e.record("HeldDoc")))")
    }

    check("enforced: Patched never force quits; the scheduler never calls quitAndUpdate, and the enforced path only in its scoped form") {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let files = (FileManager.default.enumerator(atPath: sources.path)?.allObjects as? [String]) ?? []
        for relative in files where relative.hasSuffix(".swift") {
            let text = try String(contentsOfFile: sources.path + "/" + relative, encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("forceTerminate") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                try expect(trimmed.hasPrefix("//") || trimmed.hasPrefix("///") || trimmed.hasPrefix("*"), "\(relative): \(trimmed)")
            }
        }
        let scheduler = try String(contentsOfFile: sources.path + "/PatchedClient/BackgroundUpdateChecks.swift", encoding: .utf8)
        try expect(!scheduler.contains("quitAndUpdate("), "the scheduler calls quitAndUpdate itself")
        let enforced = try String(contentsOfFile: sources.path + "/PatchedClient/EnforcedUpdates.swift", encoding: .utf8)
        let calls = enforced.components(separatedBy: "quitAndUpdate(").count - 1
        try expect(calls == 1 && enforced.contains("enforced: .init(keys: Set(open.map(\\.key)), finalPaths: finalPaths)"),
                   "EnforcedUpdates must call quitAndUpdate once, with the offers asked about: \(calls)")
    }

    check("enforced: managed keys lock the settings and drive the countdown") {
        let (s, store) = managedSettings([AutomaticUpdateSettings.openAppDeferralsKey: 3, AutomaticUpdateSettings.openAppCountdownKey: 5])
        try expect(s.openAppDeferrals == 3 && s.openAppCountdownMinutes == 5 && s.openAppDeferralsLocked && s.openAppCountdownLocked
                   && s.enforcesOpenApps && !s.openAppValueIgnored, "managed values not applied")
        try expect(!s.canChangeOpenAppDeferrals && !s.canChangeOpenAppCountdown, "a managed value can be changed")
        s.setOpenAppDeferrals(1); s.setOpenAppCountdownMinutes(30)
        try expect(s.openAppDeferrals == 3 && s.openAppCountdownMinutes == 5 && store.openAppDeferrals == 0, "the user changed a managed value")
        // Managed 0 is off and locked, whatever the user chose.
        let (zero, _) = managedSettings([AutomaticUpdateSettings.openAppDeferralsKey: 0], userDeferrals: 4)
        try expect(!zero.enforcesOpenApps && zero.openAppDeferralsLocked, "managed 0 did not turn it off")
        // Only the countdown managed: the user still chooses the deferrals.
        let (countdownOnly, own) = managedSettings([AutomaticUpdateSettings.openAppCountdownKey: 60], userDeferrals: 2)
        try expect(countdownOnly.enforcesOpenApps && !countdownOnly.openAppDeferralsLocked && countdownOnly.openAppCountdownLocked, "one key locked both")
        countdownOnly.setOpenAppDeferrals(5)
        try expect(own.openAppDeferrals == 5 && countdownOnly.openAppDeferrals == 5, "the unmanaged key could not be changed")
        // The managed countdown is the one that runs.
        let e = enforcedRig([available("OpenOne")], deferrals: 0, managed: [AutomaticUpdateSettings.openAppDeferralsKey: 1,
                                                                             AutomaticUpdateSettings.openAppCountdownKey: 3])
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try expect(e.prompt?.message == "OpenOne will quit in 3:00 to update.", "countdown: \(String(describing: e.prompt?.message))")
        try expect(AutomaticUpdateSettings.openAppDeferralsKey == "OpenAppDeferrals" && AutomaticUpdateSettings.openAppCountdownKey == "OpenAppCountdownMinutes",
                   "key names")
    }

    check("enforced: turning it off during the countdown ends it and quits nothing") {
        let e = enforcedRig([available("OpenOne")], deferrals: 1, countdown: 1)
        e.rig.scheduler.start(); await e.rig.settle()
        e.enforced.notNow()
        try await e.nextDay(12)
        try await e.tick(10)
        e.settings.setOpenAppDeferrals(0)
        try await e.tick(120)
        try expect(e.prompt == nil && !e.installs.contains { $0.hasSuffix("quit=true") }, "kept counting after it was turned off: \(e.installs)")
        // Automatic updates turned off has the same effect.
        let a = enforcedRig([available("OpenOne")], deferrals: 1, countdown: 1)
        a.rig.scheduler.start(); await a.rig.settle()
        a.enforced.notNow()
        try await a.nextDay(12)
        a.settings.setEnabled(false)
        try await a.tick(120)
        try expect(a.prompt == nil && !a.installs.contains { $0.hasSuffix("quit=true") }, "quit after automatic updates were turned off: \(a.installs)")
    }

    check("enforced: an invalid managed value fails safe by quitting nothing, and Settings says it was ignored") {
        let bad: [Any] = ["3", 11, -1, 3.5, true, false, [3], ["count": 3]]
        for value in bad {
            let (s, _) = managedSettings([AutomaticUpdateSettings.openAppDeferralsKey: value], userDeferrals: 3)
            try expect(!s.enforcesOpenApps && s.openAppValueIgnored && s.openAppDeferralsLocked && !s.canChangeOpenAppDeferrals,
                       "deferrals \(value) did not fail safe")
        }
        for value in ["10", 0, 61, 2.5, true] as [Any] {
            let (s, _) = managedSettings([AutomaticUpdateSettings.openAppCountdownKey: value], userDeferrals: 3)
            try expect(!s.enforcesOpenApps && s.openAppValueIgnored && s.openAppCountdownLocked, "countdown \(value) did not fail safe")
        }
        // A valid deferral count with an invalid countdown is still off.
        let (mixed, _) = managedSettings([AutomaticUpdateSettings.openAppDeferralsKey: 2, AutomaticUpdateSettings.openAppCountdownKey: "ten"])
        try expect(!mixed.enforcesOpenApps && mixed.openAppValueIgnored, "a valid key outweighed an invalid one")
        try expect(!mixed.managedValueIgnored, "the open app value was reported as an automatic-updates value")
        try expect(AutomaticUpdateSettings.openAppInvalidNote == "Your organisation set an open app value Patched could not use, so Patched never quits open apps to update them.",
                   "note: \(AutomaticUpdateSettings.openAppInvalidNote)")
        // And the run skips open apps as before.
        let e = enforcedRig([available("OpenOne")], deferrals: 3, managed: [AutomaticUpdateSettings.openAppDeferralsKey: "3"])
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.prompt == nil && e.store.openAppRecords.isEmpty && !e.installs.contains { $0.hasSuffix("quit=true") }, "acted on an invalid value")
        try expect(e.summaries.automatic.first?.text == "Updated 0 apps; 1 skipped because it is open", "summary: \(String(describing: e.summaries.automatic.first?.text))")
        // The integer reader itself.
        let reader = ManagedPreferences(reader: Managed(forced: ["n": 7, "f": 7.0, "b": true, "s": "7", "big": 1 << 40]))
        try expect(reader.integer("n", in: 0...10) == .value(7) && reader.integer("missing", in: 0...10) == .notManaged
                   && reader.integer("f", in: 0...10) == .invalid && reader.integer("b", in: 0...10) == .invalid
                   && reader.integer("s", in: 0...10) == .invalid && reader.integer("big", in: 0...10) == .invalid, "integer reader")
    }

    check("enforced: keyboard and VoiceOver wording, Escape only with Not Now, and the menu item only while a question shows") {
        func prompt(left: Int, remaining: TimeInterval = 600) -> EnforcedUpdatePrompt {
            EnforcedUpdatePrompt(apps: [.init(path: "/Fake/Firefox.app", name: "Firefox", key: "k")], deferralsLeft: left, remaining: remaining)
        }
        try expect(prompt(left: 2).canDefer && !prompt(left: 0).canDefer, "Escape rule")
        // The spoken countdown changes once a minute, not every second.
        try expect(prompt(left: 0, remaining: 600).accessibilityMessage == prompt(left: 0, remaining: 541).accessibilityMessage
                   && prompt(left: 0, remaining: 540).accessibilityMessage != prompt(left: 0, remaining: 541).accessibilityMessage,
                   "spoken countdown: \(prompt(left: 0, remaining: 600).accessibilityMessage)")
        try expect(prompt(left: 2).announcement == "Update question. Firefox needs to quit to update. Choose Show Update Question in the Patched menu to answer.",
                   "announcement: \(prompt(left: 2).announcement)")
        try expect(prompt(left: 0).announcement.hasPrefix("Final warning. Firefox will quit in about 10 min to update."), "final: \(prompt(left: 0).announcement)")
        for text in [prompt(left: 2).announcement, prompt(left: 0).announcement, EnforcedUpdatePrompt.showQuestionTitle] {
            try expect(!text.contains("\u{2014}") && !text.contains("\u{2013}") && !text.contains(" - "), "a dash in \(text)")
        }
        let e = enforcedRig([available("Alpha"), available("OpenOne")], deferrals: 2)
        let session = NativeClientSession(navigation: ShellNavigation(destination: .updates), appUpdates: e.rig.controller, enforcedUpdates: e.enforced)
        try expect(!session.menuItems.contains { $0.action == .showUpdateQuestion }, "menu item with no question")
        e.rig.scheduler.start(); await e.rig.settle()
        try expect(e.prompt != nil, "no question")
        let item = try session.menuItems.first { $0.action == .showUpdateQuestion }.unwrap()
        try expect(item.title == "Show Update Question" && item.enabled, "menu item: \(item.title)")
        e.enforced.notNow()
        try expect(!session.menuItems.contains { $0.action == .showUpdateQuestion }, "menu item after the question was answered")
    }

    check("enforced: the question's words") {
        func prompt(_ names: [String], left: Int, remaining: TimeInterval = 600) -> EnforcedUpdatePrompt {
            EnforcedUpdatePrompt(apps: names.map { .init(path: "/Fake/\($0).app", name: $0, key: $0) }, deferralsLeft: left, remaining: remaining)
        }
        try expect(prompt(["Google Chrome"], left: 2).message == "Google Chrome needs to quit to update.", "one")
        try expect(prompt(["Google Chrome"], left: 2).notNowTitle == "Not Now (2 left)", "not now")
        try expect(prompt(["Google Chrome", "Slack", "Zoom"], left: 1).message == "Google Chrome, Slack and Zoom need to quit to update.", "three")
        try expect(prompt(["Google Chrome"], left: 0).message == "Google Chrome will quit in 10:00 to update.", "final")
        try expect(prompt(["Google Chrome"], left: 0, remaining: 59.2).countdownText == "1:00" && prompt(["A"], left: 0, remaining: 0.4).countdownText == "0:01",
                   "countdown rounds up")
        try expect(EnforcedUpdatePrompt.updateNowTitle == "Update Now", "update now")
        for text in [prompt(["A"], left: 1).detail, prompt(["A", "B"], left: 0).detail, SettingsView.openAppsDetailText, SettingsView.openAppsNeedAutomaticText, SettingsView.automaticDetailText,
                     AutomaticUpdateSettings.openAppInvalidNote, OpenAppEnforcement.deferralTitle(3), OpenAppEnforcement.countdownTitle(1)] {
            try expect(!text.contains("\u{2014}") && !text.contains("\u{2013}") && !text.contains(" - "), "a dash in \(text)")
        }
        try expect(OpenAppEnforcement.deferralTitle(0) == "Off" && OpenAppEnforcement.deferralTitle(1) == "After Not Now once"
                   && OpenAppEnforcement.deferralTitle(2) == "After Not Now twice"
                   && OpenAppEnforcement.deferralTitle(3) == "After Not Now 3 times" && OpenAppEnforcement.countdownTitle(10) == "10 minutes", "titles")
    }
}

@MainActor private func managedSettings(_ managed: [String: Any], userDeferrals: Int = 0) -> (AutomaticUpdateSettings, MemoryAutomaticUpdateStore) {
    let store = MemoryAutomaticUpdateStore()
    store.enabled = true; store.openAppDeferrals = userDeferrals
    return (AutomaticUpdateSettings(store: store, managed: ManagedPreferences(reader: Managed(forced: managed))), store)
}
