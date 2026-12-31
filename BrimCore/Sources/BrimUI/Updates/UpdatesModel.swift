import BrimCore
import BrimProtocol
import Combine
import Foundation

/// Backs Updates: which applications have a newer version, and installing
/// it. Opening Updates or Check Again checks the network; Home reuses a
/// result up to six hours old. Nothing runs in the background.
@MainActor
public final class UpdatesModel: ObservableObject {
    /// Where one update has got to.
    public enum InstallState: Equatable, Sendable {
        case downloading(DownloadProgress)
        case installing
        case updated(String)
        case openedInstaller
        /// Ready, but the app would not quit. Holds the app's name.
        case stillOpen(String)
        /// Refused by macOS; the row offers App Management's setting.
        case notAllowed
        case failed(String)

        public var isBusy: Bool {
            switch self {
            case .downloading, .installing: true
            default: false
            }
        }
    }

    @Published public private(set) var check: UpdateCheck?
    @Published public private(set) var isChecking = false
    @Published public private(set) var states: [String: InstallState] = [:]
    /// Finished in this session, shown as updated before the next check
    /// sees it on disk.
    @Published private var finished: [RecentUpdate] = []

    /// Updated in the last two weeks, newest first, by any route.
    public var recent: [RecentUpdate] {
        let seen = Set(finished.map(\.id))
        return (finished + (check?.recent ?? []).filter { !seen.contains($0.id) })
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Kept for the window's loading indicator, which watches every section.
    public var isLoading: Bool {
        isChecking
    }

    public init() {}

    private static let staleAfter: TimeInterval = 6 * 3600

    /// Updates not yet put in place. Nil until a check has answered: a
    /// count nobody measured is not zero.
    public var pending: [AppUpdate]? {
        check?.updates.filter { update in
            guard !settledOnDisk.contains(update.id) else { return false }
            return switch states[update.id] {
            case .updated, .openedInstaller: false
            default: true
            }
        }
    }

    /// Updates the Applications folder has since answered: the app updated
    /// itself, was updated some other way, or was removed.
    @Published private var settledOnDisk: Set<String> = []

    /// Called when the app list changes, so an app that updated itself stops
    /// offering the update at once.
    public func reconcile(with applications: [InstalledApplication]) {
        if isChecking {
            inventoryDuringCheck = applications
        }
        let byPath = Dictionary(applications.map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        let settled = (check?.updates ?? []).filter { update in
            guard let app = byPath[update.appURL.path] else { return true }
            let identifier = app.identity.bundleID
            if let identifier, identifier.caseInsensitiveCompare(update.bundleID) != .orderedSame {
                return true
            }
            if let target = update.latestBuild, let installed = app.buildVersion {
                return !VersionOrder.isNewer(target, than: installed)
            }
            guard let version = app.version else { return false }
            if update.latestBuild != nil, version == update.installedVersion {
                return false
            }
            return !VersionOrder.isNewer(update.latestVersion, than: version)
        }
        let ids = Set(settled.map(\.id))
        if ids != settledOnDisk {
            settledOnDisk = ids
        }
    }

    public var awaitingInstaller: [AppUpdate] {
        (check?.updates ?? []).filter { !settledOnDisk.contains($0.id) && states[$0.id] == .openedInstaller }
    }

    public var count: Int? {
        pending?.count
    }

    /// Updates Brim can put in place without anybody else's window.
    public var installableHere: [AppUpdate] {
        (pending ?? []).filter { $0.route == .replace || $0.route == .homebrew }
    }

    public var isInstalling: Bool {
        states.values.contains(where: \.isBusy)
    }

    public func loadIfNeeded(service: any BrimServiceProtocol) async {
        if let check, Date().timeIntervalSince(check.checkedAt) < Self.staleAfter {
            return
        }
        await load(service: service)
    }

    private var checkTask: Task<Void, Never>?
    private var inventoryDuringCheck: [InstalledApplication]?

    /// Checks now. Two callers share one check.
    public func load(service: any BrimServiceProtocol) async {
        if let checkTask {
            return await checkTask.value
        }
        guard !isInstalling else { return }
        isChecking = true
        let task = Task {
            defer {
                inventoryDuringCheck = nil
                isChecking = false
            }
            let result = await service.checkForUpdates()
            guard !Task.isCancelled else { return }
            check = result
            if let inventoryDuringCheck {
                reconcile(with: inventoryDuringCheck)
            } else {
                settledOnDisk = []
            }
            states = [:]
            // One an earlier run did not finish is shown as failed, to retry.
            for update in result.updates where states[update.id] == nil {
                if let why = result.interrupted[update.appURL.path] {
                    states[update.id] = .failed(why)
                }
            }
            finished.removeAll { done in result.recent.contains { $0.id == done.id } }
        }
        checkTask = task
        await task.value
        checkTask = nil
    }

    /// Each update being put in place, so its download can be stopped.
    private var running: [String: Task<UpdateOutcome, Never>] = [:]

    public func install(_ update: AppUpdate, service: any BrimServiceProtocol) async {
        guard !isChecking, running[update.id] == nil, pending?.contains(update) == true else { return }
        states[update.id] = update.download == nil ? .installing : .downloading(.started)
        let id = update.id
        let report: @Sendable (DownloadProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.states[id] else { return }
                states[id] = progress.fraction >= 1 ? .installing : .downloading(progress)
            }
        }
        let work = Task { await service.installUpdate(update, progress: report) }
        running[id] = work
        let outcome = await work.value
        running[id] = nil
        switch outcome {
        case let .installed(version):
            states[id] = .updated(version)
            finished.removeAll { $0.id == id }
            finished.append(RecentUpdate(name: update.name, appURL: update.appURL, fromVersion: update.installedVersion,
                                         toVersion: version, updatedAt: Date()))
        case .alreadyCurrent: states[id] = .updated(update.installedVersion)
        case .openedInstaller: states[id] = .openedInstaller
        // Not a failure: the update is downloaded, checked and kept, and
        // waits only for the app to be quit.
        case let .stillOpen(name): states[id] = .stillOpen(name)
        case .notAllowed: states[id] = .notAllowed
        // Back to offering the update, which resumes what arrived.
        case .cancelled: states[id] = nil
        case let .failed(why): states[id] = .failed(why)
        }
    }

    /// Stops an update while it downloads. Once installing, it runs to the end:
    /// stopping halfway is how an app ends up half replaced.
    public func cancelDownload(of update: AppUpdate) {
        guard case .downloading = states[update.id] else { return }
        running[update.id]?.cancel()
    }

    /// After the person has been sent to the setting, the row offers the
    /// update again rather than the refusal.
    public func clearState(of update: AppUpdate) {
        guard running[update.id] == nil else { return }
        states[update.id] = nil
    }

    /// One at a time: each may quit an application, and several downloads
    /// at once make every row slower.
    public func installAll(service: any BrimServiceProtocol) async {
        guard !isChecking, !isInstalling else { return }
        for update in installableHere {
            guard !Task.isCancelled else { return }
            await install(update, service: service)
        }
    }
}
