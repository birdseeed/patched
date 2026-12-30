import Foundation
import AppKit
import Darwin

/// Finds, quits and relaunches the instances of an app that run from one exact bundle path.
public protocol RunningAppControlling: Sendable {
    /// Process IDs of running apps with this bundle ID whose bundle is exactly `path`.
    func runningInstances(bundleID: String, path: String) -> [pid_t]
    /// Asks politely (never force-kills) and waits up to `timeout`. Returns true when none remain.
    func quit(bundleID: String, path: String, timeout: TimeInterval) async -> Bool
    func relaunch(path: String) async
    /// Processes that run an executable from inside the bundle at `path` (login items, XPC services, tools in
    /// Contents/MacOS). They need not be `NSRunningApplication` instances, so `quit` cannot ask them to go.
    /// The installer refuses while one runs and names it; it never kills a process.
    func bundleProcesses(path: String) -> [BundleProcess]
    /// Asks the nested background app running as `pid` to quit, politely (`NSRunningApplication.terminate`, never a
    /// force-terminate and never a signal), and waits up to `timeout`. Returns true when it is gone. Only called
    /// for a process classified `.quittable`, and only when the user allowed quitting.
    func quitProcess(pid: pid_t, timeout: TimeInterval) async -> Bool
}

extension RunningAppControlling {
    /// Controllers that do not look for helper processes find none.
    public func bundleProcesses(path: String) -> [BundleProcess] { [] }
    /// Controllers that cannot ask a helper to quit leave it running (so it keeps blocking).
    public func quitProcess(pid: pid_t, timeout: TimeInterval) async -> Bool { false }
}

/// How a process running from inside a bundle affects a zip/dmg swap.
public enum HelperClass: Sendable, Equatable {
    /// An app extension or a crash reporter: never blocks the swap and is never asked to quit.
    case ignorable
    /// The main executable of a nested `.app`: asked to quit like the app itself when quitting is allowed,
    /// otherwise it blocks.
    case quittable
    /// An XPC service, daemon or bare tool: blocks, and is never asked to quit.
    case other
}

/// One process further up the chain of parents of a `BundleProcess`.
public struct ProcessAncestor: Sendable, Equatable {
    public let pid: pid_t
    public let executablePath: String?
    public init(pid: pid_t, executablePath: String?) { self.pid = pid; self.executablePath = executablePath }
}

/// A process whose executable lives inside an app bundle.
public struct BundleProcess: Sendable, Equatable {
    public let pid: pid_t
    public let executablePath: String
    /// The process that started this one, when known (nil for the fakes and for a parent that could not be read).
    public let parentPID: pid_t?
    /// The parent's executable path, when it could be read.
    public let parentExecutablePath: String?
    /// The parent, then its parent and so on up to (not including) launchd: nearest first. Empty when unknown.
    public let ancestors: [ProcessAncestor]
    /// `furtherAncestors` are the processes above the parent, nearest first.
    public init(pid: pid_t, executablePath: String, parentPID: pid_t? = nil, parentExecutablePath: String? = nil,
                furtherAncestors: [ProcessAncestor] = []) {
        self.pid = pid; self.executablePath = executablePath
        self.parentPID = parentPID; self.parentExecutablePath = parentExecutablePath
        var chain: [ProcessAncestor] = []
        if let parentPID { chain.append(ProcessAncestor(pid: parentPID, executablePath: parentExecutablePath)) }
        self.ancestors = chain + furtherAncestors
    }

    /// True when this process is a blocking helper (`.other`) that another app outside `bundle` started and keeps
    /// alive (Claude's `chrome-native-host`, started by Google Chrome), so quitting the app cannot make it exit.
    /// Needs a known direct parent that is not launchd (pid 1) and whose executable is not inside the same bundle.
    /// A helper started by launchd or by the app itself is not counted: those normally exit with the app. Nor is
    /// one with any ancestor that is one of the app's own processes (`appPIDs`, for an app whose executable is a
    /// shell script, or one that starts a tool through `sh -c`) or whose executable is inside the bundle.
    public func isHeldByAnotherApp(inBundle bundle: String, appPIDs: Set<pid_t> = []) -> Bool {
        guard classification(inBundle: bundle) == .other,
              let parentPID, parentPID > 1,
              let parentExecutablePath, !parentExecutablePath.isEmpty,
              !BundleProcessScan.isInside(executable: parentExecutablePath, bundle: bundle) else { return false }
        for ancestor in ancestors {
            if appPIDs.contains(ancestor.pid) { return false }
            if let path = ancestor.executablePath, BundleProcessScan.isInside(executable: path, bundle: bundle) { return false }
        }
        return true
    }

