import Foundation
import AppKit
import Combine
import SwiftUI
import UserNotifications
import ServiceManagement
import Security
import UpdateSources
import UpdateInstaller

// Scheduled checks. Patched checks for updates when the app opens, every 3 hours while it runs, and on
// demand. Scheduled and launch checks notify (a notification and a menu-bar count) and otherwise only call
// `check()`. The one exception is the opt-in "Install updates automatically" setting (off by default, and
// possibly set by an organisation). Only `runAutomaticIfDue()` below may install, and only when that setting
// is on, the chosen time has come and no run has happened today. It calls the same `updateAll` as the Update
// All button, in its narrower `automatic` form: no App Store, no installer packages, no admin, no Patched
// itself, no hidden apps and no open apps. Only with the third opt-in, enforced updates for open apps (off by
// default, see EnforcedUpdates.swift), is an open app it skipped asked about afterwards, and quit politely (never
// forced) once the user says Update Now or a final countdown they saw runs out. Then, only with the second opt-in "Also update Patched itself" in
// effect, `runAutomaticSelfUpdateIfOwed()` may install Patched's own release, once that run is over, when
// nothing else is going on and this Mac has known that exact version for at least 24 hours, without asking. It uses
// the same signed self-update path as a confirmed click. While that opt-in is in effect, a release it will install is
// not announced as "available": the reopened Patched posts one "Patched was updated" notification instead. Nothing else in this file can install.

// MARK: Seams

/// One available update, as listed in a notification.
public struct AvailableUpdate: Hashable, Sendable {
    public let path: String
    public let name: String
    public let version: String
    /// The offered build number, so a newer build of the same display version is a different update.
    public let build: String
    /// A Mac App Store update: the notification names it separately, and Patched never installs it.
    public let appStore: Bool
    public init(path: String, name: String, version: String, build: String = "", appStore: Bool = false) {
        self.path = path; self.name = name; self.version = version; self.build = build; self.appStore = appStore
    }
    /// Identity of this update for "has the set changed" comparisons: the app, display version and build on offer.
    @_spi(Testing) public var key: String { [path, version, build].joined(separator: "\u{1F}") }
}

/// Posts the "updates available" notification. Authorisation is requested lazily by the implementation,
/// the first time it is asked to notify, never at launch. `completion(true)` means the notification was
/// actually submitted; it is `false` when permission is denied or posting failed, so the scheduler does not
/// treat those updates as announced.
@MainActor public protocol UpdateNotifying: AnyObject {
    func notify(updates: [AvailableUpdate], completion: @escaping @MainActor (Bool) -> Void)
    /// "Patched 0.2.0 is available". One call per new version; clicking it opens the Updates view only, and
    /// its Update… button (installable releases only) opens Updates with the confirmation showing.
    func notify(selfUpdate: SelfUpdate, completion: @escaping @MainActor (Bool) -> Void)
    /// "macOS X is available", or its reminder. Clicking it opens the Updates view only.
    func notify(macOSUpdate: MacOSUpdateNotice, reminder: Bool, completion: @escaping @MainActor (Bool) -> Void)
    /// "Patched was updated to 0.2.0", posted once by the copy an automatic self-update reopened. Clicking it opens
    /// the Updates view only.
    func notify(selfUpdated version: String)
}

extension UpdateNotifying {
    /// Notifiers that do not announce Patched's own releases say nothing.
    public func notify(selfUpdate: SelfUpdate, completion: @escaping @MainActor (Bool) -> Void) { completion(false) }
    /// Notifiers that do not announce macOS updates say nothing.
    public func notify(macOSUpdate: MacOSUpdateNotice, reminder: Bool, completion: @escaping @MainActor (Bool) -> Void) { completion(false) }
    /// Notifiers that do not announce Patched's own updates say nothing.
    public func notify(selfUpdated version: String) {}
}

@MainActor public protocol CancellableToken: AnyObject { func cancel() }

/// A one-shot timer seam.
@MainActor public protocol CheckTimerScheduling: AnyObject {
    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> any CancellableToken
}

/// Tells the scheduler the Mac woke from sleep.
@MainActor public protocol WakeEventSourcing: AnyObject {
    func observe(_ handler: @escaping @MainActor () -> Void) -> any CancellableToken
}

/// Remembers when the last check ran and which updates the user has already been told about.
@MainActor public protocol BackgroundCheckStoring: AnyObject {
    var lastCheck: Date? { get set }
    var notifiedKeys: Set<String> { get set }
}

public enum LoginItemStatus: Equatable, Sendable {
    case notRegistered, enabled, requiresApproval, notFound
    /// The running Patched is ad-hoc signed (no Team ID). `SMAppService` needs a properly signed app, so the
    /// setting is shown greyed out and nothing is registered.
    case needsDeveloperID
}

/// `SMAppService.mainApp` behind a seam, so tests never register a real login item.
@MainActor public protocol LoginItemControlling: AnyObject {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
    func openSystemSettings()
}

// MARK: Scheduler

