import Foundation
import AppKit
import Combine
import SwiftUI
import CoreGraphics
import PatchedShell
import UpdateSources
import UpdateInstaller

// Enforced updates for open apps. Off by default, and only while automatic app updates are on. On shared Macs some
// apps are open almost all the time, so the automatic run skips them for ever. With this on, an open app the
// automatic run would have updated is asked about instead: "Google Chrome needs to quit to update." with Update Now
// and Not Now (N left). Each Not Now uses one deferral of that update; the question comes back at the next automatic
// run, never sooner. With no deferrals left the question becomes a final countdown, and at zero Patched asks the app
// to quit, updates it and reopens it, through the same `quitAndUpdate` path as a confirmed click.
//
// Rules this file keeps:
// - Never force quit. Quitting is the polite `NSRunningApplication.terminate()` of `RunningAppControlling.quit`. An app
//   that stays open (often to ask about unsaved work) is left running and recorded; deferrals are not refunded.
// - The automatic run's scope only (`AppUpdateRow.isAutomaticallyInstallable`): standard privilege .app swaps, never an
//   installer package, an admin app, an App Store app, a hidden app or Patched itself. Only the exact offer asked about
//   (`AvailableUpdate.key`) is installed.
// - Someone must be there (`UserPresenceSourcing`). No question is shown, and no countdown runs, while the screen is
//   locked, the Mac or its display is asleep, or nobody has touched the keyboard or mouse for a few minutes.
// - One question at a time, in Patched's own small window, never a notification.

/// The limits and defaults of enforced updates.
public enum OpenAppEnforcement {
    /// Deferrals allowed before the final countdown. 0 is off.
    public static let deferralRange = 0...10
    /// The final countdown, in minutes.
    public static let countdownRange = 1...60
    public static let defaultCountdownMinutes = 10
    /// The choices Settings offers. A managed value outside them is shown as well.
    public static let deferralChoices = [0, 1, 2, 3, 5, 10]
    public static let countdownChoices = [1, 5, 10, 15, 30, 60]

    /// "Off", "After Not Now once", "After Not Now twice", "After Not Now 3 times". Worded with the button's own name,
    /// so Settings says what the question's button does.
    public static func deferralTitle(_ value: Int) -> String {
        switch value {
        case 0: return String(localized: "Off")
        case 1: return String(localized: "After Not Now once")
        case 2: return String(localized: "After Not Now twice")
        default: return String(localized: "After Not Now \(value) times")
        }
    }

    /// "1 minute", "10 minutes".
    public static func countdownTitle(_ minutes: Int) -> String {
        minutes == 1 ? String(localized: "1 minute") : String(localized: "\(minutes) minutes")
    }
}

/// What Patched remembers about one pending update of an open app.
public struct OpenAppDeferralRecord: Codable, Equatable, Sendable {
    /// Not Now answers so far. Never refunded, even when an app later stays open.
    public var used: Int
    /// The last automatic run found the app open and the user has not been asked since. Cleared by an answer.
    public var waiting: Bool
    public init(used: Int = 0, waiting: Bool = false) { self.used = used; self.waiting = waiting }
}

// MARK: Presence

/// Whether someone is at this Mac. Behind a seam so the checks can fake it.
@MainActor public protocol UserPresenceSourcing: AnyObject {
    /// The screen is unlocked, this user's session is on the console, and the Mac and its display are awake.
    var screenAvailable: Bool { get }
    /// Seconds since the last keyboard or mouse input.
    var idleTime: TimeInterval { get }
    /// Called whenever presence may have changed (lock, unlock, sleep, wake, a switch of user).
    func observe(_ handler: @escaping @MainActor () -> Void) -> any CancellableToken
}

extension UserPresenceSourcing {
    /// Someone is there: the screen is available and they used the keyboard or mouse less than `idleLimit` ago.
    func isPresent(idleLimit: TimeInterval) -> Bool { screenAvailable && idleTime < idleLimit }
}

