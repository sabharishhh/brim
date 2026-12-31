import BrimCore
import BrimProtocol
import Combine
import Foundation
import os

extension EvidenceTier {
    /// Sort order for the footprint list, lower first. Shared items lead,
    /// because they are the ones staying. An ordering, not a confidence ranking.
    var rank: Int {
        switch self {
        case .S: 0
        case .A: 1
        case .B: 2
        case .C: 3
        }
    }

    public var shortLabel: String {
        switch self {
        case .S: "Shared"
        case .A: "Direct"
        case .B: "Strong"
        case .C: "Heuristic"
        }
    }
}

/// Backs the Applications view: the installed list, and the footprint of the
/// selected app. Foreground selection shares the service's bounded preview
/// cache with window-scoped read-ahead.
@MainActor
public final class ApplicationsModel: ObservableObject {
    @Published public private(set) var applications: [InstalledApplication] = [] {
        didSet {
            searchIndex = nil
            updateResults()
        }
    }

    @Published public private(set) var isLoading = false
    @Published public var searchText = "" {
        didSet { updateResults() }
    }

    @Published public private(set) var selected: InstalledApplication?
    /// Apps marked with Command-click for one review together. Empty, or at
    /// least two: a single mark is just a selection.
    @Published public private(set) var marked: [InstalledApplication] = []
    @Published public private(set) var footprint: Footprint? {
        didSet { footprintSections = footprint.map(FootprintSection.arrange) ?? [] }
    }

    @Published public private(set) var isInspecting = false
    /// Why the list could not be read.
    @Published public private(set) var errorMessage: String?
    /// Why the selected app's footprint could not be read, kept apart from
    /// `errorMessage` so a failed inspection is shown rather than reading as an
    /// app with nothing on the Mac.
    @Published public private(set) var inspectionError: String?

    /// When this launch last listed the apps from the disk. Nil while the
    /// list on screen is the one kept from the last launch.
    @Published public private(set) var listedAt: Date?

    private var service: (any BrimServiceProtocol)?
    private var inspectionTask: Task<Void, Never>?
    private let cache: PageCache<[InstalledApplication]>?

    /// With a cache, the list opens on the last launch's result while this one
    /// lists the disk. Every action reads the bundle again, so a kept row is
    /// safe to select.
    public init(cache: PageCache<[InstalledApplication]>? = nil) {
        self.cache = cache
        applications = cache?.load()?.value ?? []
    }

    deinit { inspectionTask?.cancel() }

    private var searchIndex: [String]?
    private var matches: [InstalledApplication]?
    private var grouped: GroupedApps?