@MainActor public final class UpdateCheckScheduler {
    public static let interval: TimeInterval = 3 * 60 * 60
    /// A launch check is skipped when a check ran less than this long ago.
    public static let launchSkipWindow: TimeInterval = 10 * 60
    /// After waking, wait this long (for the network to come back) before deciding whether a check is due.
    public static let wakeDelay: TimeInterval = 20
    /// How long to wait before trying again when an install or rollback is in progress.
    public static let deferDelay: TimeInterval = 5 * 60
    /// After a check that mostly could not reach the network, look again after this long instead of the full interval.
    public static let offlineRetryDelay: TimeInterval = 10 * 60

    private enum Origin { case launch, interval, deferred }

    private let controller: AppUpdatesController
    private let now: () -> Date
    private let timer: any CheckTimerScheduling
    private let notifier: any UpdateNotifying
    private let wake: any WakeEventSourcing
    private let store: any BackgroundCheckStoring
    private let automatic: AutomaticUpdateSettings?
    private let summaryNotifier: (any UpdateSummaryNotifying)?
    /// The macOS notification bookkeeping and the optional reminder. nil: macOS is never announced.
    private let macOSReminders: MacOSReminderSettings?
    /// Enforced updates for open apps. nil, or off in the settings: open apps are skipped, never asked about or quit.
    private let enforcement: EnforcedUpdates?
    private let calendar: Calendar
    private var automaticRetryToken: (any CancellableToken)?
    /// The day, and each reason already put in the history that day, so retries add nothing more.
    private var deferralsRecorded: (day: String, reasons: Set<String>)?
    private var timerToken: (any CancellableToken)?
    private var wakeToken: (any CancellableToken)?
    private var ownCheckInFlight = false
    /// Re-arms the timer when the chosen time or an automatic setting changes, so the wake time follows the setting.
    private var settingsObservers: [AnyCancellable] = []
    /// Set after a successful check until Patched's own release has been judged: whether to notify.
    private var pendingSelfSettle: Bool?
    /// Set when Patched was reopened by its own self-update: the first check runs even if the previous copy
    /// checked minutes ago, so the new version's list is never empty. Cleared once that check starts.
    private var checkDespiteRecentCheck = false
    /// Set when today's automatic run is over, until its self-update has been decided (it may wait for Patched's own
    /// release lookup to answer). Cleared by the next check, so a later check can never start it.
    private var automaticSelfUpdateOwed = false
    /// The check today's automatic run came from (`AppUpdatesController.checkGeneration`). Its own release lookup is
    /// the only one the self-update may act on.
    private var automaticRunGeneration: Int?
    public private(set) var started = false

    public init(controller: AppUpdatesController, now: @escaping () -> Date, timer: any CheckTimerScheduling,
                notifier: any UpdateNotifying, wake: any WakeEventSourcing, store: any BackgroundCheckStoring,
                automatic: AutomaticUpdateSettings? = nil, summaryNotifier: (any UpdateSummaryNotifying)? = nil,
                macOSReminders: MacOSReminderSettings? = nil, enforcement: EnforcedUpdates? = nil,
                calendar: Calendar = .autoupdatingCurrent) {
        self.controller = controller; self.now = now; self.timer = timer
        self.notifier = notifier; self.wake = wake; self.store = store
        self.automatic = automatic; self.summaryNotifier = summaryNotifier; self.macOSReminders = macOSReminders
        self.enforcement = enforcement
        self.calendar = calendar
    }

    /// Begins the schedule: one check now (unless one ran in the last 10 minutes, or always after a
    /// self-update relaunch), then every 3 hours.
    public func start(afterSelfUpdate: Bool = false) {
        guard !started else { return }
        started = true
        checkDespiteRecentCheck = afterSelfUpdate
        controller.onCheckFinished = { [weak self] outcome in self?.finished(outcome) }
        controller.onSelfLookupFinished = { [weak self] in
            self?.noteSelfRelease()
            self?.settleSelfUpdateWhenReady()
            self?.runAutomaticSelfUpdateIfOwed()
        }
        controller.onMacOSLookupFinished = { [weak self] in self?.settleMacOSWhenReady() }
        controller.onSuccessfulCheckSettled = { [weak self] in
            self?.runAutomaticIfDue()
            // An open app waiting for its question is asked at the first check with someone there.
            self?.enforcement?.considerPrompt()
        }
        wakeToken = wake.observe { [weak self] in self?.woke() }
        if let automatic {
            func rearm() { Task { @MainActor [weak self] in self?.settingsChanged() } }
            settingsObservers = [
                automatic.$time.removeDuplicates().dropFirst().sink { _ in rearm() },
                automatic.$isEnabled.removeDuplicates().dropFirst().sink { _ in rearm() },
                automatic.$selfUpdatesChoice.removeDuplicates().dropFirst().sink { _ in rearm() },
            ]
        }
        enforcement?.start()
        announceAutomaticSelfUpdate()
        attempt(.launch)
    }