/// The real presence of the user at this Mac.
@MainActor public final class SystemUserPresence: UserPresenceSourcing {
    private var systemAsleep = false
    /// Set when the displays sleep and cleared only when they wake, so a dark wake (Power Nap, a network wake) that
    /// wakes the Mac without its display never counts as someone there.
    private var screensAsleep = false
    public init() {}

    public var screenAvailable: Bool {
        if systemAsleep || screensAsleep || CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return false }
        // No session dictionary (a login window, a remote session): nobody is at this screen.
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if (session["CGSSessionScreenIsLocked"] as? Bool) == true { return false }
        if let onConsole = session["kCGSSessionOnConsoleKey"] as? Bool, !onConsole { return false }
        return true
    }

    public var idleTime: TimeInterval {
        guard let anyInput = CGEventType(rawValue: ~0) else { return .infinity }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    public func observe(_ handler: @escaping @MainActor () -> Void) -> any CancellableToken {
        let token = PresenceObserverToken()
        let workspace = NSWorkspace.shared.notificationCenter
        let changes: [(Notification.Name, @MainActor (SystemUserPresence) -> Void)] = [
            (NSWorkspace.willSleepNotification, { $0.systemAsleep = true }),
            (NSWorkspace.didWakeNotification, { $0.systemAsleep = false }),
            (NSWorkspace.screensDidSleepNotification, { $0.screensAsleep = true }),
            (NSWorkspace.screensDidWakeNotification, { $0.screensAsleep = false }),
            (NSWorkspace.sessionDidResignActiveNotification, { _ in }),
            (NSWorkspace.sessionDidBecomeActiveNotification, { _ in })
        ]
        for (name, change) in changes {
            token.workspace.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { change(self) }
                    handler()
                }
            })
        }
        let distributed = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            token.distributed.append(distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handler() }
            })
        }
        return token
    }
}

@MainActor private final class PresenceObserverToken: CancellableToken {
    var workspace: [NSObjectProtocol] = []
    var distributed: [NSObjectProtocol] = []
    func cancel() {
        workspace.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        distributed.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        workspace = []; distributed = []
    }
}

// MARK: The question

/// The question on screen: the apps it names, and whether it is the final countdown.
public struct EnforcedUpdatePrompt: Equatable, Sendable {
    public struct App: Equatable, Sendable {
        public let path: String
        public let name: String
        /// `AvailableUpdate.key` of the offer asked about. Only this offer is installed.
        public let key: String
        @_spi(Testing) public init(path: String, name: String, key: String) { self.path = path; self.name = name; self.key = key }
    }
    public let apps: [App]
    /// Not Now answers left. 0: the final countdown, with no Not Now.
    public let deferralsLeft: Int
    /// The final countdown's time left, in seconds. Only counts down while someone is there.
    public internal(set) var remaining: TimeInterval
    /// Update Now was chosen, or the countdown reached zero: Patched is quitting and updating.
    public internal(set) var updating = false

    public var isFinal: Bool { deferralsLeft == 0 }

    @_spi(Testing) public init(apps: [App], deferralsLeft: Int, remaining: TimeInterval) {
        self.apps = apps; self.deferralsLeft = deferralsLeft; self.remaining = remaining
    }

