import BrimCore
import BrimProtocol
import BrimUI
import SwiftUI

/// Which applications have a newer version, and installing it.
struct UpdatesView: View {
    @ObservedObject var model: UpdatesModel
    @ObservedObject var whatsNew: WhatsNewModel
    @SwiftUI.Environment(\.brimService) private var service
    @SwiftUI.Environment(\.intelligence) private var intelligence
    @State private var showsUnchecked = false

    /// A row in either list.
    private enum Entry: Identifiable {
        case available(AppUpdate)
        case recent(RecentUpdate)

        var id: String {
            switch self {
            case let .available(update): "available:" + update.id
            case let .recent(recent): "recent:" + recent.id
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            content
            footer
        }
        .frame(minWidth: Metrics.listMinWidth, maxWidth: .infinity)
        .pageTitle("Updates", shown: false)
        .toolbar { updateAll }
        .focusedSceneValue(\.pageActions, model.installableHere.count > 1 && !model.isInstalling && !model.isChecking
            ? [FocusedAction(name: "Update All") { _ in Task { await model.installAll(service: service) } }] : [])
        .task { await model.load(service: service) }
    }

    // MARK: - Header

    /// Update All sits beside Check Again once there is more than one update to
    /// install.
    @ToolbarContentBuilder
    private var updateAll: some ToolbarContent {
        if model.installableHere.count > 1 {
            ToolbarItem(placement: .primaryAction) {
                Button("Update All") { Task { await model.installAll(service: service) } }
                    .disabled(model.isInstalling || model.isChecking)
            }
        }
    }

    // MARK: - Lists

    private var sections: [ItemGroup<Entry>] {
        var sections: [ItemGroup<Entry>] = []
        if let pending = model.pending, !pending.isEmpty {
            sections.append(ItemGroup(id: "available", title: "Available", items: pending.map(Entry.available)))
        }
        let handedOff = model.awaitingInstaller
        if !handedOff.isEmpty {
            sections.append(ItemGroup(id: "installer", title: "In Installer", items: handedOff.map(Entry.available)))
        }
        let recent = model.recent
        if !recent.isEmpty {
            sections.append(ItemGroup(id: "recent", title: "Updated recently", items: recent.map(Entry.recent)))
        }
        return sections
    }