    public func stop() {
        started = false
        timerToken?.cancel(); timerToken = nil
        settingsObservers = []
        wakeToken?.cancel(); wakeToken = nil
        controller.onCheckFinished = nil
        controller.onSelfLookupFinished = nil
        controller.onMacOSLookupFinished = nil
        controller.onSuccessfulCheckSettled = nil
        automaticRetryToken?.cancel(); automaticRetryToken = nil
        automaticSelfUpdateOwed = false; automaticRunGeneration = nil
        enforcement?.stop()
        pendingSelfSettle = nil
        pendingMacOSSettle = nil
        // A check still running will finish unobserved; do not let its ownership outlive this run.
        ownCheckInFlight = false
    }

    // Seconds since the last check; nil when none is recorded. A clock set back reads as "long ago".
    private func age() -> TimeInterval? {
        guard let last = store.lastCheck else { return nil }
        let elapsed = now().timeIntervalSince(last)
        return elapsed < 0 ? .infinity : elapsed
    }

    private func arm(after seconds: TimeInterval? = nil) {
        timerToken?.cancel()
        var delay = seconds ?? max(1, min(Self.interval, Self.interval - (age() ?? Self.interval)))
        // Also wake at the chosen time of today's automatic run, so it starts then rather than at the next 3-hourly check.
        if seconds == nil, let untilDue = secondsUntilAutomaticTime() { delay = max(1, min(delay, untilDue)) }
        timerToken = timer.schedule(after: delay) { [weak self] in self?.evaluate() }
    }

    private func settingsChanged() {
        guard started, !ownCheckInFlight, controller.phase == .idle else { return }
        arm()
    }

    /// Wall-clock decision: check if 3 hours have passed since the last check, else wait for the rest.
    private func evaluate() {
        guard started else { return }
        if let age = age(), age < Self.interval, !automaticCheckOwed() { arm(); return }
        attempt(.interval)
    }

    /// Today's chosen time, when automatic app or self updates are on and today's run has not happened yet.
    private func pendingAutomaticTarget() -> Date? {
        guard let automatic else { return nil }
        automatic.refresh()
        guard automatic.isEnabled || automatic.selfUpdatesEnabled,
              automatic.lastRunDay != AutomaticUpdateSchedule.dayKey(now(), calendar: calendar) else { return nil }
        return calendar.date(bySettingHour: automatic.time.hour, minute: automatic.time.minute, second: 0, of: now())
    }

    /// Seconds until today's chosen time (plus a second, so the run is due when the timer fires); nil when that time
    /// has passed or nothing is pending.
    private func secondsUntilAutomaticTime() -> TimeInterval? {
        guard let target = pendingAutomaticTarget(), target > now() else { return nil }
        return target.timeIntervalSince(now()) + 1
    }

    /// The chosen time has come (inside the run window), the run is pending, and no check has happened since that time:
    /// a check is owed now even though 3 hours have not passed. After that one check it is no longer owed, so a failed or
    /// deferred run never makes a tight loop.
    private func automaticCheckOwed() -> Bool {
        guard let target = pendingAutomaticTarget() else { return false }
        let late = now().timeIntervalSince(target)
        guard late >= 0, late <= AutomaticUpdateSchedule.window else { return false }
        if let last = store.lastCheck, last >= target, last <= now() { return false }
        return true
    }

    private func woke() {
        guard started else { return }
        timerToken?.cancel()
        timerToken = timer.schedule(after: Self.wakeDelay) { [weak self] in self?.evaluate() }
    }

    private func attempt(_ origin: Origin) {
        guard started else { return }
        // A recent check is enough at launch or after a wait, unless today's automatic run is owed a check: a check
        // that had to wait for an install at the chosen time must still happen, or the run slips by 3 hours.
        if origin != .interval, !checkDespiteRecentCheck, !automaticCheckOwed(), let age = age(), age < Self.launchSkipWindow { arm(); return }
        // One check at a time: a check already running (ours or the user's) will re-arm the timer when it ends.
        guard !ownCheckInFlight, controller.phase == .idle else { return }
        // Never overlap an install, rollback or recovery; look again shortly.
        guard !controller.isWorking else {
            timerToken?.cancel()
            timerToken = timer.schedule(after: Self.deferDelay) { [weak self] in self?.attempt(.deferred) }
            return
        }
        store.lastCheck = now()
        ownCheckInFlight = true
        checkDespiteRecentCheck = false
        controller.check()
        if controller.phase != .checking {
            // The controller refused (for example a broken catalogue). Retry at the next interval.
            ownCheckInFlight = false
            arm()
        }
    }

    private func finished(_ outcome: AppCheckRunOutcome) {
        guard started else { return }
        automaticSelfUpdateOwed = false; automaticRunGeneration = nil
        let mine = ownCheckInFlight
        ownCheckInFlight = false
        // A check the user started counts as the latest check too.
        if !mine { store.lastCheck = now() }
        // A check that was mostly offline says little: ask again soon. Backdating the stamp makes the timer's
        // wall-clock decision agree with the short wait.
        if outcome == .succeeded, controller.lastCheckMostlyOffline {
            store.lastCheck = now().addingTimeInterval(-(Self.interval - Self.offlineRetryDelay))
        }
        // The updates an automatic run is about to attempt are not announced (its summary follows). Every other
        // update, including ones the run leaves out, is announced as usual.
        let attempted = automaticRunWouldStart() && automatic?.isEnabled == true ? controller.automaticallyInstallableKeys : []
        if outcome == .succeeded {
            settle(notify: mine, unannounced: attempted)
            pendingSelfSettle = mine; settleSelfUpdateWhenReady()
            pendingMacOSSettle = mine; settleMacOSWhenReady()
        } else { pendingSelfSettle = nil; pendingMacOSSettle = nil }
        arm()
    }