    /// "Google Chrome", "Google Chrome and Slack", "Google Chrome, Slack and Zoom".
    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0, 1: return names.first ?? String(localized: "The app")
        case 2: return String(localized: "\(names[0]) and \(names[1])")
        default: return String(localized: "\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1])")
        }
    }

    /// "10:00", "0:59". Whole seconds, rounded up, so it never shows 0:00 before the end. Formatted for the user's
    /// locale rather than with a fixed pattern.
    public var countdownText: String {
        let seconds = max(0, Int(remaining.rounded(.up)))
        return Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))
    }

    /// "Google Chrome needs to quit to update." or, in the final countdown, "Google Chrome will quit in 10:00 to update."
    public var message: String {
        let names = Self.list(apps.map(\.name))
        if isFinal { return String(localized: "\(names) will quit in \(countdownText) to update.") }
        return apps.count == 1 ? String(localized: "\(names) needs to quit to update.") : String(localized: "\(names) need to quit to update.")
    }

    /// The line under the question.
    public var detail: String {
        if updating { return String(localized: "Updating…") }
        let base = apps.count == 1
            ? String(localized: "Save your work first. Patched asks the app to quit, updates it and opens it again.")
            : String(localized: "Save your work first. Patched asks the apps to quit, updates them and opens them again.")
        if isFinal { return base + " " + String(localized: "If an app asks about unsaved work, it stays open.") }
        // One Not Now answers for every app in the question.
        return apps.count == 1 ? base : base + " " + String(localized: "Not Now puts off the update for every app listed.")
    }

    /// Escape answers Not Now, so it does anything only while Not Now is offered. Never in the final countdown.
    public var canDefer: Bool { !isFinal && !updating }

    /// The question for VoiceOver. In the final countdown it names whole minutes only, so it changes once a minute
    /// at most and a screen reader does not repeat it every second.
    public var accessibilityMessage: String {
        let names = Self.list(apps.map(\.name))
        guard isFinal else { return message }
        let minutes = max(1, Int((remaining / 60).rounded(.up)))
        return String(localized: "\(names) will quit in about \(minutes) min to update.")
    }

    /// What VoiceOver is told once when a question first appears, and again when the final countdown starts. The
    /// window does not take keyboard focus by itself, so it also says how to answer from the keyboard.
    public var announcement: String {
        let lead = isFinal ? String(localized: "Final warning.") : String(localized: "Update question.")
        return lead + " " + accessibilityMessage + " " + String(localized: "Choose Show Update Question in the Patched menu to answer.")
    }

    public static let showQuestionTitle = String(localized: "Show Update Question")
    public static let updateNowTitle = String(localized: "Update Now")
    /// "Not Now (2 left)". Not offered in the final countdown.
    public var notNowTitle: String { String(localized: "Not Now (\(deferralsLeft) left)") }
}

// MARK: Coordinator

/// Turns the automatic run's open apps into one question at a time, counts deferrals per update and runs the final
/// countdown. All state that must survive a relaunch is in `AutomaticUpdateSettings.openAppRecords`.
@MainActor public final class EnforcedUpdates: ObservableObject {
    /// How often the countdown is updated.
    public static let tickInterval: TimeInterval = 1
    /// The most one tick may take off the countdown, so time asleep or locked without a notice never counts.
    @_spi(Testing) public static let maxTickStep: TimeInterval = 5
    /// How long to wait before trying again when Patched is busy (a check or another install) at Update Now or zero.
    @_spi(Testing) public static let busyRetryDelay: TimeInterval = 5
    /// A question is shown only to someone who used the keyboard or mouse less than this long ago.
    static let promptIdleLimit: TimeInterval = 5 * 60
    /// The final countdown only starts or runs while someone used the keyboard or mouse less than this long ago, so a
    /// short countdown cannot run out after they walked away.
    static let countdownIdleLimit: TimeInterval = 60
    /// How long a countdown that reached zero may wait for Patched to be free before it goes back to a short countdown.
    static let busyGrace: TimeInterval = 10
    /// The short countdown a stalled zero goes back to (or the configured countdown, when that is shorter).
    static let resumeCountdown: TimeInterval = 60
    /// Records kept at most, a bound on the stored state.
    static let maxRecords = 200
    /// How often the question looks again for apps another app has come to hold (it scans every process).
    static let heldCheckInterval: TimeInterval = 10

    @Published public private(set) var prompt: EnforcedUpdatePrompt?

