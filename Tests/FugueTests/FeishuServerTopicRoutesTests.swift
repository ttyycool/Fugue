import XCTest
@testable import Fugue

/// fugue-server owns the Feishu connection, but the topics are the app's: the app sends it which
/// terminal each topic streams. On 2026-12-07 it did not, and a reply in the 设计 topic was typed
/// into the SHOP tab's Claude (the server's first terminal).
final class FeishuServerTopicRoutesTests: XCTestCase {
    private let shop = UUID(uuidString: "3817AAD7-A128-471C-8BA9-D36FAF1EC2E3")!
    private let effects = UUID(uuidString: "18A73DD7-66C5-4FB3-8620-6715D1154955")!
    private let remote = UUID(uuidString: "F1337CCE-1AC3-481C-BBEB-29C5CC2DDE61")!

    private func binding(
        _ paneID: UUID,
        root: String,
        streaming: String,
        history: [String] = [],
        extraRoots: [String] = []
    ) -> FeishuTopicBinding {
        var binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: "block:\(paneID.uuidString.lowercased())",
            rootMessageID: root,
            streamingMessageID: streaming,
            workspaceName: "w",
            tabTitle: "t",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: .idle,
            lastSignature: "",
            lastUpdatedAt: Date()
        )
        binding.historicalCardIDs = history
        binding.rootChatTypesByMessageID = Dictionary(uniqueKeysWithValues: ([root] + extraRoots).map { ($0, "p2p") })
        return binding
    }

    /// The server's block id for a pane it hosts; nil for the remote host's pane.
    private func serverBlockID(_ paneID: UUID) -> String? {
        paneID == remote ? nil : "block:\(paneID.uuidString)"
    }

    func testEachTopicRoutesEveryMessageIDARepliesMayPointAtToItsOwnTerminal() {
        let routes = FeishuServerTopicRoutes.routes(
            for: [
                shop: binding(shop, root: "om_shop_root", streaming: "om_shop_card", history: ["om_shop_old"]),
                effects: binding(effects, root: "om_design_root", streaming: "om_design_card",
                                 history: ["om_design_old", "om_design_card"], extraRoots: ["om_design_root2"])
            ],
            serverBlockID: serverBlockID
        )

        let byBlock = Dictionary(uniqueKeysWithValues: routes.map { ($0.block_id, Set($0.message_ids)) })
        XCTAssertEqual(byBlock["block:\(effects.uuidString)"],
                       ["om_design_root", "om_design_root2", "om_design_card", "om_design_old"])
        XCTAssertEqual(byBlock["block:\(shop.uuidString)"], ["om_shop_root", "om_shop_card", "om_shop_old"])
    }

    func testAPaneTheServerDoesNotHostGetsNoRoute() {
        let routes = FeishuServerTopicRoutes.routes(
            for: [remote: binding(remote, root: "om_win_root", streaming: "om_win_card")],
            serverBlockID: serverBlockID
        )
        XCTAssertEqual(routes, [])
    }

    func testAnIDTwoTopicsClaimGoesToTheTopicItIsTheRootOfOrToNeither() {
        let routes = FeishuServerTopicRoutes.routes(
            for: [
                // The SHOP topic once kept a card id of the 设计 topic, and both claim a stray id.
                shop: binding(shop, root: "om_shop_root", streaming: "om_shop_card",
                              history: ["om_design_root", "om_stray"]),
                effects: binding(effects, root: "om_design_root", streaming: "om_design_card",
                                 history: ["om_stray"])
            ],
            serverBlockID: serverBlockID
        )
        let owners = routes.reduce(into: [String: String]()) { result, route in
            for id in route.message_ids { result[id] = route.block_id }
        }
        XCTAssertEqual(owners["om_design_root"], "block:\(effects.uuidString)")
        XCTAssertNil(owners["om_stray"])
    }

    func testTheRoutesAreTheSameEachTimeSoUnchangedOnesAreNotSentAgain() {
        let bindings = [
            shop: binding(shop, root: "om_shop_root", streaming: "om_shop_card"),
            effects: binding(effects, root: "om_design_root", streaming: "om_design_card")
        ]
        XCTAssertEqual(
            FeishuServerTopicRoutes.routes(for: bindings, serverBlockID: serverBlockID),
            FeishuServerTopicRoutes.routes(for: bindings, serverBlockID: serverBlockID)
        )
    }

    func testARestartedServerThatLostTheRoutesIsSentThemAgain() {
        let sent = [
            ServerFeishuTopicRouteDTO(block_id: "block:A", message_ids: ["om_1", "om_2"]),
            ServerFeishuTopicRouteDTO(block_id: "block:B", message_ids: ["om_3"])
        ]
        XCTAssertTrue(FeishuBridgeCoordinator.serverLostTopicRoutes(reported: 0, sent: sent))
        XCTAssertFalse(FeishuBridgeCoordinator.serverLostTopicRoutes(reported: 3, sent: sent))
        // A server too old to route topics, or nothing sent yet.
        XCTAssertFalse(FeishuBridgeCoordinator.serverLostTopicRoutes(reported: nil, sent: sent))
        XCTAssertFalse(FeishuBridgeCoordinator.serverLostTopicRoutes(reported: 0, sent: nil))
    }

    func testTheRouteListEncodesAsTheServerReadsIt() throws {
        let data = try JSONEncoder().encode([ServerFeishuTopicRouteDTO(block_id: "block:A", message_ids: ["om_1"])])
        let decoded = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        XCTAssertEqual(decoded?.first?["block_id"] as? String, "block:A")
        XCTAssertEqual(decoded?.first?["message_ids"] as? [String], ["om_1"])
    }
}
