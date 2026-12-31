import AppKit
import BrimProtocol
import BrimUI
import Combine
import SwiftUI

/// Keeps every page current while the window is open, without a refresh
/// button and without polling what macOS can announce:
/// - the Applications folders, background job folders and the Background
///   Task Management store are watched;
/// - becoming active or waking catches up what has no event (privacy
///   entries, stale Remnants and Updates results, free space);
/// - free space is read every thirty seconds while Space or Home is shown,
///   and when a disk is mounted or ejected.
/// Everything lives with the window's tasks, so nothing watches after quit.
struct KeepsCurrent: ViewModifier {
    let models: SectionModels
    let shell: ShellState
    @SwiftUI.Environment(\.brimService) private var service
    @SwiftUI.Environment(\.scenePhase) private var scenePhase
    @State private var listedForPreload: Date?

    private struct PreloadKey: Equatable {
        let active: Bool
        let listedAt: Date?
    }

    private var preloadKey: PreloadKey {
        PreloadKey(active: scenePhase == .active && shell.selection == .apps && shell.appsLens == .all,
                   listedAt: listedForPreload)
    }

    func body(content: Content) -> some View {
        content
            .task { await followApplications() }
            .task { await followBackground() }
            .task(id: preloadKey, priority: .utility) {
                guard preloadKey.active, listedForPreload != nil else { return }
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                await models.applications.preload(service: service)
            }
            .task(id: shell.selection) { await followFreeSpace() }
            .onReceive(models.applications.$applications.dropFirst()) { models.updates.reconcile(with: $0) }
            .onReceive(models.applications.$listedAt.removeDuplicates()) { listedForPreload = $0 }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await catchUp() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                Task { await catchUp() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
                Task { await models.storage.readVolumes(service: service) }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
                Task { await models.storage.readVolumes(service: service) }
            }
    }

    /// Pages that show what Remnants found.
    private var showsRemnants: Bool {
        [.home, .leftovers, .space].contains(shell.selection)
    }

    private func followApplications() async {
        var known = ApplicationFolders.signature()
        for await _ in FolderWatch.changes(in: ApplicationFolders.standard) {
            let now = ApplicationFolders.signature()
            guard now != known else { continue }
            let arrivedOrLeft = Set(now.keys) != Set(known.keys)
            known = now
            await service.invalidateRemovalPreviews()
            await models.applications.load(service: service)
            if arrivedOrLeft {
                models.leftovers.markStale()
                if showsRemnants {
                    await models.leftovers.loadIfNeeded(service: service)
                }
            }
        }
    }

    private func followBackground() async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = [
            home.appendingPathComponent("Library/LaunchAgents"),
            URL(fileURLWithPath: "/Library/LaunchAgents"),
            URL(fileURLWithPath: "/Library/LaunchDaemons"),
            URL(fileURLWithPath: "/var/db/com.apple.backgroundtaskmanagement")
        ]
        for await _ in FolderWatch.changes(in: folders) {
            await service.invalidateRemovalPreviews()
            // Not yet looked at is not stale; Background reads when opened.
            guard models.background.hasLoaded else { continue }
            await models.background.load(service: service, applications: models.applications.applications)
        }
    }

    private func followFreeSpace() async {
        guard [.space, .home].contains(shell.selection) else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, AppVisibility.isVisible else { continue }
            await models.storage.readVolumes(service: service)
        }
    }

    /// What has no event of its own, read again when someone comes back.
    private func catchUp() async {
        models.leftovers.reconcileWithDisk()
        if let checked = models.leftovers.checkedAt, Date().timeIntervalSince(checked) > 30 * 60 {
            models.leftovers.markStale()
        }
        async let remnants: Void = showsRemnants ? models.leftovers.loadIfNeeded(service: service) : ()
        // Privacy entries are removed in System Settings, which is where
        // someone has just been when Brim becomes active again.
        async let background: Void = models.background.hasLoaded && [.background, .home].contains(shell.selection)
            ? models.background.load(service: service, applications: models.applications.applications) : ()
        async let updates: Void = shell.selection == .apps && shell.appsLens == .updates
            ? models.updates.loadIfNeeded(service: service) : ()
        async let space: Void = [.space, .home].contains(shell.selection)
            ? models.storage.readVolumes(service: service) : ()
        _ = await (remnants, background, updates, space)
    }
}

extension View {
    func keepsCurrent(_ models: SectionModels, shell: ShellState) -> some View {
        modifier(KeepsCurrent(models: models, shell: shell))
    }
}