    private let controller: AppUpdatesController
    private let settings: AutomaticUpdateSettings
    private let presence: any UserPresenceSourcing
    private let timer: any CheckTimerScheduling
    private let now: () -> Date
    /// Whether the app at this path (with this bundle ID) is running. Only an app still open is asked about.
    private let isOpen: @MainActor (String, String?) -> Bool
    /// Whether another app holds a helper of the app at this path open (Chrome's extension host inside Claude). Such an
    /// app is never asked about and never quit: quitting it could not make the update possible.
    private let isHeld: @MainActor (String) -> Bool
    private let summaryNotifier: (any UpdateSummaryNotifying)?
    private var presenceToken: (any CancellableToken)?
    private var tickToken: (any CancellableToken)?
    private var retryToken: (any CancellableToken)?
    private var lastTick: Date?
    /// When `tick` last looked for held apps.
    private var lastHeldCheck: Date?
    /// When the current question appeared, and whether the user has used the keyboard or mouse since then with the
    /// screen available. Only a question someone was there for counts as Not Now when left unanswered.
    private var shownAt: Date?
    private var seen = false
    /// When the countdown reached zero while Patched was busy.
    private var zeroAt: Date?
    public private(set) var started = false

    public init(controller: AppUpdatesController, settings: AutomaticUpdateSettings, presence: any UserPresenceSourcing,
                timer: any CheckTimerScheduling, now: @escaping () -> Date,
                isOpen: @escaping @MainActor (String, String?) -> Bool,
                isHeld: @escaping @MainActor (String) -> Bool = { _ in false },
                summaryNotifier: (any UpdateSummaryNotifying)? = nil) {
        self.controller = controller; self.settings = settings; self.presence = presence; self.timer = timer
        self.now = now; self.isOpen = isOpen; self.isHeld = isHeld; self.summaryNotifier = summaryNotifier
    }

