import BrimCore
import BrimProtocol
@testable import BrimUI
import XCTest

private actor AppsStub: BrimServiceProtocol {
    var apps: [InstalledApplication]
    var footprints: [String: Footprint]
    private(set) var inspectCalls: [String] = []
    /// Blocks `inspect` until released, so cancellation can be exercised.
    private var gate: CheckedContinuation<Void, Never>?
    private var gated = false
    private(set) var preloadCalls: [(String, Bool)] = []
    private var preloadHeld = false
    private var preloadGate: CheckedContinuation<Void, Never>?

    init(apps: [InstalledApplication], footprints: [String: Footprint] = [:], gated: Bool = false) {
        self.apps = apps
        self.footprints = footprints
        self.gated = gated
    }

    func installedApplications() async throws -> [InstalledApplication] {
        apps
    }

    func inspect(identity: Identity) async throws -> Footprint {
        inspectCalls.append(identity.name)
        if identity.name == "Unreadable" {
            throw URLError(.noPermissionsToReadFile)
        }
        if gated {
            await withCheckedContinuation { gate = $0 }
        }
        return footprints[identity.name] ?? Footprint(identity: identity, items: [])
    }

    func release() {
        gate?.resume(); gate = nil
    }

    func calls() -> [String] {
        inspectCalls
    }

    func preloadApplication(identity: Identity, includeReview: Bool) async {
        preloadCalls.append((identity.name, includeReview))
        if preloadHeld {
            await withCheckedContinuation { preloadGate = $0 }
        }
    }

    func holdPreloads() {
        preloadHeld = true
    }

    func releasePreloads() {
        preloadHeld = false
        preloadGate?.resume()
        preloadGate = nil
    }

    func plan(intent _: PlanIntent) async throws -> Plan {
        throw Stub.unavailable
    }

    func requestApproval(planId _: UUID, requesterIdentity _: String) async throws -> ApprovalRequestReceipt {
        throw Stub.unavailable
    }

    func apply(planId _: UUID, token _: ApprovalToken) async throws {
        throw Stub.unavailable
    }

    func verify(planId _: UUID) async throws -> VerificationResult {
        throw Stub.unavailable
    }

    func history() async throws -> [Plan] {
        []
    }

    func undo(planId _: UUID) async throws {
        throw Stub.unavailable
    }

    func leftovers() async throws -> [Leftover] {
        []
    }

    func recoverableItems() async throws -> [RecoverableItem] {
        []
    }
}

private enum Stub: Error { case unavailable }

private func app(_ name: String, bundleID: String? = nil, protected: Bool = false) -> InstalledApplication {
    InstalledApplication(
        identity: Identity(bundleID: bundleID ?? "com.test.\(name.lowercased())", name: name),
        url: URL(fileURLWithPath: "/Applications/\(name).app"),
        bundleSizeBytes: 1024,
        isSystemProtected: protected
    )
}

private func item(
    _ path: String,
    mechanism: String,
    tier: EvidenceTier,
    bytes: Int64,
    sentence: String = "because"
) -> FootprintItem {
    FootprintItem(
        evidence: Evidence(url: URL(fileURLWithPath: path), tier: tier, mechanism: mechanism, humanSentence: sentence),
        sizeBytes: bytes,
        capability: .ok
    )
}

@MainActor
final class ApplicationsModelTests: XCTestCase {
    func testPreloadingStagesRecentReviewsBeforeRemainingFootprintsAndSkipsProtectedApps() async {
        let apps = (0 ..< 10).map { app("App\($0)") } + [app("System", protected: true)]
        let stub = AppsStub(apps: apps)
        let model = ApplicationsModel()
        await model.load(service: stub)
        await model.preload(service: stub)
        let calls = await stub.preloadCalls
        XCTAssertEqual(calls.map(\.0), (0 ..< 10).map { "App\($0)" })
        XCTAssertEqual(calls.map(\.1), Array(repeating: true, count: 8) + [false, false])
        XCTAssertFalse(model.isInspecting)
    }

    func testReadAheadLeavesRoomForForegroundInspections() async {
        let stub = AppsStub(apps: (0 ..< 100).map { app("App\($0)") })
        let model = ApplicationsModel()
        await model.load(service: stub)
        await model.preload(service: stub)
        let calls = await stub.preloadCalls
        XCTAssertEqual(calls.count, 32)
        XCTAssertEqual(calls.filter(\.1).count, 8)
    }