    @ViewBuilder
    private var content: some View {
        let sections = sections
        if model.check == nil {
            SkeletonRows(showsTick: false, label: "Checking for updates")
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .frame(maxHeight: .infinity, alignment: .top)
        } else if sections.isEmpty {
            if model.isChecking {
                ProgressView("Checking for updates")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let check = model.check, check.checked == 0 {
                let reason = check.unchecked.isEmpty ? "No eligible apps found." : "Update sources did not respond."
                EmptyState(symbol: "questionmark.circle", title: "No apps could be checked", message: reason,
                           actionTitle: "Check Again", action: { Task { await model.load(service: service) } })
            } else {
                EmptyState(symbol: "checkmark.circle", title: "Checked apps are up to date",
                           message: "No updates are available from the sources that responded.")
            }
        } else {
            if !model.isChecking, sections.first?.id == "recent", let check = model.check {
                upToDate(check)
            }
            GroupedStacks(
                sections: sections,
                summary: { "\($0.items.count)" },
                inspected: nil,
                inspect: { _ in },
                row: row
            )
            .refreshing(model.isChecking)
        }
    }

    /// Nothing pending, said where the pending ones would be, so the page
    /// answers its question before the list of what already happened.
    private func upToDate(_ check: UpdateCheck) -> some View {
        let confirmed = check.checked > 0
        let summary = confirmed ? "Checked apps are up to date" : "No apps could be checked"
        return HStack(spacing: 12) {
            Image(systemName: confirmed ? "checkmark.circle.fill" : "questionmark.circle")
                .font(.title2)
                .foregroundStyle(confirmed ? Palette.success : Palette.inkSecondary)
            // How many were checked is in the line at the foot of the page.
            Text(summary)
                .font(.brimRowTitle)
                .foregroundStyle(Palette.ink)
            Spacer()
        }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("\(summary), \(check.checked) checked")
    }

    @ViewBuilder
    private func row(_ entry: Entry) -> some View {
        switch entry {
        case let .available(update):
            UpdateRow(
                url: update.appURL, name: update.name, facts: facts(update), failed: failure(update),
                whatsNew: whatsNew.state(for: update)
            ) {
                action(update)
            }
            .task(id: WhatsNewModel.key(update)) { await whatsNew.read(update, engine: intelligence) }
        case let .recent(recent):
            UpdateRow(url: recent.appURL, name: recent.name, facts: Self.facts(recent), failed: nil) {
                Button("Open") { NSWorkspace.shared.open(recent.appURL) }
                    .capsuleAction()
            }
        }
    }

    private func facts(_ update: AppUpdate) -> String {
        switch model.states[update.id] {
        case let .downloading(progress):
            // Sizes, not a percentage, so a large download never looks stuck.
            guard progress.expected > 0 else { return "Downloading" }
            return "Downloading \(ByteText.short(progress.received)) of \(ByteText.short(progress.expected))"
        case .installing: return "Installing"
        // A handoff, not an installation: Installer still has to finish.
        case .openedInstaller: return "Finish in Installer"
        // Also set when the app turned out to be current already, so it
        // says where the app is now, not that an update happened.
        case let .updated(version): return "Now \(version)"
        // What to do, not a failure: the update is downloaded and kept.
        case let .stillOpen(name): return "Quit \(name) to finish"
        case .failed: return "Update failed"
        case .notAllowed: return "Needs App Management"
        default:
            let versions = Self.versions(update)
            guard let bytes = update.download?.bytes, bytes > 0 else { return versions }
            return versions + " · " + ByteText.short(bytes)
        }
    }

    private static func versions(_ update: AppUpdate) -> String {
        if update.installedVersion == update.latestVersion, let build = update.latestBuild {
            return "\(update.latestVersion) · Build \(build)"
        }
        return "\(update.installedVersion) → \(update.latestVersion)"
    }

    static let appManagementSettings =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!

    /// Why it failed, behind the row's Details button.
    private func failure(_ update: AppUpdate) -> String? {
        switch model.states[update.id] {
        case let .failed(why): why
        default: nil
        }
    }

    private static func facts(_ recent: RecentUpdate) -> String {
        let versions = recent.fromVersion.map { "\($0) → \(recent.toVersion)" } ?? recent.toVersion
        let calendar = Calendar.current
        let when = calendar.isDateInToday(recent.updatedAt) ? "Today"
            : calendar.isDateInYesterday(recent.updatedAt) ? "Yesterday"
            : day.format(recent.updatedAt)
        return versions + " · " + when
    }

    /// Built once, not for every row each time it draws.
    private static let day = Date.FormatStyle.dateTime.day().month(.abbreviated)

    @ViewBuilder
    private func action(_ update: AppUpdate) -> some View {
        switch model.states[update.id] {
        case let .downloading(progress):
            DownloadRing(fraction: progress.fraction) { model.cancelDownload(of: update) }
        case .installing:
            ProgressView().controlSize(.small).accessibilityLabel("Installing")
        case .openedInstaller:
            // Opening Installer is the next step, not the result, so it gets no
            // verified mark.
            Image(systemName: "arrow.up.forward.app")
                .foregroundStyle(Palette.inkSecondary)
                .accessibilityLabel("Opened in Installer")
        case .updated:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Palette.success)
                .accessibilityLabel("Updated")
        case .notAllowed:
            Button("Open Settings") {
                open(Self.appManagementSettings)
                model.clearState(of: update)
            }
            .capsuleAction()
        case .stillOpen:
            Button("Try Again") { Task { await model.install(update, service: service) } }
                .capsuleAction()
                .disabled(model.isChecking)
        case .failed:
            HStack(spacing: 6) {
                FailureDetails(reason: failure(update) ?? "")
                Button("Try Again") { Task { await model.install(update, service: service) } }
                    .capsuleAction()
                    .disabled(model.isChecking)
            }
        case nil:
            primaryButton(update)
        }
    }