    /// The real presence, timer and running apps. Nothing is observed until `start()`.
    static func system(controller: AppUpdatesController, settings: AutomaticUpdateSettings,
                       summaryNotifier: (any UpdateSummaryNotifying)?) -> EnforcedUpdates {
        EnforcedUpdates(controller: controller, settings: settings, presence: SystemUserPresence(), timer: SystemCheckTimer(),
                        now: { Date() },
                        isOpen: { path, bundleID in
                            guard let bundleID else { return false }
                            return !WorkspaceRunningApps().runningInstances(bundleID: bundleID, path: path).isEmpty
                        },
                        isHeld: { path in
                            let bundle = FileSafety.realPath(path) ?? path
                            let appPIDs = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
                                guard let url = app.bundleURL,
                                      (FileSafety.realPath(url.path) ?? url.standardizedFileURL.path) == bundle else { return nil }
                                return app.processIdentifier
                            })
                            return !BundleProcessScan.heldByAnotherApp(WorkspaceRunningApps().bundleProcesses(path: path),
                                                                       bundle: bundle, appPIDs: appPIDs).isEmpty
                        },
                        summaryNotifier: summaryNotifier)
    }

    /// Starts watching presence, so a countdown pauses and resumes. The scheduler calls it as it starts.
    public func start() {
        guard !started else { return }
        started = true
        presenceToken = presence.observe { [weak self] in self?.presenceChanged() }
    }

    public func stop() {
        started = false
        presenceToken?.cancel(); presenceToken = nil
        tickToken?.cancel(); tickToken = nil
        retryToken?.cancel(); retryToken = nil
        prompt = nil; zeroAt = nil
    }

    /// Takes the question off screen without answering it. Its updates stay waiting.
    private func dismiss() {
        tickToken?.cancel(); tickToken = nil
        retryToken?.cancel(); retryToken = nil
        prompt = nil; zeroAt = nil; lastHeldCheck = nil
    }

    // MARK: From the scheduler

    /// Today's automatic run is over and skipped `openPaths` because they were open. With enforcement on, each one's
    /// update is marked waiting, and records of updates no longer on offer are dropped. With it off, nothing changes.
    @_spi(Testing) public func automaticRunFinished(openPaths: [String]) {
        settings.refresh()
        guard settings.enforcesOpenApps else { return }
        // A question left unanswered until the next run counts as Not Now, so ignoring the window never avoids the
        // countdown, but only if someone was there to see it (input after it appeared). A question nobody saw is
        // taken down and asked again, with no deferral used. A final countdown already on screen carries on.
        if let prompt, !prompt.isFinal, !prompt.updating {
            if seen { useDeferral(prompt, unanswered: true) } else { dismiss() }
        }
        var records = settings.openAppRecords
        // A record goes only when its app is gone, is up to date, or offers a different update (a newer version starts
        // fresh). A failed check or any other passing state keeps the count, so no deferral is ever handed back.
        records = records.filter { key, _ in
            guard let row = controller.row(id: Self.path(ofKey: key)) else { return false }
            if row.status == .upToDate { return false }
            if row.status == .updateAvailable, controller.updateKey(of: row) != key { return false }
            return true
        }
        for path in openPaths {
            guard let row = controller.row(id: path), row.isAutomaticallyInstallable else { continue }
            records[controller.updateKey(of: row), default: OpenAppDeferralRecord()].waiting = true
        }
        if records.count > Self.maxRecords {
            let kept = records.sorted { ($0.value.waiting ? 0 : 1, $0.key) < ($1.value.waiting ? 0 : 1, $1.key) }.prefix(Self.maxRecords)
            records = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        if records != settings.openAppRecords { settings.openAppRecords = records }
    }

    /// Asks about waiting updates, if someone is there and nothing else is going on: after the automatic run, and at
    /// every later successful check. At most one question is on screen.
    @_spi(Testing) public func considerPrompt() {
        guard started, prompt == nil else { return }
        settings.refresh()
        guard settings.enforcesOpenApps, presence.isPresent(idleLimit: Self.promptIdleLimit),
              controller.phase == .idle, !controller.isWorking, !controller.readAppPolicies().unreadable else { return }
        let allowed = settings.openAppDeferrals
        let records = settings.openAppRecords
        let candidates: [(app: EnforcedUpdatePrompt.App, used: Int)] = controller.rows
            .filter(\.isAutomaticallyInstallable)
            .compactMap { row in
                let key = controller.updateKey(of: row)
                guard let record = records[key], record.waiting, isOpen(row.path, row.bundleID),
                      !isHeld(row.path) else { return nil }
                return (EnforcedUpdatePrompt.App(path: row.path, name: row.name, key: key), record.used)
            }
            .sorted { $0.app.name.localizedCaseInsensitiveCompare($1.app.name) == .orderedAscending }
        guard !candidates.isEmpty else { return }
        // Apps with no deferrals left get the countdown on their own; the others are asked once it is over.
        let final = candidates.filter { $0.used >= allowed }
        if !final.isEmpty {
            // Shown now; it only counts down while someone is using the Mac (see `tick`).
            prompt = EnforcedUpdatePrompt(apps: final.map(\.app), deferralsLeft: 0,
                                          remaining: TimeInterval(settings.openAppCountdownMinutes * 60))
        } else {
            let left = candidates.map { allowed - $0.used }.min() ?? 1
            prompt = EnforcedUpdatePrompt(apps: candidates.map(\.app), deferralsLeft: max(1, left), remaining: 0)
        }
        shownAt = now(); seen = false; zeroAt = nil; lastHeldCheck = nil
        lastTick = shownAt
        scheduleTick()
    }

    // MARK: Answers

    /// Not Now: one deferral used for each app asked about. The question comes back at the next automatic run.
    public func notNow() {
        guard let prompt, !prompt.isFinal, !prompt.updating else { return }
        useDeferral(prompt, unanswered: false)
        considerPrompt()
    }

    /// Uses one deferral for each app in `prompt` and records it in History.
    private func useDeferral(_ prompt: EnforcedUpdatePrompt, unanswered: Bool) {
        settings.refresh()
        let allowed = settings.openAppDeferrals
        var records = settings.openAppRecords
        var items: [HistoryItem] = []
        for app in prompt.apps {
            var record = records[app.key] ?? OpenAppDeferralRecord()
            record.used += 1; record.waiting = false
            records[app.key] = record
            let row = controller.row(id: app.path)
            items.append(HistoryItem(name: app.name, bundleID: row?.bundleID,
                                     oldVersion: row.map { $0.installedDisplayVersion ?? $0.installedVersion },
                                     newVersion: nil, result: .skippedOpen,
                                     reason: Self.deferralText(left: allowed - record.used, unanswered: unanswered),
                                     enforcement: .deferred))
        }
        settings.openAppRecords = records
        controller.recordEnforcedDeferrals(items)
        dismiss()
    }

    /// Update Now: quit, update and reopen now, whether or not deferrals are left.
    public func updateNow() {
        guard var prompt, !prompt.updating else { return }
        prompt.updating = true
        self.prompt = prompt
        tickToken?.cancel(); tickToken = nil
        startUpdating(userChose: true)
    }

    // MARK: Countdown

    private func scheduleTick() {
        tickToken?.cancel()
        tickToken = timer.schedule(after: Self.tickInterval) { [weak self] in self?.tick() }
    }

    /// Watches the question once a second. It goes away if enforcement (or automatic updates) is turned off. A plain
    /// question notes whether someone used the Mac since it appeared. The final countdown counts down only while
    /// someone is there and used the keyboard or mouse within the last minute; time asleep, locked or away never counts.
    private func tick() {
        guard started, var prompt, !prompt.updating else { return }
        settings.refresh()
        guard settings.enforcesOpenApps else { dismiss(); return }
        let time = now()
        let step = max(0, min(time.timeIntervalSince(lastTick ?? time), Self.maxTickStep))
        lastTick = time
        // An app another app has come to hold open is taken out of the question; with none left it goes away.
        // Its update stays waiting and it is asked about again once the holder is gone. No deferral is used.
        // The check scans every process, so it runs only every `heldCheckInterval`.
        if lastHeldCheck.map({ time.timeIntervalSince($0) >= Self.heldCheckInterval }) ?? true {
            lastHeldCheck = time
            let kept = prompt.apps.filter { !isHeld($0.path) }
            if kept.isEmpty { dismiss(); return }
            if kept.count < prompt.apps.count {
                prompt = EnforcedUpdatePrompt(apps: kept, deferralsLeft: prompt.deferralsLeft, remaining: prompt.remaining)
                self.prompt = prompt
            }
        }
        guard prompt.isFinal else {
            if let shownAt, presence.screenAvailable, presence.idleTime < time.timeIntervalSince(shownAt) { seen = true }
            scheduleTick()
            return
        }
        if presence.isPresent(idleLimit: Self.countdownIdleLimit) {
            prompt.remaining = max(0, prompt.remaining - step)
            if prompt.remaining <= 0 {
                prompt.updating = true
                self.prompt = prompt
                tickToken = nil
                zeroAt = time
                startUpdating(userChose: false)
                return
            }
            self.prompt = prompt
        }
        scheduleTick()
    }

    /// A countdown that reached zero but could not finish (Patched stayed busy, or the user left) goes back to a short
    /// countdown, which again needs someone there to reach zero.
    private func backToShortCountdown() {
        guard var prompt, prompt.isFinal else { dismiss(); return }
        prompt.updating = false
        prompt.remaining = min(Self.resumeCountdown, TimeInterval(settings.openAppCountdownMinutes * 60))
        self.prompt = prompt
        zeroAt = nil
        lastTick = now()
        scheduleTick()
    }

    /// Presence changed: time since the last tick is never counted, so a lock or sleep pauses the countdown exactly.
    private func presenceChanged() {
        lastTick = now()
    }

    // MARK: Quit and update

    /// Hands the apps asked about to `quitAndUpdate`, waiting while a check or another install runs.
    private func startUpdating(userChose: Bool) {
        retryToken?.cancel(); retryToken = nil
        guard started, let prompt, prompt.updating else { return }
        if !userChose {
            // The countdown never ends with nobody there, or after enforcement was turned off. A zero that waited too
            // long for Patched to be free, or that the user walked away from, becomes a short countdown again.
            settings.refresh()
            guard settings.enforcesOpenApps else { dismiss(); return }
            // As for an automatic run: nobody can tell which apps the organisation meant to hold.
            guard !controller.readAppPolicies().unreadable else { dismiss(); return }
            let waited = zeroAt.map { now().timeIntervalSince($0) } ?? 0
            guard presence.isPresent(idleLimit: Self.countdownIdleLimit), waited <= Self.busyGrace else { backToShortCountdown(); return }
        }
        guard controller.phase == .idle, !controller.isWorking else { retryLater(userChose: userChose); return }
        zeroAt = nil
        let heldApps = prompt.apps.filter { isHeld($0.path) }
        // A held app stays waiting (asked about again once the holder is gone); the others stop waiting.
        let keys = Set(prompt.apps.map(\.key)).subtracting(heldApps.map(\.key))
        // An app closed meanwhile is left to the next automatic run, which updates it without quitting anything.
        let heldPaths = Set(heldApps.map(\.path))
        let open = prompt.apps.filter { isOpen($0.path, controller.row(id: $0.path)?.bundleID) && !heldPaths.contains($0.path) }
        let finalPaths = prompt.isFinal ? Set(open.map(\.path)) : []
        let started = !open.isEmpty && controller.quitAndUpdate(paths: open.map(\.path),
                                               enforced: .init(keys: Set(open.map(\.key)), finalPaths: finalPaths)) { [weak self] summary in
            self?.finishedUpdating(keys: keys, summary: summary)
        }
        // Nothing left to do (updated another way, changed, or installing is blocked): the question is over.
        if !started { finishedUpdating(keys: keys, summary: nil) }
    }

    private func retryLater(userChose: Bool) {
        retryToken = timer.schedule(after: Self.busyRetryDelay) { [weak self] in self?.startUpdating(userChose: userChose) }
    }

    /// The quit and update is over. Whatever happened, these updates stop waiting: an app that stayed open is asked
    /// about again at the next automatic run, with no deferral given back. Any other waiting apps are asked next.
    private func finishedUpdating(keys: Set<String>, summary: UpdateAllSummary?) {
        var records = settings.openAppRecords
        for key in keys { records[key]?.waiting = false }
        if records != settings.openAppRecords { settings.openAppRecords = records }
        dismiss()
        if let summary {
            let run = controller.lastRun.flatMap { $0.trigger == .scheduled ? $0.id : nil }
            summaryNotifier?.notify(automaticSummary: summary, historyRunID: run)
        }
        // The run is still finishing: look again once it is over.
        retryToken = timer.schedule(after: Self.tickInterval) { [weak self] in self?.considerPrompt() }
    }

    // MARK: Words

    /// The history line for a Not Now.
    static func deferralText(left: Int, unanswered: Bool = false) -> String {
        if unanswered {
            switch left {
            case ...0: return String(localized: "No answer by the next automatic run, counted as Not Now. No deferrals left.")
            case 1: return String(localized: "No answer by the next automatic run, counted as Not Now. 1 deferral left.")
            default: return String(localized: "No answer by the next automatic run, counted as Not Now. \(left) deferrals left.")
            }
        }
        switch left {
        case ...0: return String(localized: "Not Now. No deferrals left, so next time it quits after a countdown.")
        case 1: return String(localized: "Not Now. 1 deferral left.")
        default: return String(localized: "Not Now. \(left) deferrals left.")
        }
    }

    static func path(ofKey key: String) -> String {
        String(key.split(separator: "\u{1F}", omittingEmptySubsequences: false).first ?? "")
    }
}

