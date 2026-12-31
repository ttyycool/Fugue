import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue

/// A tab's Feishu topics can open in a chosen group instead of the default target.
final class FeishuPaneRouteTests: XCTestCase {
    var suiteName: String!
    var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "fugue-feishu-route-tests-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removeTestSuite(named: suiteName)
        }
        Localization.shared.set(.english)
        super.tearDown()
    }

    private static let dispatchGroup = "oc_dispatch"

    func testWhatANewTabRequestMaySayAboutItsFeishuGroup() {
        XCTAssertThrowsError(try LocalControlRequest(op: "new", args: ["other": .string("x")]).validate())
        XCTAssertThrowsError(try LocalControlRequest(op: "new", args: ["feishu_chat_id": .string("")]).validate())
        XCTAssertThrowsError(try LocalControlRequest(op: "split", args: ["feishu_chat_id": .string("oc_a")]).validate())
        XCTAssertNoThrow(try LocalControlRequest(op: "new", args: ["feishu_chat_id": .string("oc_a")]).validate())
        XCTAssertThrowsError(try LocalControlRequest(
            op: "new",
            args: ["feishu_chat_id": .string("oc_a"), "no_feishu_route": .bool(true)]
        ).validate())
        XCTAssertThrowsError(try LocalControlRequest(op: "new", args: ["no_feishu_route": .string("true")]).validate())
        XCTAssertNoThrow(try LocalControlRequest(op: "new", args: ["no_feishu_route": .bool(true)]).validate())
    }

    @MainActor
    func testBatchApplySessionDefaultToExistingTabsSkipsFlatBoundAndSupportsClear() async throws {
        // The debug harness's preview stands in for the server's routes.
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, modelsProvider: { [model] })
        coordinator.debugTopicRoutingPreviewActive = true
        model.feishuBridge = coordinator

        let tabPlain = try XCTUnwrap(model.newTab(cwd: "/tmp", label: "plain"))
        let tabOther = try XCTUnwrap(model.newTab(cwd: "/tmp", label: "other"))
        let tabFlat = try XCTUnwrap(model.newTab(cwd: "/tmp", label: "flat"))

        _ = try await coordinator.routeTabFromSettings(
            paneID: tabOther.id, to: FeishuDiscoveredChat(id: "oc_other", name: "Other Group", chatMode: "group")
        )
        coordinator.debugPreviewFlatBindings[tabFlat.id] = FeishuGroupBinding(chatID: "oc_flat_team", chatName: "Flat Team", paneID: tabFlat.id)

        let dispatch = FeishuDiscoveredChat(id: Self.dispatchGroup, name: "project 讨论", chatMode: "topic")
        _ = try coordinator.setSessionDefaultRoute(dispatch, for: model)
        XCTAssertEqual(coordinator.existingTabsDifferingFromDefaultCount(in: model), 2)

        let applied = await coordinator.applySessionDefaultRouteToExistingTabs(in: model)
        XCTAssertEqual(applied.updated, 2)
        XCTAssertEqual(applied.skippedFlat, 1)
        XCTAssertTrue(applied.failed.isEmpty)
        XCTAssertEqual(coordinator.routedChatID(forPane: tabPlain.id), Self.dispatchGroup)
        XCTAssertEqual(coordinator.routedChatID(forPane: tabOther.id), Self.dispatchGroup)
        XCTAssertNil(coordinator.routedChatID(forPane: tabFlat.id), "Flat /bind tab must never be overridden")
        XCTAssertEqual(coordinator.existingTabsDifferingFromDefaultCount(in: model), 0)

        // Priority check: display state reports flatBound over any route, pending for routed tabs without active topic, DM when unrouted.
        XCTAssertEqual(coordinator.paneRouteDisplayState(for: tabFlat.id), .flatBound(chatID: "oc_flat_team", chatName: "Flat Team"))
        if case .pending(let r) = coordinator.paneRouteDisplayState(for: tabPlain.id) {
            XCTAssertEqual(r.chatID, Self.dispatchGroup)
        } else {
            XCTFail("Expected pending display state for routed shell tab")
        }

        // Clearing default and applying resets the 2 non-flat tabs back to Direct Message while keeping flat-bound intact.
        _ = try coordinator.setSessionDefaultRoute(nil, for: model)
        let cleared = await coordinator.applySessionDefaultRouteToExistingTabs(in: model)
        XCTAssertEqual(cleared.updated, 2)
        XCTAssertEqual(cleared.skippedFlat, 1)
        XCTAssertTrue(cleared.failed.isEmpty)
        XCTAssertEqual(coordinator.paneRouteDisplayState(for: tabPlain.id), .directMessage)
        XCTAssertEqual(coordinator.paneRouteDisplayState(for: tabOther.id), .directMessage)
        XCTAssertEqual(coordinator.paneRouteDisplayState(for: tabFlat.id), .flatBound(chatID: "oc_flat_team", chatName: "Flat Team"))
    }

}
