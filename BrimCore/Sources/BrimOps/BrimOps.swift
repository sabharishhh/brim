import BrimCore
import Foundation
import Darwin

public struct SafeOps {
    
    /// Check the item relative to its opened parent and move it without overwriting a destination.
    public static func renameSecurely(
        targetPath: String,
        expectedDev: Int32,
        expectedIno: UInt64,
        destFd: Int32,
        destName: String
    ) throws {
        let targetURL = URL(fileURLWithPath: targetPath)
        let parentPath = targetURL.deletingLastPathComponent().path
        let itemName = targetURL.lastPathComponent
        
        // Open parent directory, disallowing symlinks
        let parentFd = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard parentFd >= 0 else {
            throw SafeOpsError.failedToOpenParent(errno)
        }
        defer { close(parentFd) }
        
        try verifyParentDescriptor(parentFd, expectedPath: parentPath)
        
        // Stat the item relative to parent using AT_SYMLINK_NOFOLLOW
        var statBuf = stat()
        let statResult = fstatat(parentFd, itemName, &statBuf, AT_SYMLINK_NOFOLLOW)
        guard statResult == 0 else {
            throw SafeOpsError.failedToStat(errno)
        }
        
        // Verify fingerprint
        guard statBuf.st_dev == expectedDev && statBuf.st_ino == expectedIno else {
            throw SafeOpsError.fingerprintMismatch
        }
        
        // Rename the item into the secure destination
        let renameResult = renameatx_np(parentFd, itemName, destFd, destName, UInt32(RENAME_EXCL))
        guard renameResult == 0 else {
            let err = errno
            if err == EXDEV {
                throw SafeOpsError.crossDeviceLink
            }
            throw SafeOpsError.failedToRename(err)
        }
    }
    
    /// Securely verifies that a target path matches expectedDev and expectedIno using parent-fd fstatat without following symlinks.
    public static func verifyTargetFingerprint(
        targetPath: String,
        expectedDev: Int32,
        expectedIno: UInt64
    ) throws {
        let targetURL = URL(fileURLWithPath: targetPath)
        let parentPath = targetURL.deletingLastPathComponent().path
        let itemName = targetURL.lastPathComponent
        
        let parentFd = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard parentFd >= 0 else {
            throw SafeOpsError.failedToOpenParent(errno)
        }
        defer { close(parentFd) }
        
        try verifyParentDescriptor(parentFd, expectedPath: parentPath)
        
        var statBuf = stat()
        let statResult = fstatat(parentFd, itemName, &statBuf, AT_SYMLINK_NOFOLLOW)
        guard statResult == 0 else {
            throw SafeOpsError.failedToStat(errno)
        }
        
        guard statBuf.st_dev == expectedDev && statBuf.st_ino == expectedIno else {
            throw SafeOpsError.fingerprintMismatch
        }
    }
}

public extension SafeOps {
    /// Moves an item to the Trash safely. It is first renamed into an isolated
    /// folder on the same volume, so a path swapped after the fingerprint check
    /// cannot redirect the move, then given its original name back so the
    /// Trash shows something recognisable. Finder's Put Back does not work, as
    /// macOS records the isolated folder as the origin; Brim restores from the
    /// trashed URL its journal records.
    static func trashItem(
        targetPath: String,
        expectedDev: Int32,
        expectedIno: UInt64
    ) throws -> URL? {
        let targetURL = URL(fileURLWithPath: targetPath)
        return try trashItem(at: targetURL, expectedDev: expectedDev, expectedIno: expectedIno, move: moveToTrash)
    }

    internal static func trashItem(
        at targetURL: URL, expectedDev: Int32, expectedIno: UInt64, move: (URL) throws -> URL?
    ) throws -> URL? {
        let targetPath = targetURL.path
        let fm = FileManager.default
        let volumeURL = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: targetURL, create: true)
        // Only remove an empty directory. A failed move may still need recovery.
        defer { _ = rmdir(volumeURL.path) }
        
        let destFd = open(volumeURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard destFd >= 0 else {
            throw SafeOpsError.failedToOpenParent(errno)
        }
        defer { close(destFd) }
        try verifyParentDescriptor(destFd, expectedPath: volumeURL.path)
        
        let destName = UUID().uuidString
        try renameSecurely(targetPath: targetPath, expectedDev: expectedDev, expectedIno: expectedIno, destFd: destFd, destName: destName)
        
        let isolatedURL = volumeURL.appendingPathComponent(destName)

        let originalName = targetURL.lastPathComponent
        var toTrash = isolatedURL
        if Self.isUsableTrashName(originalName) {
            let namedURL = volumeURL.appendingPathComponent(originalName)
            // The isolation folder is fresh, so there is nothing to collide with;
            // trashing under the UUID still beats not trashing.
            if (try? fm.moveItem(at: isolatedURL, to: namedURL)) != nil {
                toTrash = namedURL
            }
        }

        do {
            try verifyTargetFingerprint(targetPath: toTrash.path, expectedDev: expectedDev, expectedIno: expectedIno)
            return try move(toTrash)
        } catch {
            try putBackAfterFailure(toTrash, target: targetPath)
            throw error
        }
    }