// MARK: Window

/// The question as a small view: the message, a line about saving work, and Update Now (with Not Now while deferrals
/// are left). In the final countdown the message itself shows the time left.
public struct EnforcedUpdatePromptView: View {
    @ObservedObject private var enforced: EnforcedUpdates
    public init(enforced: EnforcedUpdates) { self.enforced = enforced }

    public var body: some View {
        if let prompt = enforced.prompt {
            HStack(alignment: .top, spacing: 14) {
                PromptIconView()
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: prompt.message).font(.headline).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                        // The visible countdown ticks every second; the spoken text changes once a minute at most.
                        .accessibilityLabel(Text(verbatim: prompt.accessibilityMessage))
                        .accessibilityAddTraits(prompt.isFinal ? .updatesFrequently : [])
                    Text(verbatim: prompt.detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        if prompt.updating { ProgressView().controlSize(.small) }
                        Spacer(minLength: 8)
                        // Once the panel is key: Escape is Not Now (never in the final countdown), Return is Update Now.
                        if !prompt.isFinal {
                            Button(action: { enforced.notNow() }) { Text(verbatim: prompt.notNowTitle) }
                                .keyboardShortcut(.cancelAction)
                                .disabled(prompt.updating)
                        }
                        Button(action: { enforced.updateNow() }) { Text(verbatim: EnforcedUpdatePrompt.updateNowTitle) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(prompt.updating)
                    }
                }
            }
            .padding(20)
            .frame(width: 440, alignment: .leading)
            .brandAccent()
        }
    }
}

