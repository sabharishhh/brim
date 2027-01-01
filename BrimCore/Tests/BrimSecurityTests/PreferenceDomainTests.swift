@testable import BrimOps
import XCTest

/// Preference domains, and the daemon that writes them back.
final class PreferenceDomainTests: XCTestCase {
    func testOnlyTheUsersOwnPreferencesCanRefreshTheDomain() {
        let home = URL(fileURLWithPath: "/Users/test")
        let name = "org.example.editor.plist"
        XCTAssertEqual(PreferenceDomains.userDomain(at: home.path + "/Library/Preferences/" + name, home: home),
                       "org.example.editor")
        let unrelated = ["/Library/Preferences", "/Users/test/Documents/Preferences",
                         "/Users/test/Library/Containers/Example/Data/Library/Preferences"]
        for folder in unrelated {
            XCTAssertNil(PreferenceDomains.userDomain(at: folder + "/" + name, home: home))
        }
    }

    func testEmptyStubRejectsLinksAndPipes() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let file = folder.appendingPathComponent("empty.plist")
        try PropertyListSerialization.data(fromPropertyList: [:], format: .xml, options: 0).write(to: file)
        let link = folder.appendingPathComponent("link")
        try files.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertFalse(PreferenceDomains.isEmptyStub(atPath: link.path))
        let pipe = folder.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertFalse(PreferenceDomains.isEmptyStub(atPath: pipe.path))
    }

    func testAnOrdinaryPreferencesFileNamesItsDomain() {
        XCTAssertEqual(
            PreferenceDomains.domain(
                forPlistAt: "/Users/x/Library/Preferences/com.example.app.plist"
            ),
            "com.example.app"
        )
    }

    func testAByHostFileStripsTheHardwareIdentifier() {
        // The domain is the part before the UUID; leaving it on would ask
        // cfprefsd about a domain that does not exist.
        XCTAssertEqual(
            PreferenceDomains.domain(
                forPlistAt: "/Users/x/Library/Preferences/ByHost/"
                    + "com.example.app.00000000-0000-1000-8000-0123456789AB.plist"
            ),
            "com.example.app"
        )
    }

    func testSomethingThatIsNotAPreferencesFileHasNoDomain() {
        XCTAssertNil(PreferenceDomains.domain(forPlistAt: "/Users/x/Library/Caches/thing.plist"))
        XCTAssertNil(PreferenceDomains.domain(forPlistAt: "/Library/LaunchAgents/com.x.plist"))
        XCTAssertNil(PreferenceDomains.domain(forPlistAt: "/Users/x/Library/Preferences/notes.txt"))
    }

    func testTheGlobalDomainIsNeverTouched() {
        // Clearing .GlobalPreferences resets system-wide settings that
        // belong to no application at all.
        XCTAssertFalse(PreferenceDomains.isPlausibleDomain(".GlobalPreferences"))
        XCTAssertFalse(PreferenceDomains.isPlausibleDomain("Apple.Global.Domain"))
        XCTAssertFalse(PreferenceDomains.isPlausibleDomain("kCFPreferencesAnyApplication"))
        XCTAssertNil(PreferenceDomains.userDomain(at: "/Users/test/Library/Preferences/.GlobalPreferences.plist",
                                                  home: URL(fileURLWithPath: "/Users/test")))
        XCTAssertTrue(PreferenceDomains.isPlausibleDomain("com.example.app"))
    }

    func testNothingWithoutADotIsADomain() {
        XCTAssertFalse(PreferenceDomains.isPlausibleDomain("notadomain"))
        XCTAssertFalse(PreferenceDomains.isPlausibleDomain("/etc/passwd"))
        XCTAssertFalse(PreferenceDomains.isPlausibleDomain(""))
    }
}
