@testable import BrimCore
import Foundation
import XCTest

final class PlannerNestingTests: XCTestCase {
    /// A large review keeps independent siblings and emits a containing removal
    /// once, without comparing every item with every path.
    func testLargeReviewKeepsSiblingsAndCollapsesSelectedDescendants() {
        let siblings = (0 ..< 2800).map { row("/tmp/review/cache-\($0)") }
        let items = siblings + [
            row("/tmp/review/host"), row("/tmp/review/host/contents/data"),
            row("/tmp/review/hostname/contents/data"),
            row("/tmp/review/kept", selection: .unselected),
            row("/tmp/review/kept/selected"), row("/tmp/review/host")
        ]
        let plan = plan(items)
        let paths = plan.steps.filter { $0.kind == .trashPath }.map(\.target)
        XCTAssertEqual(paths.count, 2803)
        XCTAssertEqual(Array(paths.prefix(2800)), siblings.map(\.footprintItem.evidence.url.path))
        XCTAssertTrue(paths.contains("/tmp/review/host"))
        XCTAssertFalse(paths.contains("/tmp/review/host/contents/data"))
        XCTAssertTrue(paths.contains("/tmp/review/hostname/contents/data"))
        XCTAssertTrue(paths.contains("/tmp/review/kept/selected"))
    }

    func testUnavailableChildProtectsOrdinaryFolder() {
        let result = plan([
            row("/tmp/review/data"), row("/tmp/review/data/kept", capability: .needsHelper),
            row("/tmp/review/data/cache")
        ])
        XCTAssertEqual(result.steps.map(\.target), ["/tmp/review/data/cache"])
        XCTAssertEqual(result.expectedTotalBytes, 1)
    }

    func testUnavailablePrivilegedParentDoesNotHideWritableDescendant() {
        let plan = plan([
            row("/tmp/review/protected", capability: .needsHelper),
            row("/tmp/review/protected/writable")
        ])
        XCTAssertEqual(plan.steps.filter { $0.kind == .trashPath }.map(\.target),
                       ["/tmp/review/protected/writable"])
        XCTAssertTrue(plan.excludedItems.contains { $0.target == "/tmp/review/protected" })
    }

    func testKeptDescendantBlocksItsParentsButNotSiblings() {
        for state in [SelectionState.unselected, .excluded(reason: "Shared data")] {
            let result = plan([
                row("/tmp/review/host"), row("/tmp/review/host/data"),
                row("/tmp/review/host/data/shared", selection: state),
                row("/tmp/review/host/data/cache"), row("/tmp/review/host2")
            ])
            XCTAssertEqual(result.steps.map(\.target), ["/tmp/review/host/data/cache", "/tmp/review/host2"])
            XCTAssertEqual(result.expectedTotalBytes, 2)
            XCTAssertEqual(result.excludedItems.count, 3)
        }
    }

    func testCompanionAloneCannotResetHostPermissions() {
        let host = "/tmp/review/Host.app"
        let identity = Identity(bundleID: "org.example.host", name: "Host", bundlePath: host)
        for item in [row(host, selection: .unselected), row(host, capability: .needsHelper)] {
            let footprint = EvaluatedFootprint(identity: identity, items: [row("/tmp/review/Other.app"), item])
            let result = Planner().createPlan(from: footprint,
                                              intent: PlanIntent(type: .uninstall, subjectIdentity: identity),
                                              engineVersion: "test")
            XCTAssertFalse(result.steps.contains { $0.kind == .resetPrivacyGrants })
            XCTAssertEqual(result.expectedTotalBytes, 1)
        }
    }

    private func row(
        _ path: String, selection: SelectionState = .selected, capability: Capability = .ok
    ) -> EvaluatedItem {
        EvaluatedItem(footprintItem: FootprintItem(
            evidence: Evidence(url: URL(fileURLWithPath: path), tier: .A,
                               mechanism: "test", humanSentence: "Application data"),
            sizeBytes: 1, capability: capability
        ), selection: selection, costOfError: .low)
    }

    private func plan(_ items: [EvaluatedItem]) -> Plan {
        let identity = Identity(name: "Example")
        return Planner().createPlan(from: EvaluatedFootprint(identity: identity, items: items),
                                    intent: PlanIntent(type: .uninstall, subjectIdentity: identity),
                                    engineVersion: "test")
    }
}