    // MARK: Automatic updates

    /// Automatic updates or "Also update Patched itself" in effect (either is enough), chosen time reached (within
    /// 6 hours and before midnight), none yet today, and the last check was not mostly offline.
    private func automaticRunWouldStart() -> Bool {
        guard let automatic else { return false }
        automatic.refresh()
        return (automatic.isEnabled || automatic.selfUpdatesEnabled) && !controller.lastCheckMostlyOffline
            && AutomaticUpdateSchedule.isDue(now: now(), time: automatic.time, lastRunDay: automatic.lastRunDay, calendar: calendar)
    }

    /// The only place the scheduler installs anything. Runs after a successful check, once a day.
    private func runAutomaticIfDue() {
        guard started, let automatic, automaticRunWouldStart() else { return }
        // A check (the user's, say) is running: its own end comes back here.
        guard controller.phase == .idle else { return }
        // Never during an install, rollback or recovery, with installing blocked, or over an open confirmation:
        // look again shortly, while the window lasts. The day is not spent (only the wait goes in the history).
        guard !controller.automaticRunMustWait else {
            // Recorded once a day per reason, not on every retry, even when reasons take turns.
            let today = AutomaticUpdateSchedule.dayKey(now(), calendar: calendar), reason = controller.automaticRunWaitReason ?? ""
            if deferralsRecorded?.day != today { deferralsRecorded = (today, []) }
            if deferralsRecorded?.reasons.insert(reason).inserted == true {
                controller.recordDeferredAutomaticRun()
            }
            automaticRetryToken?.cancel()
            automaticRetryToken = timer.schedule(after: Self.deferDelay) { [weak self] in self?.runAutomaticIfDue() }
            return
        }
        automaticRetryToken?.cancel(); automaticRetryToken = nil
        // Recorded as the run starts, so a relaunch the same day, or a second check, never runs it again.
        automatic.lastRunDay = AutomaticUpdateSchedule.dayKey(now(), calendar: calendar)
        automaticRunGeneration = controller.checkGeneration
        // Only "Also update Patched itself" is on: no app is installed, and Patched's own update follows at once.
        guard automatic.isEnabled else { automaticRunEnded(); return }
        let notifier = summaryNotifier, controller = controller, enforcement = enforcement
        // With enforced updates on, open apps are still skipped by the run itself; they are asked about once it is over.
        let enforcing = enforcement != nil && automatic.enforcesOpenApps
        let started = controller.updateAll(only: nil, askInWindow: false, automatic: true, enforceOpen: enforcing) { summary in
            if enforcing { enforcement?.automaticRunFinished(openPaths: summary.openPaths) }
            // Quiet when nothing was installed, failed or skipped for being open.
            guard summary.updated + summary.failed + summary.skippedOpen > 0 else { return }
            // The run is recorded just before this is called, so the newest run is this one.
            let run = controller.lastRun.flatMap { $0.trigger == .scheduled ? $0.id : nil }
            notifier?.notify(automaticSummary: summary, historyRunID: run)
        } afterRun: { [weak self] in self?.automaticRunEnded() }
        // Nothing to install: the run is already over.
        if !started {
            if enforcing { enforcement?.automaticRunFinished(openPaths: []) }
            automaticRunEnded()
        }
    }

    // MARK: Patched itself (opt-in)

    /// Today's automatic run has finished its app updates (or had none to do, with only "Also update Patched itself"
    /// on) and nothing is working: Patched's own update may follow.
    private func automaticRunEnded() {
        guard started else { return }
        enforcement?.considerPrompt()
        automaticSelfUpdateOwed = true
        runAutomaticSelfUpdateIfOwed()
    }

    /// A release lookup answered. Newer: remember when this Mac first saw that version with that content (local time
    /// only). No news: forget it, so a release pulled and published again waits the full 24 hours. A lookup that
    /// failed says nothing and changes nothing. Only the lookup's own answer is used, never an offer kept from before.
    private func noteSelfRelease() {
        guard let automatic, let answer = controller.selfLookupAnswer else { return }
        switch answer.result {
        case .newer(let release): automatic.noteSelfRelease(release.version, fingerprint: release.assets?.fingerprint, now: now())
        case .noNews: automatic.clearSelfReleaseSighting()
        case .unavailable: break
        }
    }

    /// This copy was installed by an automatic self-update: say so once. Nothing to click or confirm.
    private func announceAutomaticSelfUpdate() {
        guard let automatic, let version = automatic.takeSelfUpdateInstalled(runningVersion: controller.selfRunningVersion) else { return }
        notifier.notify(selfUpdated: version)
    }

