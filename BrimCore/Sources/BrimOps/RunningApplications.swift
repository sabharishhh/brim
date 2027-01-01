import AppKit
import Foundation

/// Whether the thing being removed is running. A running app keeps its
/// state in memory and writes it back when it quits, so removed files
/// reappear. A refusal, not a warning: the person quits the app and asks
/// again.
public enum RunningApplications {
    public struct Running: Equatable, Sendable {
        public let bundleIdentifier: String?
        public let name: String
        public let bundlePath: String?
        /// No window and no Dock icon: an extension, an agent, a login item.
        public let isBackground: Bool

        public init(bundleIdentifier: String?, name: String, bundlePath: String?, isBackground: Bool = false) {
            self.bundleIdentifier = bundleIdentifier
            self.name = name
            self.bundlePath = bundlePath
            self.isBackground = isBackground
        }
    }

    /// Everything running, as values, so the rest can be tested without a
    /// window server.
    public static func current() -> [Running] {
        NSWorkspace.shared.runningApplications.map {
            Running(
                bundleIdentifier: $0.bundleIdentifier,
                name: $0.localizedName ?? $0.bundleURL?.lastPathComponent ?? "an application",
                bundlePath: $0.bundleURL?.path,
                isBackground: $0.activationPolicy != .regular
            )
        }
    }

    /// Use the same process handles for the eligibility check and termination.
    @MainActor
    public static func quitBackgroundParts(bundleID: String?, bundlePath: String?) async -> Bool {
        let resolved = bundlePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let parts = NSWorkspace.shared.runningApplications.filter { app in
            guard app != NSRunningApplication.current, !isSelf(app.bundleIdentifier, Bundle.main.bundleIdentifier)
            else { return false }
            return matches(bundleID, resolved, app.bundleIdentifier, app.bundleURL?.resolvingSymlinksInPath().path)
        }
        guard !Task.isCancelled, parts.allSatisfy({ $0.activationPolicy != .regular }) else { return false }
        for app in parts where !app.isTerminated {
            guard !Task.isCancelled, app.activationPolicy != .regular else { return false }
            app.terminate()
        }
        if await waitForExit(parts, attempts: 15) {
            return true
        }
        for app in parts where !app.isTerminated {
            guard !Task.isCancelled, app.activationPolicy != .regular else { return false }
            app.forceTerminate()
        }
        return await waitForExit(parts, attempts: 10)
    }

    @MainActor
    private static func waitForExit(_ parts: [NSRunningApplication], attempts: Int) async -> Bool {
        for _ in 0 ..< attempts {
            if parts.allSatisfy(\.isTerminated) {
                return true
            }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return false }
        }
        return parts.allSatisfy(\.isTerminated)
    }

    /// What Brim may quit for a removal: every running part of the app if none
    /// has a window; nil when one does.
    public static func partsBrimMayQuit(
        bundleID: String?, bundlePath: String?, among running: [Running] = current(),
        selfBundleID: String? = Bundle.main.bundleIdentifier
    ) -> [Running]? {
        let runningParts = whatIsRunning(bundleID: bundleID, bundlePath: bundlePath, among: running)
            .filter { !isSelf($0.bundleIdentifier, selfBundleID) }
        return runningParts.allSatisfy(\.isBackground) ? runningParts : nil
    }

    private static func isSelf(_ identifier: String?, _ ownID: String?) -> Bool {
        ownID != nil && identifier == ownID
    }

    private static func matches(_ id: String?, _ path: String?, _ otherID: String?, _ otherPath: String?) -> Bool {
        if let path, let otherPath {
            return otherPath == path || otherPath.hasPrefix(path + "/")
        }
        return id != nil && id == otherID
    }

    /// Whether this identity, or anything inside its bundle, is running: the
    /// identifier catches the app, the path catches helpers with their own
    /// identifiers.
    public static func whatIsRunning(
        bundleID: String?,
        bundlePath: String?,
        among running: [Running] = current()
    ) -> [Running] {
        let resolvedBundle = bundlePath.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }

        return running.filter { candidate in
            let path = candidate.bundlePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            return matches(bundleID, resolvedBundle, candidate.bundleIdentifier, path)
        }
    }

    /// What to tell the person, or nil when nothing is in the way. Brim's own
    /// process is left out: removing Brim from Brim is supported.
    public static func refusal(
        bundleID: String?,
        bundlePath: String?,
        among running: [Running] = current(),
        selfBundleID: String? = Bundle.main.bundleIdentifier
    ) -> String? {
        let blocking = whatIsRunning(bundleID: bundleID, bundlePath: bundlePath, among: running)
            .filter { !isSelf($0.bundleIdentifier, selfBundleID) }
        guard !blocking.isEmpty else { return nil }

        let names = Array(Set(blocking.map(\.name))).sorted()
        if names.count == 1 {
            return "\(names[0]) is running. Quit it first: an application that is still open "
                + "writes its settings back out when it closes, so removing them now would "
                + "undo itself a few minutes from now."
        }
        let list = names.count <= 3
            ? names.joined(separator: ", ")
            : "\(names.prefix(3).joined(separator: ", ")) and \(names.count - 3) more"
        return "These are running: \(list). Quit them first, or what they write out when "
            + "they close will undo the removal."
    }
}