    @ViewBuilder
    private func primaryButton(_ update: AppUpdate) -> some View {
        switch update.route {
        case .replace, .homebrew, .installer:
            Button("Update") { Task { await model.install(update, service: service) } }
                .capsuleAction()
                .disabled(model.isChecking)
        case .appStore:
            Button("App Store") { open(update.pageURL) }
                .capsuleAction()
                .disabled(update.pageURL == nil)
        case .website:
            Button("Website") { open(update.pageURL ?? update.releaseNotesURL) }
                .capsuleAction()
                .disabled(update.pageURL == nil && update.releaseNotesURL == nil)
        }
    }

    /// Checked again here: an update can come from the page cache, which is a
    /// file like any other.
    private func open(_ url: URL?) {
        if let url = AppUpdate.openable(url) {
            NSWorkspace.shared.open(url)
        }
    }
}

extension UpdatesView {
    // MARK: - Footer

    @ViewBuilder
    private var footer: some View {
        if let check = model.check {
            HStack(spacing: 6) {
                // Refreshed once a minute; formatting the age on every redraw ticked it each
                // second during a download.
                TimelineView(.everyMinute) { context in
                    Text("Checked \(check.checked) \(check.checked == 1 ? "app" : "apps") "
                        + Freshness.age(of: check.checkedAt, now: context.date))
                }
                if !check.unchecked.isEmpty {
                    Text("·")
                    Button("\(check.unchecked.count) can't be checked") { showsUnchecked = true }
                        .buttonStyle(PointerButtonStyle(.link))
                        .popover(isPresented: $showsUnchecked, arrowEdge: .top) { unchecked(check.unchecked) }
                }
                Spacer()
            }
            .font(.brimFacts)
            .foregroundStyle(Palette.inkSecondary)
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
        }
    }

    private func unchecked(_ apps: [UncheckedApp]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(apps) { app in
                    HStack(spacing: 10) {
                        BrimIcon(source: .bundle(app.appURL), size: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).font(.brimRowTitle)
                            Text(app.reason).font(.caption).foregroundStyle(Palette.inkSecondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(14)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 300, height: min(360, 28 + CGFloat(apps.count) * 52))
    }
}

/// One app in either list: icon, name, one line of facts, one control. A
/// failure shows a mark and the word, with the reason behind a Details
/// button the keyboard can reach.
private struct UpdateRow<Action: View>: View {
    let url: URL
    let name: String
    let facts: String
    let failed: String?
    var whatsNew: WhatsNewModel.State?
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(spacing: 12) {
            BrimIcon(source: .bundle(url))
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.brimRowTitle)
                    .foregroundStyle(Palette.ink)
                HStack(spacing: 4) {
                    if failed != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .imageScale(.small)
                    }
                    Text(facts)
                        .monospacedDigit()
                }
                .font(.brimFacts)
                .foregroundStyle(failed == nil ? Palette.inkSecondary : Palette.caution)
                if let whatsNew {
                    WhatsNewLine(state: whatsNew)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel("\(name), \(facts)" + (failed.map { ", \($0)" } ?? "") + spokenNews)
            Spacer(minLength: 8)
            // A fixed place for the control, so Update, its progress, the result and
            // Retry share it without moving anything else.
            action()
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .frame(minWidth: 120, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, whatsNew == nil ? 0 : 8)
        .frame(minHeight: Metrics.rowHeight)
    }

    private var spokenNews: String {
        whatsNew.map { WhatsNewLine.spoken($0) } ?? ""
    }
}

/// The reason an update failed, in a popover from a real button.
private struct FailureDetails: View {
    let reason: String
    @State private var shows = false

    var body: some View {
        Button("Details", systemImage: "info.circle") { shows = true }
            .labelStyle(.iconOnly)
            .buttonStyle(PointerButtonStyle(.borderless))
            .foregroundStyle(Palette.inkSecondary)
            .help(reason)
            .accessibilityLabel("Why the update failed")
            .popover(isPresented: $shows, arrowEdge: .bottom) {
                Text(reason)
                    .font(.callout)
                    .selectableText()
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(width: 300, alignment: .leading)
            }
    }
}