    /// Whether today's automatic run will install `own` by itself: "Also update Patched itself" is in effect and the
    /// release has a signed zip with a fingerprint it has not tried before (it installs once its 24 hours are up). Such
    /// a release is not announced as available; if the attempt fails, the next check announces it as usual.
    private func automaticSelfUpdateWillInstall(_ own: SelfUpdate) -> Bool {
        guard let automatic else { return false }
        automatic.refresh()
        guard automatic.selfUpdatesEnabled, let fingerprint = own.assets?.fingerprint else { return false }
        return !automatic.selfUpdateAlreadyAttempted(own.version, fingerprint: fingerprint)
    }

    /// Installs Patched's own release after today's automatic run, at most once per run. Only with "Also update
    /// Patched itself" in effect (with or without automatic app updates), when the release lookup of the check this run came from
    /// answered `.newer` (a failed lookup never falls back to an earlier offer), with a signed zip whose content has a
    /// fingerprint, that exact version and fingerprint known here for at least 24 hours and not tried automatically
    /// before, and nothing else going on. No click and no confirmation.
    /// Waits only for that lookup to answer; anything else unmet leaves it for the next day's run. Never reached from
    /// a manual Update All or a check.
    private func runAutomaticSelfUpdateIfOwed() {
        guard started, automaticSelfUpdateOwed, let automatic else { return }
        // The lookup of the check this run came from has not answered yet: its end comes back here.
        if controller.selfLookupPending { return }
        automaticSelfUpdateOwed = false
        let generation = automaticRunGeneration
        automaticRunGeneration = nil
        automatic.refresh()
        guard automatic.selfUpdatesEnabled, let generation, let answer = controller.selfLookupAnswer, answer.generation == generation,
              case .newer(let release) = answer.result, let fingerprint = release.assets?.fingerprint else { return }
        guard automatic.selfReleaseSoaked(release.version, fingerprint: fingerprint, now: now()),
              // Tried once already (it failed, or it installed but could not reopen): only a click, or a new release.
              !automatic.selfUpdateAlreadyAttempted(release.version, fingerprint: fingerprint),
              controller.idleForAutomaticSelfUpdate else { return }
        if controller.installSelfUpdateAutomatically(version: release.version, fingerprint: fingerprint, checkGeneration: generation) {
            automatic.noteSelfUpdateAttempt(release.version, fingerprint: fingerprint)
        }
    }

    // MARK: macOS

    /// Set after a successful check until its macOS lookup has been judged: whether to notify.
    private var pendingMacOSSettle: Bool?
    /// A macOS notification still waiting to be delivered (for example on the first permission prompt).
    private var macOSKeyInFlight: String?

    /// macOS is judged once the app check has finished and its lookup has answered, whichever is later.
    private func settleMacOSWhenReady() {
        guard started, let shouldNotify = pendingMacOSSettle, !controller.macOSLookupPending, controller.phase == .idle else { return }
        pendingMacOSSettle = nil
        settleMacOSUpdate(notify: shouldNotify)
    }

    /// One notification per macOS update, never for a new major or a version hidden with Not now. With the reminder
    /// on, again every N days (at least a day apart) while the same update is still on offer. Nothing is posted while
    /// an install, roll back or recovery is running; the next check tries again. A check the user started counts as
    /// the user having seen it, and restarts the reminder clock. A recorded time in the future (a clock set back) is
    /// brought back to now, which also restarts the clock. Only a delivered notification is remembered.
    private func settleMacOSUpdate(notify shouldNotify: Bool) {
        guard let reminders = macOSReminders, let notice = controller.macOSNotice, !notice.isMajor else { return }
        reminders.refresh()
        let record = reminders.store
        let first = record.notifiedKey != notice.key
        guard shouldNotify else { record.notifiedKey = notice.key; record.notifiedAt = now(); return }
        if !first {
            if let at = record.notifiedAt, at > now() { record.notifiedAt = now() }
            guard let days = reminders.reminderDays else { return }
            let elapsed = record.notifiedAt.map { now().timeIntervalSince($0) } ?? .infinity
            guard elapsed >= TimeInterval(max(1, days)) * 24 * 60 * 60 else { return }
        }
        guard !controller.isWorking, macOSKeyInFlight != notice.key else { return }
        let key = notice.key
        macOSKeyInFlight = key
        notifier.notify(macOSUpdate: notice, reminder: !first) { [weak self] delivered in
            guard let self else { return }
            if self.macOSKeyInFlight == key { self.macOSKeyInFlight = nil }
            if delivered { record.notifiedKey = key; record.notifiedAt = self.now() }
        }
    }

    private static let ownPrefix = "im.patched.self-update\u{1F}"

    /// Patched's own release is judged once the app check has finished and its lookup has answered, whichever is later.
    private func settleSelfUpdateWhenReady() {
        guard started, let shouldNotify = pendingSelfSettle, !controller.selfLookupPending, controller.phase == .idle else { return }
        pendingSelfSettle = nil
        settleSelfUpdate(notify: shouldNotify)
    }

    /// One notification per version, and only for a version strictly newer than any already announced. The highest
    /// announced version is remembered even while no release is showing, so a release that disappears and returns
    /// is not announced twice. A check the user started counts as the user having seen it.
    private var selfVersionInFlight: String?