/// The app icon, as an alert shows it, or the brand mark when there is none.
private struct PromptIconView: View {
    var body: some View {
        if let icon = NSApp?.applicationIconImage {
            Image(nsImage: icon).resizable().frame(width: 44, height: 44).accessibilityHidden(true)
        } else {
            BrandMarkView(size: 44)
        }
    }
}

/// A panel that can take keyboard focus (reached with VoiceOver or brought forward from the menu) while still being
/// shown without activating Patched. It is key only when something in it needs the keyboard, so a stray click on its
/// background, or dragging it, never leaves Return waiting on Update Now.
final class EnforcedPromptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Shows the question in a small floating Patched window while there is one, and closes it when it is answered.
/// Showing it never activates Patched and never makes it key, so no keystroke meant for what the user is typing can
/// answer it, and clicking or dragging it does not make it key either. It has no close button: the question is
/// answered with its buttons, or with Return (Update Now) and Escape (Not Now, when offered) once the panel has focus,
/// which "Show Update Question" in the menu gives it. Its position is remembered; its size follows its content.
@MainActor final class EnforcedUpdatePromptWindow {
    private let enforced: EnforcedUpdates
    private var panel: EnforcedPromptPanel?
    private var subscription: AnyCancellable?
    static let frameName = "PatchedUpdateQuestion"