    /// Apps installed within five days, newest first. A reinstall gets its
    /// latest date from the snapshot history.
    public func recentlyInstalled(now: Date = Date()) -> [InstalledApplication] {
        let cutoff = now.addingTimeInterval(-5 * 86400)
        return applications.filter {
            guard let installed = $0.installedAt else { return false }
            return installed >= cutoff && installed <= now && !$0.isSystemProtected && $0.enclosingApp == nil
        }.sorted {
            if $0.installedAt != $1.installedAt {
                return ($0.installedAt ?? .distantPast) > ($1.installedAt ?? .distantPast)
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Cached once per inspection, rather than regrouped during hover or disclosure.
    @Published public private(set) var footprintSections: [FootprintSection] = []

    /// Lists once per launch; the folders' own changes keep it current after
    /// that.
    public func loadIfNeeded(service: any BrimServiceProtocol) async {
        guard listedAt == nil, !isLoading else { return }
        await load(service: service)
    }

    /// Limit read-ahead to half the inspection cache so foreground reads
    /// have room. Only the first eight also get a removal review.
    /// The window owns cancellation, and the service owns bounded memory.
    public func preload(service: any BrimServiceProtocol) async {
        guard listedAt != nil else { return }
        let candidates = applications.filter { !$0.isSystemProtected && $0.enclosingApp == nil }.sorted {
            if $0.id == $1.id {
                return false
            }
            if $0.id == selected?.id {
                return true
            }
            if $1.id == selected?.id {
                return false
            }
            if $0.lastOpened != $1.lastOpened {
                return ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast)
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        for (index, application) in candidates.prefix(32).enumerated() {
            guard !Task.isCancelled else { return }
            await service.preloadApplication(identity: application.identity, includeReview: index < 8)
            await Task.yield()
        }
    }

    private var loadTask: Task<Void, Never>?

    /// The section owns its scan. Navigation can cancel a view's waiter without
    /// discarding the result or leaving a second view waiting on an empty model.
    public func load(service: any BrimServiceProtocol) async {
        if let loadTask {
            await loadTask.value
            return
        }
        let task = Task { await self.performLoad(service: service) }
        loadTask = task
        defer { loadTask = nil }
        await task.value
    }

    private func performLoad(service: any BrimServiceProtocol) async {
        guard !isLoading else { return }
        self.service = service
        isLoading = true
        let interval = BrimLog.signposter.beginInterval("Apps listing")
        defer {
            isLoading = false
            BrimLog.signposter.endInterval("Apps listing", interval)
        }

        do {
            let found = try await service.installedApplications()
            try Task.checkCancellation()
            if found != applications {
                applications = found
            }
            listedAt = Date()
            cache?.save(found)
            errorMessage = nil
            let byPath = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let refreshed = marked.compactMap { old -> InstalledApplication? in
                guard let app = byPath[old.id], !app.isSystemProtected,
                      app.identity.bundleID == old.identity.bundleID else { return nil }
                return app
            }
            if refreshed != marked {
                marked = refreshed
            }
            if let selected {
                guard let current = byPath[selected.id], current.identity.bundleID == selected.identity.bundleID else {
                    inspect(nil)
                    return
                }
                let changed = current.identity != selected.identity || current.buildVersion != selected.buildVersion
                    || current.isSystemProtected != selected.isSystemProtected
                if changed || footprint == nil && !isInspecting {
                    inspect(current)
                } else if current != selected {
                    self.selected = current
                }
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Drops an application the UI already knows is gone, without listing every
    /// app again. Checked on disk, so a removal that did not happen leaves the
    /// row where it is.
    @discardableResult
    public func forgetIfRemoved(_ application: InstalledApplication) -> Bool {
        guard PathObservation.observe(application.url.path).isAbsent else { return false }
        applications.removeAll { $0.id == application.id }
        marked.removeAll { $0.id == application.id }
        if selected?.id == application.id {
            inspect(nil)
        }
        return true
    }

    /// Only for tests: stands in for an enumeration.
    func acceptForTesting(_ applications: [InstalledApplication]) {
        self.applications = applications
    }

    /// Selects the installed application a dropped file belongs to, the bundle
    /// it is inside. False when it is not an installed app, so the view can say
    /// so.
    @discardableResult
    public func selectApplication(at url: URL) -> Bool {
        let dropped = url.resolvingSymlinksInPath().path
        let match = applications.first { application in
            let bundle = application.url.resolvingSymlinksInPath().path
            return dropped == bundle || dropped.hasPrefix(bundle + "/")
        }
        guard let match else { return false }
        searchText = ""
        select(match)
        return true
    }

    /// Command-click: marks or unmarks an app. The selected app is the first
    /// mark, as in Finder. Apps that are part of macOS cannot be marked.
    public func toggleMark(_ application: InstalledApplication) {
        var next = marked
        if next.isEmpty, let selected, selected.id != application.id, !selected.isSystemProtected {
            next = [selected]
        }
        if let index = next.firstIndex(where: { $0.id == application.id }) {
            next.remove(at: index)
        } else if !application.isSystemProtected {
            next.append(application)
        }
        if next.count >= 2 {
            marked = next
        } else {
            marked = []
            select(next.first ?? application)
        }
    }

    /// Choosing, from the Select button: a click ticks an app rather than
    /// opening it.
    @Published public private(set) var isChoosing = false

    /// Starts with the app already open, as Command-click does.
    public func startChoosing() {
        isChoosing = true
        marked = selected.map { $0.isSystemProtected ? [] : [$0] } ?? []
    }

    public func stopChoosing() {
        isChoosing = false
        marked = []
    }

    /// Ticks or unticks one app while choosing. One or none is allowed while the
    /// person is still picking.
    public func toggleChoice(_ application: InstalledApplication) {
        guard !application.isSystemProtected else { return }
        if let index = marked.firstIndex(where: { $0.id == application.id }) {
            marked.remove(at: index)
        } else {
            marked.append(application)
        }
    }

    public func isMarked(_ application: InstalledApplication) -> Bool {
        marked.contains { $0.id == application.id }
    }

    /// A table's selection, which can be several rows at once.
    public func mark(_ applications: [InstalledApplication]) {
        let removable = applications.filter { !$0.isSystemProtected }
        if removable.count >= 2 {
            marked = removable
        } else {
            select(applications.first)
        }
    }

    /// Selects an application and finds its footprint. Selecting again cancels a
    /// scan in flight, so moving down a list does not queue one per row.
    public func select(_ application: InstalledApplication?) {
        marked = []
        isChoosing = false
        inspect(application)
    }

    private func inspect(_ application: InstalledApplication?) {
        selected = application
        footprint = nil
        inspectionError = nil

        inspectionTask?.cancel()
        guard let application, let service else {
            isInspecting = false
            return
        }

        isInspecting = true
        inspectionTask = Task { [service] in
            let interval = BrimLog.signposter.beginInterval("Inspection")
            defer { BrimLog.signposter.endInterval("Inspection", interval) }
            do {
                let discovered = try await service.inspect(identity: application.identity)
                guard !Task.isCancelled, self.selected?.id == application.id else { return }
                self.footprint = discovered
                self.isInspecting = false
                if !application.isSystemProtected {
                    await service.preloadApplication(identity: application.identity, includeReview: true)
                }
            } catch {
                guard !Task.isCancelled, self.selected?.id == application.id else { return }
                self.inspectionError = error.localizedDescription
                self.isInspecting = false
            }
        }
    }

    /// Why the selected application cannot be removed, in the user's terms.
    public var uninstallBlockedReason: String? {
        guard let selected else { return nil }
        guard selected.isSystemProtected else { return nil }
        if let host = selected.enclosingApp {
            // Taking one app out of another breaks the host's signature.
            return "Part of \(host), and removed with it"
        }
        return "macOS protects this application. It is part of the system and cannot be removed."
    }
}

extension ApplicationsModel {
    private struct GroupedApps {
        let mode: AppGrouping
        let date: Date
        let groups: [ItemGroup<InstalledApplication>]

        func isFresh(at now: Date) -> Bool {
            mode != .lastOpened || now.timeIntervalSince(date) < 60
        }
    }

    public var visibleApplications: [InstalledApplication] {
        matches ?? applications
    }

    private func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    private func updateResults() {
        grouped = nil
        let terms = folded(searchText).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else {
            matches = nil
            return
        }
        if searchIndex == nil {
            searchIndex = applications.map { app in
                folded([app.name, app.identity.bundleID ?? "", app.developer ?? ""].joined(separator: "\n"))
            }
        }
        guard let searchIndex else { return }
        matches = applications.indices.compactMap { index in
            let fields = searchIndex[index]
            return terms.allSatisfy { fields.contains($0) } ? applications[index] : nil
        }
    }

    /// Inspector changes leave the list order alone. Time-based groups age out
    /// even when the inventory stays the same.
    public func groups(by mode: AppGrouping, now: Date = .now) -> [ItemGroup<InstalledApplication>] {
        if let grouped, grouped.mode == mode, grouped.isFresh(at: now) {
            return grouped.groups
        }
        let groups = AppGrouper(now: now).groups(visibleApplications, by: mode)
        grouped = GroupedApps(mode: mode, date: now, groups: groups)
        return groups
    }
}