    private func settleSelfUpdate(notify shouldNotify: Bool) {
        guard let own = controller.selfUpdate else { return }
        let known = store.notifiedKeys.filter { $0.hasPrefix(Self.ownPrefix) }.map { String($0.dropFirst(Self.ownPrefix.count)) }
        let highest = known.max { VersionComparator.compare($0, $1) == .orderedAscending }
        if let highest, !VersionComparator.isNewer(own.version, than: highest) { return }
        if !shouldNotify { rememberSelf(own.key); return }
        // Installed without asking at the chosen time; the reopened copy says it was updated. Not remembered, so a
        // failed attempt is announced by the next check.
        if automaticSelfUpdateWillInstall(own) { return }
        // A delivery still waiting (e.g. on the first permission prompt) is not posted a second time.
        guard selfVersionInFlight != own.version else { return }
        selfVersionInFlight = own.version
        notifier.notify(selfUpdate: own) { [weak self] delivered in
            guard let self else { return }
            if self.selfVersionInFlight == own.version { self.selfVersionInFlight = nil }
            if delivered { self.rememberSelf(own.key) }
        }
    }

    /// Keeps only the highest version ever remembered, so a late completion for an older release can't lower it.
    private func rememberSelf(_ key: String) {
        let existing = store.notifiedKeys.filter { $0.hasPrefix(Self.ownPrefix) }
        let version = String(key.dropFirst(Self.ownPrefix.count))
        if existing.contains(where: { !VersionComparator.isNewer(version, than: String($0.dropFirst(Self.ownPrefix.count))) }) { return }
        store.notifiedKeys = store.notifiedKeys.subtracting(existing).union([key])
    }

    /// Only a changed set of available updates produces a notification. Failed or cancelled checks never do.
    private func settle(notify shouldNotify: Bool, unannounced: Set<String> = []) {
        let rows = controller.rows
        // Updates an automatic run will attempt stay un-announced: if one fails or is skipped as open, a later check can still tell the user.
        let current = controller.availableUpdates.filter { !unannounced.contains($0.key) }
        let currentKeys = Set(current.map(\.key))
        var previous = store.notifiedKeys
        // Patched's own release has its own bookkeeping (`settleSelfUpdate`); its keys are left alone here.
        let ownKeys = previous.filter { $0.hasPrefix(Self.ownPrefix) }
        previous.subtract(ownKeys)
        // An attempted update that was announced before stays announced, so an app that is always open at the chosen
        // time is not announced again after every day's run; the run's summary already says it was skipped.
        let announcedBefore = previous.intersection(unannounced)
        // An app that could not be checked this time keeps its record, so a flaky network does not re-notify.
        let unsettled = Set(rows.compactMap { row -> String? in
            if case .refused = row.status { return row.path }
            return nil
        })
        let retained = previous.filter { key in unsettled.contains(String(key.split(separator: "\u{1F}", omittingEmptySubsequences: false).first ?? "")) }
        guard shouldNotify, !currentKeys.subtracting(previous).isEmpty else {
            store.notifiedKeys = retained.union(currentKeys).union(ownKeys).union(announcedBefore)
            return
        }
        // New updates count as announced only once the notification was really submitted, so a denied or
        // failed notification is tried again at the next check (for example after permission is granted).
        store.notifiedKeys = retained.union(currentKeys.intersection(previous)).union(ownKeys).union(announcedBefore)
        let sorted = current.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        notifier.notify(updates: sorted) { [weak self] delivered in
            if delivered { self?.store.notifiedKeys.formUnion(currentKeys) }
        }
    }
}

// MARK: Open at login

@MainActor public final class OpenAtLoginController: ObservableObject {
    @Published public private(set) var status: LoginItemStatus
    @Published public private(set) var errorText: String?
    private let item: any LoginItemControlling

    public init(item: any LoginItemControlling) { self.item = item; status = item.status }

    /// On while registered, or registered but waiting for approval in System Settings.
    public var isOn: Bool { status == .enabled || status == .requiresApproval }
    public var needsApproval: Bool { status == .requiresApproval }
    /// Greyed out outside the installed app and for an ad-hoc signed build.
    public var isAvailable: Bool { status != .notFound && status != .needsDeveloperID }

    public var statusText: String {
        if let errorText { return errorText }
        switch status {
        case .enabled: return String(localized: "Patched opens when you log in.")
        case .notRegistered: return String(localized: "Patched does not open when you log in.")
        case .requiresApproval:
            return String(localized: "Approve Patched in System Settings > General > Login Items to finish turning this on.")
        case .notFound: return String(localized: "Open at login is only available from the installed Patched.app.")
        case .needsDeveloperID:
            return String(localized: "Open at login needs a copy of Patched signed with a Developer ID. This copy is ad-hoc signed, so macOS won't keep it as a login item.")
        }
    }

    public func refresh() { status = item.status }

    public func setEnabled(_ on: Bool) {
        guard isAvailable else { return }
        errorText = nil
        do { if on { try item.register() } else { try item.unregister() } }
        catch { errorText = String(localized: "Couldn't change Open at login: \(error.localizedDescription)") }
        refresh()
    }

    public func openSystemSettings() { item.openSystemSettings() }
}

