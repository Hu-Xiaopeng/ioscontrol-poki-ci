import XCTest
@testable import PokiCore

/// A caller can send a tool this build does not have (an older phone, a typo, a cached catalog).
/// The answer is structured: a code, the name that was sent, and the tools that do exist.
final class UnknownToolTests: XCTestCase {
    private func post(_ core: PokiCore, _ body: JSON, session: String? = nil) async -> RelayResponse {
        await core.handle(RelayRequest(id: "r", method: "POST",
                                       headers: session.map { ["mcp-session-id": $0] } ?? [:],
                                       body: body.serialized()))
    }

    func testAnUnregisteredToolAnswersStructuredCodeAndCatalog() async throws {
        let (core, _, _) = makeCore()
        core.setHostTools([
            HostTool(name: "calendar_query", description: "", schemaJSON: "{}") { _, _, _ in
                PokiCore.ToolAnswer(text: "{}", jpeg: nil, isError: false)
            }
        ])
        let initialized = await post(core, ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                            "params": ["protocolVersion": "2025-06-18",
                                                       "clientInfo": ["name": "huawei"]]])
        let session = try XCTUnwrap(initialized.headers["mcp-session-id"])
        let reply = try JSON.parse(await post(core, [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "music_playy", "arguments": .object([:])]
        ], session: session).body)
        XCTAssertEqual(reply["result"]?["isError"]?.bool, true)
        let text = try XCTUnwrap(reply["result"]?["content"]?[0]?["text"]?.string)
        let payload = try JSON.parse(text)
        XCTAssertEqual(payload["ok"]?.bool, false)
        XCTAssertEqual(payload["code"]?.string, "unknown_tool")
        XCTAssertEqual(payload["tool"]?.string, "music_playy")
        let available = payload["available_tools"]?.array?.compactMap { $0.string } ?? []
        XCTAssertTrue(available.contains("look"), "\(available)")
        XCTAssertTrue(available.contains("calendar_query"), "\(available)")
    }
}