    private static func putBackAfterFailure(_ staged: URL, target: String) throws {
        do {
            try restoreItem(from: staged.path, to: target)
        } catch {
            throw SafeOpsError.recoveryNeeded(staged.path)
        }
    }

    /// Deletes for good something a removal put in the Trash. Only an item
    /// directly inside a Trash folder is accepted, so a tampered or moved URL
    /// reaches nothing else. A link is removed as a link. Already gone is not an
    /// error.
    static func deleteFromTrash(_ url: URL, expected: TargetFingerprint? = nil) throws {
        let path = url.standardizedFileURL.path
        guard isInTrash(path) else {
            throw NSError(domain: "SafeOps", code: Int(EPERM), userInfo: [
                NSLocalizedDescriptionKey: "\(url.lastPathComponent) is no longer in the Trash."
            ])
        }
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT {
                return
            }
            throw SafeOpsError.failedToStat(errno)
        }
        try deleteItem(targetPath: path, expectedDev: expected?.dev ?? info.st_dev,
                       expectedIno: expected?.ino ?? info.st_ino)
    }

    /// Directly inside the person's Trash, a volume's Trash, or, under
    /// tests, the stand-in Trash a test's removals landed in.
    static func isInTrash(_ path: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        if parent == home.standardizedFileURL.path || parent == home.resolvingSymlinksInPath().path {
            return true
        }
        if parent.hasSuffix("/.Trashes/\(getuid())") {
            return true
        }
        #if DEBUG
            let container = (parent as NSString).deletingLastPathComponent
            if container == standInTrash()?.standardizedFileURL.path {
                return true
            }
        #endif
        return false
    }

    #if DEBUG
        /// Where a test's trashed items go instead of the real Trash, which
        /// `FileManager.trashItem` always means. Detected rather than configured,
        /// so no test has to opt in, and compiled out of release builds.
        nonisolated(unsafe) private static var standInTrashURL: URL?
        private static let standInTrashLock = NSLock()

        internal static func standInTrash() -> URL? {
            guard NSClassFromString("XCTestCase") != nil else { return nil }
            standInTrashLock.lock()
            defer { standInTrashLock.unlock() }
            if let existing = standInTrashURL {
                return existing
            }
            let url = makeStandInTrash()
            standInTrashURL = url
            return url
        }
    #endif

    /// Whether a basename is safe as a file name in the isolation folder: it
    /// must not escape the folder or name the folder itself.
    static func isUsableTrashName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.utf8.contains(0)
    }
    
    /// Removes an item for good, with the same discipline as `trashItem`:
    /// verify the fingerprint, rename into an isolated folder on the same
    /// volume, then destroy it. There is no Trash copy afterwards, so the
    /// isolation matters even more.
    static func deleteItem(
        targetPath: String,
        expectedDev: Int32,
        expectedIno: UInt64
    ) throws {
        let targetURL = URL(fileURLWithPath: targetPath)
        let fm = FileManager.default

        let isolationURL = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: targetURL, create: true)
        defer { _ = rmdir(isolationURL.path) }

        let destFd = open(isolationURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard destFd >= 0 else {
            throw SafeOpsError.failedToOpenParent(errno)
        }
        defer { close(destFd) }
        try verifyParentDescriptor(destFd, expectedPath: isolationURL.path)

        let destName = UUID().uuidString
        try renameSecurely(targetPath: targetPath, expectedDev: expectedDev, expectedIno: expectedIno, destFd: destFd, destName: destName)

        // Isolated and unreachable by its original path, so removing it cannot
        // follow a link planted at the target.
        let isolatedURL = isolationURL.appendingPathComponent(destName)
        do {
            try verifyTargetFingerprint(targetPath: isolatedURL.path, expectedDev: expectedDev,
                                        expectedIno: expectedIno)
            try fm.removeItem(at: isolatedURL)
        } catch {
            try putBackAfterFailure(isolatedURL, target: targetPath)
            throw error
        }
    }

    /// Restores an item from the Trash to its original place, opening the
    /// destination's parent with `O_NOFOLLOW | O_DIRECTORY` and using `renameat`
    /// so a link cannot redirect it.
    static func restoreItem(
        from sourcePath: String,
        to destPath: String,
        expected: TargetFingerprint? = nil
    ) throws {
        let destURL = URL(fileURLWithPath: destPath)
        let parentURL = destURL.deletingLastPathComponent()
        
        let parentFd = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard parentFd >= 0 else {
            throw SafeOpsError.failedToOpenParent(errno)
        }
        defer { close(parentFd) }
        try verifyParentDescriptor(parentFd, expectedPath: parentURL.path)
        
        var source = stat()
        if expected == nil, lstat(sourcePath, &source) != 0 {
            throw SafeOpsError.failedToStat(errno)
        }
        do {
            try renameSecurely(targetPath: sourcePath, expectedDev: expected?.dev ?? source.st_dev,
                               expectedIno: expected?.ino ?? source.st_ino, destFd: parentFd,
                               destName: destURL.lastPathComponent)
        } catch SafeOpsError.failedToRename(EEXIST) {
            throw SafeOpsError.pathOccupied
        }
    }
    
    /// Returns the free space in bytes on the volume containing the given path.
    static func freeSpace(onPath path: String) throws -> Int64 {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        
        // Fallback to statfs
        var statBuf = statfs()
        guard statfs(path, &statBuf) == 0 else {
            throw SafeOpsError.failedToStat(errno)
        }
        return Int64(statBuf.f_bavail) * Int64(statBuf.f_bsize)
    }

    /// Checks an opened directory descriptor matches the expected parent path,
    /// allowing only macOS's standard root links (`/var`, `/tmp`, `/etc` into
    /// `/private`) and refusing any other link on the way.
    private static func verifyParentDescriptor(_ fd: Int32, expectedPath: String) throws {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) != -1 else {
            throw SafeOpsError.failedToOpenParent(errno)
        }
        let resolvedPath = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        
        if expectedPath == resolvedPath {
            return
        }
        
        // `/private` is allowed only for paths under those standard roots.
        let isSystemPrivateSymlink = expectedPath.hasPrefix("/var/") || expectedPath == "/var" ||
            expectedPath.hasPrefix("/tmp/") || expectedPath == "/tmp" ||
            expectedPath.hasPrefix("/etc/") || expectedPath == "/etc"
        
        if isSystemPrivateSymlink {
            let prefixed = "/private" + expectedPath
            if prefixed == resolvedPath {
                return
            }
        } else if expectedPath.hasPrefix("/private/") {
            let stripped = String(expectedPath.dropFirst("/private".count))
            if stripped == resolvedPath {
                return
            }
        }
        
        throw SafeOpsError.failedToOpenParent(ELOOP)
    }
}

