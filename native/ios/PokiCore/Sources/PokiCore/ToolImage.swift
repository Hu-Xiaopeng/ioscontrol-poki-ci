import Foundation

/// One picture in a tool answer: its bytes and the MIME type an MCP client needs to show it.
/// An answer keeps its pictures in the order the tool produced them.
public struct ToolImage: Sendable, Equatable {
    public static let pngMIME = "image/png"
    public static let jpegMIME = "image/jpeg"

    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }

    public init(png: Data) {
        self.init(data: png, mimeType: Self.pngMIME)
    }

    public init(jpeg: Data) {
        self.init(data: jpeg, mimeType: Self.jpegMIME)
    }

    /// The `image` content block an MCP `tools/call` answer carries.
    var mcpContent: JSON {
        ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)]
    }
}
