import AppKit
import BrimCore
import BrimProtocol
import BrimUI
import SwiftUI

/// Several apps in one review. Each app keeps its own plan and its own
/// report; one press removes them in turn. See `BatchRemovalModel`.
struct BatchRemovalPanel: View {
    let apps: [InstalledApplication]
    let service: any BrimServiceProtocol
    /// Every app has been through its removal.
    var onRemoved: () -> Void = {}
    /// The panel is done with.
    let onFinished: () -> Void
    let onClose: () -> Void

    @StateObject private var model = BatchRemovalModel()
    @State private var started = false

    var body: some View {
        // Regions told apart by space, never by a rule, as in the single review.
        VStack(spacing: 0) {
            header
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(model.entries) { entry in
                        BatchEntryRow(app: entry.app, removal: entry.removal)
                    }
                    if !model.isFinished {
                        Text("To change what is ticked for one app, review it on its own.")
                            .font(.caption)
                            .foregroundStyle(Palette.inkTertiary)
                            .padding(.top, 4)
                    }
                }
                .padding(20)
            }
            footer
        }
        .task {
            started = true
            guard !model.isFinished, model.entries.isEmpty || model.preparedCount < model.entries.count else { return }
            await model.prepare(apps, service: service)
        }
        .onKeyPress(.escape) {
            guard !model.isRemoving else { return .ignored }
            onClose()
            return .handled
        }
    }

    private var header: some View {
        // The title alone on its line; how much goes is said beside the
        // button that removes it.
        HStack(alignment: .center) {
            let count = started ? model.entries.count : apps.count
            Text(count == 1 ? "Review 1 App" : "Review \(count) Apps")
                .font(.brimPageTitle)
                .foregroundStyle(Palette.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            RowAction(symbol: "xmark", help: "Close", action: onClose)
                .disabled(model.isRemoving)
        }
        .padding(20)
    }

    /// "2 removed · 1 needs you", once they have all run.
    private var outcome: String {
        let done = model.entries.filter {
            if case let .verified(result) = $0.removal.phase {
                result.success && RemovalSummary(result: result, plan: $0.removal.plan,
                                                 groups: $0.removal.reviewGroups).isDone
            } else {
                false
            }
        }.count
        let rest = model.entries.count - done
        return ["\(done) removed", rest > 0 ? "\(rest) \(rest == 1 ? "needs" : "need") you" : nil]
            .compactMap(\.self).joined(separator: " · ")
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if !started {
                ProgressView().controlSize(.small).appearsAfterBriefWait()
            } else if model.isPreparing || model.isRemoving {
                let completed = model.isPreparing ? model.preparedCount : model.processedCount
                let total = model.isPreparing ? model.entries.count : model.plannedCount
                let action = model.isPreparing ? "Checking" : "Removing"
                ProgressView(value: Double(completed), total: Double(max(1, total))) {
                    Text("\(action) \(min(completed + 1, total)) of \(total)")
                        .font(.brimFacts)
                        .monospacedDigit()
                }
                .progressViewStyle(.linear)
            } else if model.isFinished {
                Text(outcome).font(.brimFacts).foregroundStyle(Palette.inkSecondary)
                Button("Done", action: onFinished)
                    .capsuleAction(prominent: true)
                    .keyboardShortcut(.defaultAction)
            } else if model.ready.isEmpty {
                Text("No apps are ready to remove").font(.brimFacts)
                Button("Close", action: onClose).capsuleAction()
            } else {
                Text(ByteText.short(model.totalBytes) + " estimated")
                    .font(.brimFacts)
                    .foregroundStyle(Palette.inkSecondary)
                Button(model.ready.count == 1 ? "Remove 1 App" : "Remove \(model.ready.count) Apps") {
                    Task {
                        await model.removeAll(requesterIdentity: NSUserName())
                        onRemoved()
                    }
                }
                .capsuleAction(prominent: true)
            }
        }
        .controlSize(.large)
        .frame(maxWidth: .infinity)
        .padding(20)
    }
}

/// One app in the batch. Observes its own removal, because a model holding
/// other models does not pass their changes on.
private struct BatchEntryRow: View {
    let app: InstalledApplication
    @ObservedObject var removal: UninstallExecutionModel
    @State private var showsItems = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                BrimIcon(source: .bundle(app.url))
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.brimRowTitle)
                        .foregroundStyle(Palette.ink)
                    Text(status)
                        .font(.brimFacts)
                        .monospacedDigit()
                        .foregroundStyle(isTrouble ? Palette.caution : Palette.inkSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if removal.plan != nil {
                    Button(showsItems ? "Hide" : "Details") { showsItems.toggle() }
                        .buttonStyle(PointerButtonStyle(.borderless))
                        .controlSize(.small)
                }
            }
            .accessibilityElement(children: .combine)

            if showsItems {
                if case let .verified(result) = removal.phase {
                    RemovalResultView(result: result, plan: removal.plan, groups: removal.reviewGroups, scrolls: false)
                } else if removal.plan != nil {
                    // Files only, not the records kept alongside them: a privacy reset listed
                    // here read as a file deleted permanently.
                    VStack(alignment: .leading, spacing: 2) {
                        if let installation = removal.plan?.homebrewInstallation {
                            Text(installation.explanation).font(.brimFacts)
                            if let command = installation.manualCommand {
                                Text(command).font(.caption.monospaced()).selectableText()
                            }
                        }
                        ForEach(removal.reviewGroups.flatMap(\.steps), id: \.index) { step in
                            UninstallPlanRow(
                                target: step.target, evidence: step.evidence, bytes: step.expectedBytes,
                                disposition: step.effectiveDisposition, kind: step.kind, tier: step.tier
                            )
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Palette.surface.opacity(0.5), in: .rect(cornerRadius: Metrics.rowRadius))
    }

    private var status: String {
        switch removal.phase {
        case .preparing: return "Checking"
        case .ready:
            guard let plan = removal.plan else { return "Checking" }
            guard removal.canAuthorize else { return "Nothing to remove" }
            let steps = removal.removalSteps.count
            let count = steps == 1 ? "1 item" : "\(steps) items"
            return count + " · " + ByteText.short(plan.expectedTotalBytes) + " estimated"
        case .executing: return "Removing"
        case let .verified(result):
            // The same reading as the result itself: what went leads, and
            // what Brim never had reason to check is not news.
            let summary = RemovalSummary(result: result, plan: removal.plan, groups: removal.reviewGroups)
            if summary.isDone, !result.success {
                return "Removed with issues"
            }
            return summary.isDone ? summary.subline : summary.headline
        case .appliedButUnverified: return "Removed, not checked"
        case let .failed(why): return why
        }
    }

    private var isTrouble: Bool {
        switch removal.phase {
        case .failed, .appliedButUnverified: true
        case let .verified(result):
            !result.success || !RemovalSummary(result: result, plan: removal.plan, groups: removal.reviewGroups).isDone
        default: false
        }
    }
}