#if DEBUG
    extension SafeOps {
        /// A new stand-in Trash, emptied when the test process exits.
        private static func makeStandInTrash() -> URL {
            let url = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("brim-test-trash-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            atexit { SafeOps.clearStandInTrash() }
            return url
        }

        /// Empties the stand-in Trash as the test process exits, retracting Launch
        /// Services records first, because deleting a bundle does not unregister it.
        static func clearStandInTrash() {
            guard let url = standInTrashURL else { return }
            let fileManager = FileManager.default
            if let walk = fileManager.enumerator(at: url, includingPropertiesForKeys: nil) {
                for case let item as URL in walk where item.pathExtension == "app" {
                    walk.skipDescendants()
                    let retract = Process()
                    retract.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework"
                        + "/Frameworks/LaunchServices.framework/Support/lsregister")
                    retract.arguments = ["-u", item.path]
                    retract.standardOutput = FileHandle.nullDevice
                    retract.standardError = FileHandle.nullDevice
                    try? retract.run()
                    retract.waitUntilExit()
                }
            }
            try? fileManager.removeItem(at: url)
        }
    }
#endif

extension SafeOps {
    private static func moveToTrash(_ toTrash: URL) throws -> URL? {
        let files = FileManager.default
        #if DEBUG
            if let stand = Self.standInTrash() {
                // Its own name in a folder of its own, as the real Trash keeps it.
                let slot = stand.appendingPathComponent(UUID().uuidString)
                try files.createDirectory(at: slot, withIntermediateDirectories: true)
                let landing = slot.appendingPathComponent(toTrash.lastPathComponent)
                try files.moveItem(at: toTrash, to: landing)
                return landing
            }
        #endif
        var resultingURL: NSURL?
        try files.trashItem(at: toTrash, resultingItemURL: &resultingURL)
        return resultingURL as URL?
    }
}