// MARK: Production implementations

/// The running process's own code signature (dynamic code, `SecCodeCopySelf`), not whatever is on disk at its path.
@_spi(Testing) public enum RunningCodeSignature {
    /// The Team ID, or nil when this process is unsigned or ad-hoc signed.
    public static func teamID() -> String? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        // SecCodeCopySigningInformation takes dynamic code as well as static code (SecCode is a SecStaticCode in C);
        // Swift imports them as separate types, so the dynamic reference is passed as is.
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(unsafeBitCast(me, to: SecStaticCode.self), SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any], let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty else { return nil }
        return team
    }
}

var runsFromAppBundle: Bool {
    Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
}

/// `SMAppService.mainApp` itself, behind a seam so the checks can drive `SystemLoginItem` without registering anything.
@MainActor public protocol MainAppServicing: AnyObject {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

/// The real `SMAppService.mainApp` (macOS 13 and later).
@MainActor public final class SystemMainAppService: MainAppServicing {
    public init() {}
    public var status: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }
    public func register() throws { try SMAppService.mainApp.register() }
    public func unregister() throws { try SMAppService.mainApp.unregister() }
    public func openSystemSettingsLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

/// Lazily touches `SMAppService`, and only from an installed .app bundle. An ad-hoc build (no Team ID in the
/// running process's own code signature) cannot register: it is `.needsDeveloperID` unless the service says it
/// is already registered (for example by an earlier signed copy), in which case that is shown and it can
/// still be turned off.
///
/// macOS reports `.notFound` for a signed app that has simply never been registered. For a Team ID signed copy
/// directly inside /Applications or ~/Applications that is read as `.notRegistered`, so the toggle works; if
/// `register()` then fails, the controller shows why. Anywhere else (an App Translocation path, a disk image,
/// Downloads) `.notFound` stays and the toggle stays greyed out.
@MainActor public final class SystemLoginItem: LoginItemControlling {
    private let inAppBundle: () -> Bool
    private let bundleURL: () -> URL
    private let homeDirectory: () -> URL
    private let readTeamID: () -> String?
    private let service: any MainAppServicing
    private var cachedSigned: Bool?

    /// Production: this process's own bundle and signature, and `SMAppService.mainApp`.
    public convenience init() {
        self.init(inAppBundle: { runsFromAppBundle },
                  bundleURL: { Bundle.main.bundleURL },
                  teamID: { RunningCodeSignature.teamID() },
                  service: SystemMainAppService())
    }

    /// `bundleURL` and `homeDirectory` default to this process's own bundle and home folder.
    @_spi(Testing) public init(inAppBundle: @escaping () -> Bool,
                               bundleURL: @escaping () -> URL = { Bundle.main.bundleURL },
                               homeDirectory: @escaping () -> URL = { FileManager.default.homeDirectoryForCurrentUser },
                               teamID: @escaping () -> String?, service: any MainAppServicing) {
        self.inAppBundle = inAppBundle; self.bundleURL = bundleURL; self.homeDirectory = homeDirectory
        self.readTeamID = teamID; self.service = service
    }

    /// Whether `bundle` sits directly inside /Applications or `home`/Applications, after resolving symlinks.
    /// An App Translocation copy never does: it runs from a randomised read-only path under /private/var.
    @_spi(Testing) nonisolated public static func isInstalledLocation(_ bundle: URL, home: URL) -> Bool {
        let resolved = bundle.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.pathExtension == "app", !resolved.path.contains("/AppTranslocation/") else { return false }
        let folder = resolved.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let installed = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                         home.appendingPathComponent("Applications", isDirectory: true)]
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        return installed.contains(folder)
    }

    /// Whether the running app's own signature carries a Team ID. Read once: it cannot change while it runs.
    private var isTeamSigned: Bool {
        if let cachedSigned { return cachedSigned }
        let signed = readTeamID().map { !$0.isEmpty } ?? false
        cachedSigned = signed
        return signed
    }

    public var status: LoginItemStatus {
        guard inAppBundle() else { return .notFound }
        if isTeamSigned {
            let state = service.status
            // Never registered, not missing: let the toggle try, and let a failed register() say why.
            if state == .notFound, Self.isInstalledLocation(bundleURL(), home: homeDirectory()) { return .notRegistered }
            return state
        }
        let registered = service.status
        return registered == .enabled || registered == .requiresApproval ? registered : .needsDeveloperID
    }
    /// Only a Team ID signed build registers.
    public func register() throws {
        guard inAppBundle(), isTeamSigned else { return }
        try service.register()
    }
    /// Always allowed from the app, so a login item can never be stuck on.
    public func unregister() throws {
        guard inAppBundle() else { return }
        try service.unregister()
    }
    public func openSystemSettings() { service.openSystemSettingsLoginItems() }
}

@MainActor private final class TimerToken: CancellableToken {
    var timer: Timer?
    func cancel() { timer?.invalidate(); timer = nil }
}

@MainActor public final class SystemCheckTimer: CheckTimerScheduling {
    public init() {}
    public func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> any CancellableToken {
        let token = TimerToken()
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { fire() }
        }
        timer.tolerance = min(60, seconds * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        token.timer = timer
        return token
    }
}

