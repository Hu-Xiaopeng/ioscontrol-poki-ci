import Foundation
import XCTest
@testable import PokiCore

/// A tool answer carries zero or more pictures. These tests pin the MCP shape: text first, then one
/// image block per picture, in order, with its own MIME type and base64 data.
final class ToolImagesTests: XCTestCase {
    private let png = Data([0x89, 0x50, 0x4E, 0x47])
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])

    private func imageBlocks(_ content: [JSON]) -> [(mime: String, data: String)] {
        content.compactMap { block in
            guard block["type"]?.string == "image",
                  let mime = block["mimeType"]?.string,
                  let data = block["data"]?.string else { return nil }
            return (mime, data)
        }
    }

    func testZeroImagesEmitsTextOnly() {
        let content = PokiCore.mcpContent(text: "no picture", images: [])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content[0]["type"]?.string, "text")
        XCTAssertEqual(content[0]["text"]?.string, "no picture")
        XCTAssertTrue(imageBlocks(content).isEmpty)
    }

    func testLegacyJPEGInitializerMatchesSingleImageOutput() {
        let answer = PokiCore.ToolAnswer(text: "one", jpeg: jpeg, isError: false)
        XCTAssertEqual(answer.images, [ToolImage(jpeg: jpeg)])
        XCTAssertEqual(answer.jpeg, jpeg)

        let content = PokiCore.mcpContent(text: answer.text, images: answer.images)
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"]?.string, "text")
        XCTAssertEqual(content[1]["type"]?.string, "image")
        XCTAssertEqual(content[1]["mimeType"]?.string, "image/jpeg")
        XCTAssertEqual(content[1]["data"]?.string, jpeg.base64EncodedString())
    }

    func testSingleJPEGToolResultMatchesSingleImageOutput() {
        let result = ToolResult(text: "one", jpeg: jpeg)
        XCTAssertEqual(result.imagePayloads.map(\.mimeType), ["image/jpeg"])
        let content = PokiCore.mcpContent(for: result)
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"]?.string, "text")
        XCTAssertEqual(content[1]["mimeType"]?.string, "image/jpeg")
        XCTAssertEqual(content[1]["data"]?.string, jpeg.base64EncodedString())
    }

    func testSinglePNGToolResultMatchesSingleImageOutput() {
        let result = ToolResult(text: "full", jpeg: nil, png: png)
        let content = PokiCore.mcpContent(for: result)
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[1]["mimeType"]?.string, "image/png")
        XCTAssertEqual(content[1]["data"]?.string, png.base64EncodedString())
    }

    func testMultipleImagesKeepOrderAndMIMETypes() {
        let answer = PokiCore.ToolAnswer(
            text: "two",
            images: [ToolImage(png: png), ToolImage(jpeg: jpeg)],
            isError: false
        )
        XCTAssertEqual(answer.images.map(\.mimeType), ["image/png", "image/jpeg"])
        XCTAssertEqual(answer.jpeg, jpeg, "the legacy JPEG reader still finds the JPEG")

        let content = PokiCore.mcpContent(text: answer.text, images: answer.images)
        XCTAssertEqual(content.count, 3)
        XCTAssertEqual(content[0]["type"]?.string, "text")
        XCTAssertEqual(imageBlocks(content).map { $0.mime }, ["image/png", "image/jpeg"])
        XCTAssertEqual(imageBlocks(content).map { $0.data }, [png.base64EncodedString(), jpeg.base64EncodedString()])
    }

    func testHostToolMultipleImagesOverMCP() async throws {
        let (core, session) = try await initializedCore()
        let png = self.png, jpeg = self.jpeg
        core.setHostTools([HostTool(name: "multi_shot", description: "", schemaJSON: "{}") { _, _, _ in
            PokiCore.ToolAnswer(text: "two screens", images: [ToolImage(png: png), ToolImage(jpeg: jpeg)], isError: false)
        }])

        let result = try await call(core, session: session, name: "multi_shot")
        let content = result["content"] ?? .null
        XCTAssertEqual(result["isError"], false)
        XCTAssertEqual(content[0]?["type"]?.string, "text")
        XCTAssertEqual(content[0]?["text"]?.string, "two screens")
        XCTAssertEqual(imageBlocks(content.array ?? []).map { $0.mime }, ["image/png", "image/jpeg"])
        XCTAssertEqual(imageBlocks(content.array ?? []).map { $0.data }, [png.base64EncodedString(), jpeg.base64EncodedString()])
    }

    func testHostToolLegacyJPEGStaysOneImageOverMCP() async throws {
        let (core, session) = try await initializedCore()
        let jpeg = self.jpeg
        core.setHostTools([HostTool(name: "one_shot", description: "", schemaJSON: "{}") { _, _, _ in
            PokiCore.ToolAnswer(text: "one screen", jpeg: jpeg, isError: false)
        }])

        let result = try await call(core, session: session, name: "one_shot")
        let content = result["content"] ?? .null
        XCTAssertEqual(content.array?.count ?? 0, 2)
        XCTAssertEqual(imageBlocks(content.array ?? []).map { $0.mime }, ["image/jpeg"])
    }

    func testHostToolErrorWithImagesKeepsTextFirstAndIsError() async throws {
        let (core, session) = try await initializedCore()
        let png = self.png
        core.setHostTools([HostTool(name: "failed_shot", description: "", schemaJSON: "{}") { _, _, _ in
            PokiCore.ToolAnswer(text: "error: no app", images: [ToolImage(png: png)], isError: true)
        }])

        let result = try await call(core, session: session, name: "failed_shot")
        let content = result["content"] ?? .null
        XCTAssertEqual(result["isError"], true)
        XCTAssertEqual(content[0]?["type"]?.string, "text")
        XCTAssertEqual(content[0]?["text"]?.string, "error: no app")
        XCTAssertEqual(imageBlocks(content.array ?? []).map { $0.mime }, ["image/png"])
    }

    private func initializedCore() async throws -> (PokiCore, String) {
        let (core, _, _) = makeCore()
        let initialized = await core.handle(RelayRequest(
            id: "init",
            method: "POST",
            headers: [:],
            body: (["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]] as JSON).serialized()
        ))
        let session = try XCTUnwrap(initialized.headers["mcp-session-id"])
        _ = await core.handle(RelayRequest(
            id: "note",
            method: "POST",
            headers: ["mcp-session-id": session],
            body: (["jsonrpc": "2.0", "method": "notifications/initialized"] as JSON).serialized()
        ))
        return (core, session)
    }

    private func call(_ core: PokiCore, session: String, name: String) async throws -> JSON {
        let response = await core.handle(RelayRequest(
            id: "call",
            method: "POST",
            headers: ["mcp-session-id": session],
            body: (["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": .string(name), "arguments": .object([:])]] as JSON).serialized()
        ))
        return try JSON.parse(response.body)["result"] ?? .null
    }
}