    /// The name of the app that holds this process: the enclosing `X.app` folder name of the parent's executable
    /// without ".app", else the executable's own name.
    public var parentAppName: String? {
        parentExecutablePath.flatMap { BundleProcessScan.appName(ofExecutable: $0) }
    }

    /// What this process means for a swap of `bundle`. Pure: looks only at the path.
    public func classification(inBundle bundle: String) -> HelperClass {
        BundleProcessScan.classify(executable: executablePath, bundle: bundle)
    }

    /// "Helper (pid 123)" style text for a refusal: the executable's path inside the bundle, so the user can see
    /// which helper it is.
    public func description(inBundle bundle: String) -> String {
        let root = BundleProcessScan.normalised(bundle) + "/"
        let inside = executablePath.lowercased().hasPrefix(root.lowercased()) ? String(executablePath.dropFirst(root.count)) : executablePath
        return "\(inside) (pid \(pid))"
    }
}

/// Finds processes running from inside a bundle, with libproc (`proc_listallpids`, `proc_pidpath`).
public enum BundleProcessScan {
    static func normalised(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    /// True when `executable` is a path inside `bundle`. The bundle is compared with a trailing "/", so
    /// /Applications/Foo.app does not match /Applications/Foo.app2/x. Case is ignored (APFS usually is
    /// case-insensitive); the cost of a false match is only a refusal.
    public static func isInside(executable: String, bundle: String) -> Bool {
        let root = normalised(bundle).lowercased() + "/"
        return executable.lowercased().hasPrefix(root) && executable.count > root.count
    }

    /// Classifies an executable inside `bundle` (see `HelperClass`). An executable outside the bundle is `.other`.
    public static func classify(executable: String, bundle: String) -> HelperClass {
        guard isInside(executable: executable, bundle: bundle) else { return .other }
        let rootLength = normalised(bundle).count + 1
        let relative = String(executable.dropFirst(rootLength))
        let parts = relative.split(separator: "/", omittingEmptySubsequences: true).map { $0.lowercased() }
        guard let name = parts.last else { return .other }
        // Extensions (widgets, share sheets) are relaunched by macOS from the new bundle; crash reporters hold nothing.
        if parts.dropLast().contains(where: { $0.hasSuffix(".appex") }) { return .ignorable }
        if name == "crashpad_handler" || name == "chrome_crashpad_handler" { return .ignorable }
        // A nested app: <something>.app/Contents/MacOS/<executable>, not inside an XPC service or a framework
        // (Sparkle's updater lives in a framework and stays a blocker).
        if parts.contains(where: { $0.hasSuffix(".xpc") || $0.hasSuffix(".framework") }) { return .other }
        if parts.count >= 4, parts[parts.count - 2] == "macos", parts[parts.count - 3] == "contents",
           parts[parts.count - 4].hasSuffix(".app") { return .quittable }
        return .other
    }

    /// The most ancestors recorded for one process.
    static let maxAncestorSteps = 32

    /// The pure part: the processes among `pids` whose executable (from `pathOf`) is inside `bundle`, each with its
    /// ancestors (from `parentOf`, whose executables are looked up with `pathOf`) when known. The walk stops at
    /// launchd (pid <= 1), an unknown parent, a pid seen before (a cycle) or after 32 steps.
    public static func filter(pids: [pid_t], bundle: String, pathOf: (pid_t) -> String?,
                              parentOf: (pid_t) -> pid_t? = { _ in nil }) -> [BundleProcess] {
        pids.compactMap { pid in
            guard let path = pathOf(pid), isInside(executable: path, bundle: bundle) else { return nil }
            var chain: [ProcessAncestor] = []
            var seen: Set<pid_t> = [pid]
            var current = pid
            while chain.count < maxAncestorSteps, let next = parentOf(current), next > 1, seen.insert(next).inserted {
                chain.append(ProcessAncestor(pid: next, executablePath: pathOf(next)))
                current = next
            }
            // A direct parent that is launchd or unreadable is still reported, as before.
            if chain.isEmpty, let parent = parentOf(pid) {
                return BundleProcess(pid: pid, executablePath: path, parentPID: parent,
                                     parentExecutablePath: parent > 0 ? pathOf(parent) : nil)
            }
            return BundleProcess(pid: pid, executablePath: path, parentPID: chain.first?.pid,
                                 parentExecutablePath: chain.first?.executablePath,
                                 furtherAncestors: Array(chain.dropFirst()))
        }
    }

    /// The blocking helpers in `processes` that another app holds open (see `BundleProcess.isHeldByAnotherApp`).
    public static func heldByAnotherApp(_ processes: [BundleProcess], bundle: String,
                                        appPIDs: Set<pid_t> = []) -> [BundleProcess] {
        processes.filter { $0.isHeldByAnotherApp(inBundle: bundle, appPIDs: appPIDs) }
    }

    /// The display name of the app an executable belongs to: the outermost `X.app` folder in its path without
    /// ".app" (so a helper app inside Chrome names Chrome), else the executable's file name.
    public static func appName(ofExecutable path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if let app = parts.dropLast().first(where: { $0.lowercased().hasSuffix(".app") }) {
            let name = String(app.dropLast(4))
            if !name.isEmpty { return name }
        }
        return parts.last
    }

    /// The parent process id of `pid`, with libproc (`proc_pidinfo`, `PROC_PIDTBSDINFO`).
    public static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    public static func allPIDs() -> [pid_t] {
        var capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [] }
        for _ in 0..<3 {
            capacity += 64
            var buffer = [pid_t](repeating: 0, count: capacity)
            let count = Int(proc_listallpids(&buffer, Int32(capacity * MemoryLayout<pid_t>.size)))
            if count <= 0 { return [] }
            if count < capacity { return Array(buffer.prefix(count)).filter { $0 > 0 } }
            capacity *= 2
        }
        return []
    }