@MainActor private final class ObserverToken: CancellableToken {
    var observer: NSObjectProtocol?
    func cancel() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
    }
}

@MainActor public final class SystemWakeSource: WakeEventSourcing {
    public init() {}
    public func observe(_ handler: @escaping @MainActor () -> Void) -> any CancellableToken {
        let token = ObserverToken()
        token.observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
        return token
    }
}

/// UserDefaults-backed. Under the test tripwire it keeps everything in memory instead.
@MainActor public final class DefaultsCheckStore: BackgroundCheckStoring {
    private static let lastKey = "im.patched.lastUpdateCheck"
    private static let notifiedKey = "im.patched.notifiedUpdates"
    private var memoryLast: Date?
    private var memoryNotified: Set<String> = []
    private var useMemory: Bool { RealStateTripwire.isActive }
    public init() {}
    public var lastCheck: Date? {
        get {
            if useMemory { return memoryLast }
            let value = UserDefaults.standard.double(forKey: Self.lastKey)
            return value > 0 ? Date(timeIntervalSince1970: value) : nil
        }
        set {
            if useMemory { memoryLast = newValue; return }
            UserDefaults.standard.set(newValue?.timeIntervalSince1970, forKey: Self.lastKey)
        }
    }
    public var notifiedKeys: Set<String> {
        get {
            if useMemory { return memoryNotified }
            return Set(UserDefaults.standard.stringArray(forKey: Self.notifiedKey) ?? [])
        }
        set {
            if useMemory { memoryNotified = newValue; return }
            UserDefaults.standard.set(Array(newValue).sorted(), forKey: Self.notifiedKey)
        }
    }
}

/// Never registers anything; used where no real login item may be touched.
@MainActor public final class UnavailableLoginItem: LoginItemControlling {
    public init() {}
    public var status: LoginItemStatus { .notFound }
    public func register() throws {}
    public func unregister() throws {}
    public func openSystemSettings() {}
}

// MARK: Wiring

extension UpdateCheckScheduler {
    /// The real timer, wake notification and stored state. Nothing is touched until `start()`.
    static func system(controller: AppUpdatesController, notifier: SystemUpdateNotifier,
                       automatic: AutomaticUpdateSettings, macOSReminders: MacOSReminderSettings,
                       enforcement: EnforcedUpdates?) -> UpdateCheckScheduler {
        UpdateCheckScheduler(controller: controller, now: { Date() }, timer: SystemCheckTimer(),
                             notifier: notifier, wake: SystemWakeSource(), store: DefaultsCheckStore(),
                             automatic: automatic, summaryNotifier: notifier, macOSReminders: macOSReminders,
                             enforcement: enforcement)
    }
}

extension OpenAtLoginController {
    static func system() -> OpenAtLoginController { OpenAtLoginController(item: SystemLoginItem()) }
}

extension NativeClientSession {
    public var backgroundChecksRunning: Bool { backgroundChecks?.started == true }

    /// Starts the schedule: a check now (unless one ran in the last 10 minutes; always when this
    /// copy was reopened by a self-update), then every 3 hours. Scheduled checks only notify. `showMainWindow` brings the window forward when a notification is
    /// clicked. Safe to call more than once; does nothing for a fixture session.
    public func startBackgroundChecks(showMainWindow: @escaping @MainActor () -> Void) {
        guard let backgroundChecks, !backgroundChecks.started else { return }
        // Launch: drop runs older than 90 days or beyond the last 500, then show the newest in the menu.
        appUpdates.history?.prune(now: Date())
        appUpdates.reloadHistory()
        appUpdates.statusReporter?.removeUnlessOn()
        let openUpdates: @MainActor () -> Void = { [weak self] in
            self?.navigation.select(.updates)
            showMainWindow()
        }
        updateNotifier?.onOpenUpdates = openUpdates
        updateNotifier?.onOpenHistory = { [weak self] runID in
            self?.showHistory(runID: runID)
            showMainWindow()
        }
        wireNotificationActions(openUpdates: openUpdates)
        wireSelfUpdateAction(openUpdates: openUpdates)
        updateNotifier?.activate()
        // Opt-out admin helper: registered here on the first launch of a version that has one (macOS then asks an
        // administrator once, in Login Items), and taken away again if the user or their organisation turned it off.
        adminHelper.reconcile()
        backgroundChecks.start(afterSelfUpdate: SelfRelaunch.pidToAwait(in: CommandLine.arguments) != nil)
    }
}

/// Starts the background schedule when the modified view first appears (the menu-bar item, at launch).
private struct StartsBackgroundChecks: ViewModifier {
    let session: NativeClientSession
    let showMainWindow: @MainActor () -> Void
    func body(content: Content) -> some View {
        content.task { session.startBackgroundChecks(showMainWindow: showMainWindow) }
    }
}

extension View {
    public func startsBackgroundChecks(session: NativeClientSession,
                                       showMainWindow: @escaping @MainActor () -> Void) -> some View {
        modifier(StartsBackgroundChecks(session: session, showMainWindow: showMainWindow))
    }
}
