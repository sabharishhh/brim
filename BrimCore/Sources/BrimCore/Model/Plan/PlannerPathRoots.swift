import Foundation

extension Planner {
    struct Selection {
        var items: [EvaluatedItem]
        var fingerprints: [String: TargetFingerprint] = [:]
        var locked: Set<String> = []

        init(_ input: [EvaluatedItem]) {
            items = input
            var protectedParents = Set<String>()
            for (index, item) in input.enumerated() {
                let url = item.footprintItem.evidence.url
                if let reason = exclusion(for: item) {
                    items[index] = item.keeping(reason)
                }
                guard items[index].selection != .selected else { continue }
                // A selected component moves with its app even if the helper
                // cannot move that component separately.
                let component = item.selection == .selected && item.footprintItem.capability == .needsHelper
                var parent = (url.standardizedFileURL.path as NSString).deletingLastPathComponent
                while !parent.isEmpty, parent != "/" {
                    if component, ApplicationBundle.isBundle(atPath: parent) {
                        break
                    }
                    protectedParents.insert(parent)
                    parent = (parent as NSString).deletingLastPathComponent
                }
            }
            guard !protectedParents.isEmpty else { return }
            for (index, item) in items.enumerated() where item.selection == .selected {
                if protectedParents.contains(item.footprintItem.evidence.url.standardizedFileURL.path) {
                    items[index] = item.keeping("This folder contains an item that will be kept.")
                }
            }
        }

        private mutating func exclusion(for item: EvaluatedItem) -> String? {
            let file = item.footprintItem
            let path = file.evidence.url.path
            let restricted = HelperScope.signInFolders.contains((path as NSString).deletingLastPathComponent)
                || (item.selection == .selected && file.capability == .needsHelper)
            if restricted, let kept = HelperScope.keptOut(path, bytes: file.sizeBytes) {
                return kept.reason
            }
            guard item.selection == .selected else { return nil }
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            if let lock = ArtifactLock.lock(for: info) {
                guard lock.canBeCleared else { return "macOS locked this. Brim cannot unlock it." }
                locked.insert(path)
            }
            let time = info.st_mtimespec
            let modified = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
            fingerprints[path] = TargetFingerprint(dev: info.st_dev, ino: info.st_ino, mtime: modified)
            return nil
        }
    }

    /// Look up path components instead of comparing every selected item.
    package static func hasAncestor(of path: String, in roots: Set<String>) -> Bool {
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty, parent != "/" {
            if roots.contains(parent) {
                return true
            }
            let next = (parent as NSString).deletingLastPathComponent
            guard next != parent else { break }
            parent = next
        }
        return false
    }
}

private extension EvaluatedItem {
    func keeping(_ reason: String) -> EvaluatedItem {
        EvaluatedItem(footprintItem: footprintItem, selection: .excluded(reason: reason), costOfError: costOfError)
    }
}