    public static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
    }

    /// Every process whose executable is inside the bundle at `path` (symlinks in `path` resolved first).
    public static func processes(inBundle path: String) -> [BundleProcess] {
        let bundle = FileSafety.realPath(path) ?? path
        return filter(pids: allPIDs(), bundle: bundle, pathOf: executablePath(of:), parentOf: parentPID(of:))
    }
}

public struct WorkspaceRunningApps: RunningAppControlling {
    public init() {}

    private func matching(_ bundleID: String, _ path: String) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { app in
            guard let url = app.bundleURL else { return false }
            return Self.isInstance(runningAt: url.standardizedFileURL.path, ofAppAt: path)
        }
    }

    /// Whether an app with the right bundle ID, running from `running`, is the one installed at `path`. macOS may run an
    /// iPhone or iPad app from its inner bundle, or from a temporary place of its own that ends the same way.
    @_spi(Testing) public static func isInstance(runningAt running: String, ofAppAt path: String) -> Bool {
        let wanted = FileSafety.realPath(path) ?? path, actual = FileSafety.realPath(running) ?? running
        if actual == wanted { return true }
        guard let inner = BundleFacts.wrappedApp(in: wanted) else { return false }
        return actual == inner || actual.hasPrefix("/private/var/folders/") && actual.hasSuffix("/Wrapper/" + (inner as NSString).lastPathComponent)
    }

    public func runningInstances(bundleID: String, path: String) -> [pid_t] {
        matching(bundleID, path).map(\.processIdentifier)
    }

    public func bundleProcesses(path: String) -> [BundleProcess] { BundleProcessScan.processes(inBundle: path) }

    public func quitProcess(pid: pid_t, timeout: TimeInterval) async -> Bool {
        await QuitPolling.waitUntilNoneRemain(timeout: timeout, interval: 0.25,
            enumerate: { NSRunningApplication(processIdentifier: pid).flatMap { $0.isTerminated ? nil : [pid] } ?? [] },
            requestQuit: { pid in
                // Polite only: never forceTerminate.
                _ = NSRunningApplication(processIdentifier: pid)?.terminate()
            })
    }

    public func quit(bundleID: String, path: String, timeout: TimeInterval) async -> Bool {
        await QuitPolling.waitUntilNoneRemain(timeout: timeout, interval: 0.25,
            enumerate: { matching(bundleID, path).map(\.processIdentifier) },
            requestQuit: { pid in
                // Polite only: never forceTerminate.
                _ = matching(bundleID, path).first(where: { $0.processIdentifier == pid })?.terminate()
            })
    }

    public func relaunch(path: String) async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration)
    }
}

/// The quit loop, separate from AppKit so it can be tested. It re-enumerates instances on every poll, so a
/// replacement launched while the first one shuts down is noticed (and asked to quit too).
public enum QuitPolling {
    nonisolated(nonsending) public static func waitUntilNoneRemain(timeout: TimeInterval, interval: TimeInterval,
                                           enumerate: () -> [pid_t], requestQuit: (pid_t) -> Void) async -> Bool {
        var asked = Set<pid_t>()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let current = enumerate()
            if current.isEmpty { return true }
            for pid in current where !asked.contains(pid) { asked.insert(pid); requestQuit(pid) }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }
}
