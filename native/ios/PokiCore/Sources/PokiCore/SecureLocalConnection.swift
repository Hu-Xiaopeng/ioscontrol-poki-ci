#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// A secure local link failure. The description is safe to log: it never contains key material,
/// nonces, signatures or plaintext.
public struct SecureLocalFailure: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// The encrypted local protocol, v1 (`DIRECT_LINK_PROTOCOL.md`, `_pokis._tcp`, TCP 47101).
///
/// Wraps an existing plaintext line socket: the challenge and secure hello are exchanged in the
/// clear, then every later line is a `sealed` envelope. The existing LocalLink v1 handshake runs
/// inside this encryption, so the phone still proves the computer's identity and asks the owner.
public actor SecureLocalConnection: WebSocketConnection {
    /// The encrypted protocol allows a 24 MiB line; the plaintext limit is 16 MiB.
    public static let maxLine = 24 << 20
    public static let maxPlaintext = 16 << 20

    private static let handshakeTimeout = 15.0
    private static let maxSequence: UInt64 = (1 << 53) - 1
    private static let maxSequenceDouble = 9_007_199_254_740_991.0
    private static let info = Data("poki-secure-v1".utf8)
    private static let serverPrefix = Data("poki-secure-v1:server:".utf8)

    private let socket: WebSocketConnection
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let maxLine: Int
    private let maxPlaintext: Int
    private let closed = LockedBox(false)

    private var sendSequence: UInt64 = 0
    private var receiveSequence: UInt64 = 0
    private var sending = false
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []
    private var receiving = false

    private init(socket: WebSocketConnection, sendKey: SymmetricKey, receiveKey: SymmetricKey,
                 maxLine: Int, maxPlaintext: Int) {
        self.socket = socket
        self.sendKey = sendKey
        self.receiveKey = receiveKey
        self.maxLine = maxLine
        self.maxPlaintext = maxPlaintext
    }

    /// Sends the server challenge, checks the secure hello and returns the encrypted connection.
    /// A failed handshake closes the plaintext socket: there is no unencrypted fallback.
    public static func accept(socket: WebSocketConnection, key: RelayKey) async throws -> SecureLocalConnection {
        try await accept(socket: socket, key: key, maxLine: maxLine, maxPlaintext: maxPlaintext)
    }

    static func accept(socket: WebSocketConnection, key: RelayKey, maxLine: Int,
                       maxPlaintext: Int) async throws -> SecureLocalConnection {
        do {
            guard key.publicKey.count == 32 else { throw SecureLocalFailure("the phone key is not 32 bytes") }
            let serverNonce = randomBytes(32)
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let ephemeralPublic = ephemeral.publicKey.rawRepresentation
            var signed = Self.serverPrefix
            signed.append(serverNonce)
            signed.append(ephemeralPublic)
            let signature = try key.sign(signed)
            let challenge: JSON = [
                "t": "secure-challenge", "v": 1, "phone": .string(base32(key.publicKey)),
                "key": .string(key.publicKey.base64EncodedString()),
                "nonce": .string(serverNonce.base64EncodedString()),
                "epk": .string(ephemeralPublic.base64EncodedString()),
                "sig": .string(signature.base64EncodedString()),
            ]
            let text = challenge.serialized()
            guard text.utf8.count <= maxLine else { throw SecureLocalFailure("the challenge is too large") }
            try await socket.send(text)

            let reply = try await withDeadline(handshakeTimeout, "the secure hello") {
                try await socket.receive()
            }
            guard reply.utf8.count <= maxLine else { throw SecureLocalFailure("the secure hello is too large") }
            let hello = try JSON.parse(reply)
            guard hello["t"]?.string == "secure-hello", hello["v"]?.int == 1 else {
                throw SecureLocalFailure("expected secure-hello, v 1")
            }
            guard let clientNonce = hello["nonce"]?.string.flatMap({ Data(base64Encoded: $0) }),
                  clientNonce.count == 32,
                  let clientPublicBytes = hello["epk"]?.string.flatMap({ Data(base64Encoded: $0) }),
                  clientPublicBytes.count == 32 else {
                throw SecureLocalFailure("secure-hello needs a 32-byte nonce and epk")
            }

            let clientPublic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientPublicBytes)
            let shared = try ephemeral.sharedSecretFromKeyAgreement(with: clientPublic)
            var salt = serverNonce
            salt.append(clientNonce)
            let derived = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                        sharedInfo: Self.info, outputByteCount: 64)
            let bytes = derived.withUnsafeBytes { Data($0) }
            guard bytes.count == 64 else { throw SecureLocalFailure("the key derivation failed") }
            return SecureLocalConnection(
                socket: socket,
                sendKey: SymmetricKey(data: Data(bytes[32..<64])),
                receiveKey: SymmetricKey(data: Data(bytes[0..<32])),
                maxLine: maxLine, maxPlaintext: maxPlaintext)
        } catch {
            socket.close(code: 1008, reason: "secure handshake failed")
            throw error
        }
    }

    public nonisolated func close(code: Int, reason: String) {
        closed.value = true
        socket.close(code: code, reason: reason)
        Task { await self.markClosed() }
    }

    /// Encrypts one plaintext message. Calls are serialized across suspension points, so sequence
    /// numbers and ciphertexts reach the line in order.
    public func send(_ text: String) async throws {
        try await beginSend()
        defer { endSend() }
        do {
            guard !closed.value else { throw SecureLocalFailure("the secure link is closed") }
            let plaintext = Data(text.utf8)
            guard plaintext.count <= maxPlaintext else { throw SecureLocalFailure("the message is too large") }
            guard sendSequence <= Self.maxSequence else { throw SecureLocalFailure("the sequence is exhausted") }
            let sequence = sendSequence
            let combined = try seal(plaintext, sequence: sequence)
            let frame: JSON = [
                "t": "sealed", "seq": .number(Double(sequence)),
                "data": .string(combined.base64EncodedString()),
            ]
            let line = frame.serialized()
            guard line.utf8.count <= maxLine else { throw SecureLocalFailure("the sealed frame is too large") }
            try await socket.send(line)
            sendSequence = sequence + 1
        } catch {
            throw fail(error)
        }
    }

    /// Decrypts one line. Only one consumer may call this at a time.
    public func receive() async throws -> String {
        guard !receiving else { throw SecureLocalFailure("the secure link has one receiver") }
        guard !closed.value else { throw SecureLocalFailure("the secure link is closed") }
        receiving = true
        defer { receiving = false }
        do {
            let line = try await socket.receive()
            guard !closed.value else { throw SecureLocalFailure("the secure link is closed") }
            guard line.utf8.count <= maxLine else { throw SecureLocalFailure("the sealed frame is too large") }
            let plaintext = try open(line)
            guard let text = String(data: plaintext, encoding: .utf8) else {
                throw SecureLocalFailure("the plaintext is not UTF-8")
            }
            return text
        } catch {
            throw fail(error)
        }
    }

    private func seal(_ plaintext: Data, sequence: UInt64) throws -> Data {
        let nonce = try AES.GCM.Nonce(data: Self.nonce(sequence))
        let box = try AES.GCM.seal(plaintext, using: sendKey, nonce: nonce,
                                   authenticating: Self.additionalData("s2c", sequence))
        guard let combined = box.combined else { throw SecureLocalFailure("the encryption failed") }
        return combined
    }

    private func open(_ line: String) throws -> Data {
        let frame = try JSON.parse(line)
        guard frame["t"]?.string == "sealed" else { throw SecureLocalFailure("expected sealed") }
        guard let rawSequence = frame["seq"]?.double, rawSequence.isFinite, rawSequence >= 0,
              rawSequence <= Self.maxSequenceDouble, rawSequence == rawSequence.rounded() else {
            throw SecureLocalFailure("the sequence is invalid")
        }
        let sequence = UInt64(rawSequence)
        guard sequence == receiveSequence else { throw SecureLocalFailure("the sequence is not next") }
        guard let encoded = frame["data"]?.string, let combined = Data(base64Encoded: encoded),
              combined.count >= 28, combined.count <= maxPlaintext + 28 else {
            throw SecureLocalFailure("the sealed data is invalid")
        }
        guard Data(combined.prefix(12)) == Self.nonce(sequence) else {
            throw SecureLocalFailure("the nonce does not match the sequence")
        }
        let box = try AES.GCM.SealedBox(combined: combined)
        let plaintext = try AES.GCM.open(box, using: receiveKey,
                                         authenticating: Self.additionalData("c2s", sequence))
        guard plaintext.count <= maxPlaintext else { throw SecureLocalFailure("the message is too large") }
        receiveSequence = sequence + 1
        return plaintext
    }

    private func beginSend() async throws {
        guard !closed.value else { throw SecureLocalFailure("the secure link is closed") }
        guard sending else { sending = true; return }
        await withCheckedContinuation { sendWaiters.append($0) }
        guard !closed.value else { throw SecureLocalFailure("the secure link is closed") }
    }

    private func endSend() {
        if sendWaiters.isEmpty {
            sending = false
        } else {
            sendWaiters.removeFirst().resume()
        }
    }

    private func markClosed() {
        closed.value = true
        let waiters = sendWaiters
        sendWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    @discardableResult
    private func fail(_ error: Error) -> Error {
        if !closed.value {
            closed.value = true
            socket.close(code: 1008, reason: "secure link closed")
        }
        let waiters = sendWaiters
        sendWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return error
    }

    private static func nonce(_ sequence: UInt64) -> Data {
        var data = Data([0, 0, 0, 0])
        var bigEndian = sequence.bigEndian
        data.append(withUnsafeBytes(of: &bigEndian) { Data($0) })
        return data
    }

    private static func additionalData(_ direction: String, _ sequence: UInt64) -> Data {
        Data("poki-secure-v1:\(direction):\(sequence)".utf8)
    }

    private static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return Data(bytes)
    }
}
#endif