    init(enforced: EnforcedUpdates) {
        self.enforced = enforced
        subscription = enforced.$prompt
            .map { prompt in (shown: prompt != nil, final: prompt?.isFinal ?? false) }
            .removeDuplicates { $0 == $1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in MainActor.assumeIsolated { self?.show(state.shown, announceFinal: state.final) } }
    }

    /// The menu's "Show Update Question": the panel forward and key, so the keyboard can answer it. With
    /// `becomesKeyOnlyIfNeeded` the order-front call alone may leave it not key, so it is made key explicitly.
    func bringForwardAndFocus() {
        guard let panel else { return }
        panel.makeKeyAndOrderFront(nil)
        panel.makeKey()
    }

    private func show(_ visible: Bool, announceFinal: Bool) {
        guard visible else { panel?.orderOut(nil); panel = nil; return }
        if let panel {
            // The final countdown started: say so once.
            if announceFinal { announce(on: panel) }
            return
        }
        // The window tracks the content's size, so the longer final-countdown text never clips (the width is fixed).
        let host = NSHostingController(rootView: EnforcedUpdatePromptView(enforced: enforced))
        host.sizingOptions = [.preferredContentSize]
        let size = host.sizeThatFits(in: CGSize(width: 440, height: CGFloat.greatestFiniteMagnitude))
        let panel = EnforcedPromptPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        panel.becomesKeyOnlyIfNeeded = true
        panel.title = String(localized: "Patched")
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setAccessibilityLabel(String(localized: "Patched update question"))
        panel.contentViewController = host
        // Put it back where the user left it. Only the origin is restored: the size always comes from the content.
        if panel.setFrameUsingName(Self.frameName) {
            let top = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
            panel.setContentSize(size)
            panel.setFrameTopLeftPoint(top)
        } else {
            panel.center()
        }
        panel.setFrameAutosaveName(Self.frameName)
        panel.orderFrontRegardless()
        self.panel = panel
        announce(on: panel)
    }

    private func announce(on panel: EnforcedPromptPanel) {
        guard let prompt = enforced.prompt else { return }
        NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
            .announcement: prompt.announcement,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}
