import Foundation

/// Recognize preferences files and refresh the current user's store after removal.
public enum PreferenceDomains {
    /// Whether a path is a preferences file directly inside a `Preferences`
    /// folder, and its domain. A ByHost file's hardware UUID is stripped.
    public static func domain(forPlistAt path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension == "plist" else { return nil }

        let parent = url.deletingLastPathComponent().lastPathComponent
        guard parent == "Preferences" || parent == "ByHost" else { return nil }

        var name = url.deletingPathExtension().lastPathComponent
        guard !name.isEmpty else { return nil }

        if parent == "ByHost" {
            // com.example.app.00000000-0000-1000-8000-XXXXXXXXXXXX.plist
            let parts = name.split(separator: ".")
            if let last = parts.last, isHardwareIdentifier(String(last)) {
                name = parts.dropLast().joined(separator: ".")
            }
        }
        guard !name.isEmpty, name.contains(".") else { return nil }
        return name
    }

    /// A ByHost suffix: a UUID, or the older bare MAC address form.
    static func isHardwareIdentifier(_ candidate: String) -> Bool {
        if UUID(uuidString: candidate) != nil {
            return true
        }
        return candidate.count == 12
            && candidate.allSatisfy(\.isHexDigit)
    }

    /// Refresh only the reviewed store, after its original file is safe.
    /// A container or another folder named Preferences is a different store.
    public static func refreshAfterRemoval(at path: String) -> Bool? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let domain = userDomain(at: path, home: home) else { return nil }
        guard lstatMissing(path) else { return false }
        let host = path.contains("/Preferences/ByHost/") ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
        let application = domain as CFString
        guard CFPreferencesSynchronize(application, kCFPreferencesCurrentUser, host) else { return false }
        let keys = CFPreferencesCopyKeyList(application, kCFPreferencesCurrentUser, host)
        return keys.map { CFArrayGetCount($0) == 0 } ?? true
    }

    private static func lstatMissing(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    static func userDomain(at path: String, home: URL) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        let preferences = home.appendingPathComponent("Library/Preferences").path
        guard parent == preferences || parent == preferences + "/ByHost",
              let domain = domain(forPlistAt: path), isPlausibleDomain(domain)
        else { return nil }
        return domain
    }

    /// A preference daemon can recreate an empty dictionary. Never follow a
    /// replacement link, block on a pipe, or load an entire large file.
    public static func isEmptyStub(atPath path: String) -> Bool {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 4096 else { return false }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        guard count == data.count,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return plist.isEmpty
    }

    public static func isPlausibleDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty, domain.contains("."), !domain.contains("/") else { return false }
        let forbidden = [
            ".globalpreferences",
            "kcfpreferencesanyapplication",
            "apple.global.domain"
        ]
        return !forbidden.contains(domain.lowercased())
    }
}
