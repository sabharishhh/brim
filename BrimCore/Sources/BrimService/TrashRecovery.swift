import BrimCore
import BrimOps
import Foundation

extension JournalEntry {
    struct TrashItem {
        let step: Step
        let url: URL
        let fingerprint: TargetFingerprint

        func verify() throws {
            try SafeOps.verifyTargetFingerprint(targetPath: url.path, expectedDev: fingerprint.dev,
                                                expectedIno: fingerprint.ino)
        }
    }

    /// A Trash name can be reused after Finder empties it. Check every saved
    /// item before moving the first, then recheck it at the point of use.
    func trashItems(for plan: Plan, allowMissing: Bool = false) throws -> [TrashItem] {
        guard planId == plan.planId else { throw SafeOpsError.fingerprintMismatch }
        var items: [TrashItem] = []
        var missing: [String] = []
        var pending = (stepTrashedURLs ?? [:]).filter { restoreOutcomes?[$0.key] != "ok" }
        for step in plan.steps {
            guard let url = pending.removeValue(forKey: step.index) else { continue }
            guard step.kind == .trashPath || step.kind == .removeLaunchdPlist,
                  step.effectiveDisposition == .trash, let fingerprint = step.targetFingerprint,
                  url.isFileURL, SafeOps.isInTrash(url.path)
            else { throw SafeOpsError.fingerprintMismatch }
            if PathObservation.observe(url.path).isAbsent {
                missing.append(step.target)
                continue
            }
            let item = TrashItem(step: step, url: url, fingerprint: fingerprint)
            try item.verify()
            items.append(item)
        }
        guard pending.isEmpty else { throw SafeOpsError.fingerprintMismatch }
        if !allowMissing, !missing.isEmpty {
            throw BrimService.UndoError.noLongerInTrash(targets: missing)
        }
        return items
    }
}