    func testLeavingThePreloadScopeDoesNotQueueTheRemainingApps() async {
        let stub = AppsStub(apps: [app("Alpha"), app("Beta"), app("Gamma")])
        let model = ApplicationsModel()
        await model.load(service: stub)
        await stub.holdPreloads()
        let task = Task { await model.preload(service: stub) }
        for _ in 0 ..< 200 {
            if await !stub.preloadCalls.isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        task.cancel()
        await stub.releasePreloads()
        await task.value
        let calls = await stub.preloadCalls
        XCTAssertEqual(calls.map(\.0), ["Alpha"])
    }

    /// Command-click marks apps for one review, as in Finder: the app
    /// already selected is the first mark, one mark is just a selection, and
    /// an app that is part of macOS cannot be marked.
    func testMarkingSeveralAppsForOneReview() {
        let model = ApplicationsModel()
        let alpha = app("Alpha"), beta = app("Beta"), gamma = app("Gamma"), system = app("Safari", protected: true)
        model.select(alpha)
        model.toggleMark(beta)
        XCTAssertEqual(model.marked.map(\.name), ["Alpha", "Beta"])
        model.toggleMark(system)
        XCTAssertEqual(model.marked.count, 2, "part of macOS is not marked")
        model.toggleMark(gamma)
        XCTAssertEqual(model.marked.count, 3)
        model.toggleMark(beta)
        model.toggleMark(gamma)
        XCTAssertTrue(model.marked.isEmpty, "one mark is a selection")
        XCTAssertEqual(model.selected?.name, "Alpha")
        model.toggleMark(beta)
        model.select(gamma)
        XCTAssertTrue(model.marked.isEmpty, "a plain click ends marking")
    }

    /// The Select button: a click ticks rather than opens, one tick is
    /// allowed while choosing, the open app starts ticked, and Done or a
    /// plain selection ends it.
    func testChoosingTicksAppsOneClickAtATime() {
        let model = ApplicationsModel()
        let alpha = app("Alpha"), beta = app("Beta"), system = app("Safari", protected: true)
        model.select(alpha)
        model.startChoosing()
        XCTAssertEqual(model.marked.map(\.name), ["Alpha"])
        model.toggleChoice(alpha)
        XCTAssertTrue(model.marked.isEmpty)
        XCTAssertTrue(model.isChoosing, "no ticks is still choosing")
        model.toggleChoice(beta)
        model.toggleChoice(system)
        XCTAssertEqual(model.marked.map(\.name), ["Beta"])
        model.stopChoosing()
        XCTAssertFalse(model.isChoosing)
        XCTAssertTrue(model.marked.isEmpty)
        model.startChoosing()
        model.select(beta)
        XCTAssertFalse(model.isChoosing)
    }

    func testATableSelectionOfSeveralRowsMarksThem() {
        let model = ApplicationsModel()
        model.mark([app("Alpha"), app("Beta")])
        XCTAssertEqual(model.marked.count, 2)
        model.mark([app("Alpha"), app("Safari", protected: true)])
        XCTAssertTrue(model.marked.isEmpty)
        XCTAssertEqual(model.selected?.name, "Alpha")
    }

    func testSearchCombinesDeveloperAndNameAndRefreshesGroups() async {
        var demo = app("Café")
        demo.developer = "Example Works"
        let model = ApplicationsModel()
        await model.load(service: AppsStub(apps: [demo, app("Other")]))
        model.searchText = "works  CAFE"
        XCTAssertEqual(model.visibleApplications, [demo])
        XCTAssertEqual(model.groups(by: .developer).first?.title, "Example Works")
        demo.developer = "Studio"
        await model.load(service: AppsStub(apps: [demo]))
        XCTAssertTrue(model.visibleApplications.isEmpty)
        XCTAssertTrue(model.groups(by: .developer).isEmpty)
        model.searchText = ""
        XCTAssertEqual(model.groups(by: .developer).first?.title, "Studio")
    }

    func testReloadRefreshesSelectedBuildAndDropsReplacedMarks() async {
        let model = ApplicationsModel()
        var demo = app("Demo")
        let other = app("Other")
        await model.load(service: AppsStub(apps: [demo, other]))
        model.select(demo)
        model.startChoosing()
        model.toggleChoice(other)
        demo.buildVersion = "42"
        await model.load(service: AppsStub(apps: [demo, app("Other", bundleID: "org.example.new")]))
        XCTAssertEqual(model.selected?.buildVersion, "42")
        XCTAssertEqual(model.marked, [demo])
        XCTAssertTrue(model.isChoosing)
        await model.load(service: AppsStub(apps: [app("Demo", bundleID: "org.example.replacement")]))
        XCTAssertNil(model.selected)
        XCTAssertTrue(model.marked.isEmpty)
    }

    func testSearchMatchesNameOrBundleIdentifier() async {
        let model = ApplicationsModel()
        await model.load(service: AppsStub(apps: [
            app("Figma", bundleID: "com.figma.Desktop"),
            app("Xcode", bundleID: "com.apple.dt.Xcode")
        ]))

        model.searchText = "figma"
        XCTAssertEqual(model.visibleApplications.map(\.name), ["Figma"])

        model.searchText = "apple.dt"
        XCTAssertEqual(model.visibleApplications.map(\.name), ["Xcode"], "Searching by bundle id should work")

        model.searchText = "   "
        XCTAssertEqual(model.visibleApplications.count, 2, "Whitespace is not a query")
    }

    func testSelectingAnotherApplicationDiscardsTheFirstResult() async {
        // Clicking down a list must not leave a slow scan to overwrite the
        // footprint of whatever the user landed on.
        let stub = AppsStub(
            apps: [app("Slow"), app("Fast")],
            footprints: [
                "Slow": Footprint(identity: Identity(bundleID: "s", name: "Slow"),
                                  items: [item("/slow", mechanism: "M", tier: .A, bytes: 1)]),
                "Fast": Footprint(identity: Identity(bundleID: "f", name: "Fast"),
                                  items: [item("/fast", mechanism: "M", tier: .A, bytes: 2)])
            ]
        )

        let model = ApplicationsModel()
        await model.load(service: stub)

        model.select(model.applications.first { $0.name == "Slow" })
        model.select(model.applications.first { $0.name == "Fast" })
        try? await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(model.selected?.name, "Fast")
        XCTAssertEqual(model.footprint?.items.first?.evidence.url.path, "/fast",
                       "The abandoned scan must not land on the new selection")
    }

    func testDeselectingClearsTheFootprint() async {
        let model = ApplicationsModel()
        await model.load(service: AppsStub(apps: [app("App")]))
        model.select(model.applications.first)
        try? await Task.sleep(for: .milliseconds(50))

        model.select(nil)
        XCTAssertNil(model.selected)
        XCTAssertNil(model.footprint)
        XCTAssertFalse(model.isInspecting)
    }

    func testASystemApplicationCannotBeUninstalledAndSaysWhy() async {
        let model = ApplicationsModel()
        await model.load(service: AppsStub(apps: [app("Safari", bundleID: "com.apple.Safari", protected: true)]))
        model.select(model.applications.first)

        XCTAssertEqual(
            model.uninstallBlockedReason,
            "macOS protects this application. It is part of the system and cannot be removed."
        )
    }

    func testAnOrdinaryApplicationCanBeUninstalled() async {
        let model = ApplicationsModel()
        await model.load(service: AppsStub(apps: [app("Figma")]))
        model.select(model.applications.first)

        XCTAssertNotNil(model.selected)
        XCTAssertNil(model.uninstallBlockedReason)
    }

    /// A footprint that could not be read is the inspector's to report.
    func testAFailedInspectionIsTheInspectorsToSay() async throws {
        let model = ApplicationsModel()
        await model.load(service: AppsStub(apps: [app("Unreadable"), app("Figma")]))
        model.select(model.applications.first { $0.name == "Unreadable" })
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertNotNil(model.inspectionError)
        XCTAssertNil(model.footprint)
        XCTAssertNil(model.errorMessage, "The list itself was read")

        model.select(model.applications.first { $0.name == "Figma" })
        XCTAssertNil(model.inspectionError)
    }

    func testAFailedListingIsReported() async {
        let model = ApplicationsModel()
        await model.load(service: FailingAppsService())

        XCTAssertTrue(model.applications.isEmpty)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isLoading)
    }
}
