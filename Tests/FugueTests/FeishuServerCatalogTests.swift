import Foundation
import os
import XCTest
@testable import Fugue

final class FeishuServerCatalogTests: XCTestCase {
    func testServerCatalogFailureDoesNotFallBackToLocalProbe() async {
        let localProbeCalled = OSAllocatedUnfairLock(initialState: false)
        let observedTimeout = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)

        let result = await FeishuAgentModelCatalog.discoverPreferringServer(
            for: .claude,
            serverSupportsAgentLaunch: true,
            fetchCatalog: { _, timeout in
                observedTimeout.withLock { $0 = timeout }
                return nil
            },
            localFallback: { _ in
                localProbeCalled.withLock { $0 = true }
                return FeishuAgentModelDiscoveryResult(
                    options: [FeishuAgentModelOption(id: "stale-local", label: "Stale Local")],
                    isLive: true
                )
            }
        )

        XCTAssertFalse(localProbeCalled.withLock { $0 }, "RPC failure when server supports agent_launch.v1 must not fall back to local binary probe")
        XCTAssertFalse(result.isLive, "failed server catalog lookup must return non-live static fallback")
        XCTAssertEqual(result.options, FeishuAgentModelCatalog.staticFallback(for: .claude))
        XCTAssertEqual(observedTimeout.withLock { $0 }, 60, "server catalog RPC timeout must be 60s")

        // When the server does not support agent_launch.v1, local fallback is still used.
        let legacyLocalCalled = OSAllocatedUnfairLock(initialState: false)
        let legacyResult = await FeishuAgentModelCatalog.discoverPreferringServer(
            for: .claude,
            serverSupportsAgentLaunch: false,
            fetchCatalog: { _, _ in
                XCTFail("must not call server RPC when agent_launch.v1 is unsupported")
                return nil
            },
            localFallback: { _ in
                legacyLocalCalled.withLock { $0 = true }
                return FeishuAgentModelDiscoveryResult(
                    options: [FeishuAgentModelOption(id: "legacy-local", label: "Legacy Local")],
                    isLive: true
                )
            }
        )
        XCTAssertTrue(legacyLocalCalled.withLock { $0 })
        XCTAssertTrue(legacyResult.isLive)
        XCTAssertEqual(legacyResult.options.map(\.id), ["legacy-local"])
    }

    func testMapsServerAgentCatalogIncludingOneMVariantAndFlags() throws {
        let json = #"""
        {
          "platform": "macos",
          "agents": [
            {
              "id": "claude",
              "installed": true,
              "models_live": true,
              "models": [
                {
                  "id": "claude-opus-5-6",
                  "label": "Opus 5.6",
                  "efforts": ["low", "high", "high", "bad effort"],
                  "is_default": true,
                  "supports_fast_mode": true
                },
                {
                  "id": "claude-opus-5-6[1m]",
                  "label": "Opus (1M context)",
                  "efforts": ["low", "high"],
                  "is_default": false,
                  "supports_fast_mode": true
                },
                {
                  "id": "claude-opus-5-6",
                  "label": "Duplicate",
                  "efforts": []
                },
                {
                  "id": "bad id",
                  "label": "Unsafe"
                },
                {
                  "id": "claude-sonnet-5-6",
                  "label": "",
                  "efforts": ["medium"]
                }
              ]
            },
            {
              "id": "codex",
              "installed": false,
              "models_live": false,
              "models": [
                { "id": "gpt-6.1-sol", "label": "GPT-6.1-Sol", "efforts": ["high"] }
              ]
            }
          ]
        }
        """#
        let data = Data(json.utf8)

        let claude = try XCTUnwrap(FeishuAgentModelCatalog.options(fromCatalog: data, agentID: "claude"))
        XCTAssertTrue(claude.isLive)
        XCTAssertEqual(claude.options.map(\.id), ["claude-opus-5-6", "claude-opus-5-6[1m]", "claude-sonnet-5-6"])
        XCTAssertEqual(claude.options[0].label, "Opus 5.6")
        XCTAssertEqual(claude.options[0].efforts, ["low", "high"])
        XCTAssertTrue(claude.options[0].isDefault)
        XCTAssertTrue(claude.options[0].supportsFastMode)
        XCTAssertEqual(claude.options[1].id, "claude-opus-5-6[1m]", "1M context variant must stay distinct from base model")
        XCTAssertEqual(claude.options[2].label, "claude-sonnet-5-6", "empty label falls back to model id")

        let codex = try XCTUnwrap(FeishuAgentModelCatalog.options(fromCatalog: data, agentID: "codex"))
        XCTAssertFalse(codex.isLive)
        XCTAssertEqual(codex.options.map(\.id), ["gpt-6.1-sol"])

        XCTAssertNil(FeishuAgentModelCatalog.options(fromCatalog: data, agentID: "agy"))
        XCTAssertNil(FeishuAgentModelCatalog.options(fromCatalog: Data("not json".utf8), agentID: "claude"))
    }
}
