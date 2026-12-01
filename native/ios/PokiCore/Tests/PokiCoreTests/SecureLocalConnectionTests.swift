import Foundation
import XCTest
@testable import PokiCore

#if canImport(CryptoKit)
import CryptoKit

/// The encrypted local protocol, v1. The test plays the computer: it verifies the phone's
/// challenge, answers with an X25519 hello and seals every later line.
final class SecureLocalConnectionTests: XCTestCase {
    struct TestKey: RelayKey {
        let key = Curve25519.Signing.PrivateKey()
        var publicKey: Data { key.publicKey.rawRepresentation }
        func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
    }

    /// The computer's side after the secure hello.
    final class Client {
        let ephemeral: Curve25519.KeyAgreement.PrivateKey
        let sendKey: SymmetricKey
        let receiveKey: SymmetricKey
        let hello: String
        private var sequence: UInt64 = 0

        init(challenge text: String, serverKey: Data) throws {
            let challenge = try JSON.parse(text)
            guard challenge["t"]?.string == "secure-challenge", challenge["v"]?.int == 1,
                  let keyText = challenge["key"]?.string, let key = Data(base64Encoded: keyText), key.count == 32,
                  let nonceText = challenge["nonce"]?.string, let serverNonce = Data(base64Encoded: nonceText),
                  serverNonce.count == 32,
                  let epkText = challenge["epk"]?.string, let serverEphemeral = Data(base64Encoded: epkText),
                  serverEphemeral.count == 32,
                  let sigText = challenge["sig"]?.string, let signature = Data(base64Encoded: sigText) else {
                throw SecureLocalFailure("bad challenge")
            }
            guard Self.verify(challenge: text, publicKey: serverKey) else {
                throw SecureLocalFailure("the challenge signature is invalid")
            }
            let ephemeralKey = Curve25519.KeyAgreement.PrivateKey()
            let clientNonce = Data((0..<32).map { UInt8($0) })
            let ephemeralPublic = ephemeralKey.publicKey.rawRepresentation
            let message: JSON = [
                "t": "secure-hello", "v": 1,
                "nonce": .string(clientNonce.base64EncodedString()),
                "epk": .string(ephemeralPublic.base64EncodedString()),
            ]
            let serverPublic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverEphemeral)
            let shared = try ephemeralKey.sharedSecretFromKeyAgreement(with: serverPublic)
            var salt = serverNonce
            salt.append(clientNonce)
            let derived = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                        sharedInfo: Data("poki-secure-v1".utf8), outputByteCount: 64)
            let bytes = derived.withUnsafeBytes { Data($0) }
            ephemeral = ephemeralKey
            hello = message.serialized()
            sendKey = SymmetricKey(data: Data(bytes[0..<32]))
            receiveKey = SymmetricKey(data: Data(bytes[32..<64]))
        }

        static func verify(challenge text: String, publicKey expected: Data) -> Bool {
            guard let challenge = try? JSON.parse(text),
                  let keyText = challenge["key"]?.string, let key = Data(base64Encoded: keyText),
                  key == expected, challenge["phone"]?.string == base32(key),
                  let nonceText = challenge["nonce"]?.string, let nonce = Data(base64Encoded: nonceText),
                  let epkText = challenge["epk"]?.string, let ephemeral = Data(base64Encoded: epkText),
                  let sigText = challenge["sig"]?.string, let signature = Data(base64Encoded: sigText),
                  let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
            var message = Data("poki-secure-v1:server:".utf8)
            message.append(nonce)
            message.append(ephemeral)
            return signer.isValidSignature(signature, for: message)
        }

        func next(_ text: String) throws -> String {
            let line = try seal(text, sequence: sequence)
            sequence += 1
            return line
        }

        func seal(_ text: String, sequence: UInt64, nonce: Data? = nil,
                  direction: String = "c2s", aadSequence: UInt64? = nil) throws -> String {
            let nonceData = nonce ?? Self.nonce(sequence)
            let box = try AES.GCM.seal(Data(text.utf8), using: sendKey,
                                       nonce: try AES.GCM.Nonce(data: nonceData),
                                       authenticating: Self.aad(direction, aadSequence ?? sequence))
            guard let combined = box.combined else { throw SecureLocalFailure("seal failed") }
            let frame: JSON = [
                "t": "sealed", "seq": .number(Double(sequence)),
                "data": .string(combined.base64EncodedString()),
            ]
            return frame.serialized()
        }

        func open(_ line: String) throws -> String {
            let frame = try JSON.parse(line)
            guard let sequence = frame["seq"]?.double, let dataText = frame["data"]?.string,
                  let combined = Data(base64Encoded: dataText) else {
                throw SecureLocalFailure("bad sealed frame")
            }
            let box = try AES.GCM.SealedBox(combined: combined)
            let plaintext = try AES.GCM.open(box, using: receiveKey,
                                             authenticating: Self.aad("s2c", UInt64(sequence)))
            return String(decoding: plaintext, as: UTF8.self)
        }

        static func nonce(_ sequence: UInt64) -> Data {
            var data = Data([0, 0, 0, 0])
            var bigEndian = sequence.bigEndian
            data.append(withUnsafeBytes(of: &bigEndian) { Data($0) })
            return data
        }

        static func aad(_ direction: String, _ sequence: UInt64) -> Data {
            Data("poki-secure-v1:\(direction):\(sequence)".utf8)
        }
    }

    func accepted(_ socket: FakeSocket, _ key: TestKey) async throws -> (SecureLocalConnection, Client) {
        let accepting = Task { try await SecureLocalConnection.accept(socket: socket, key: key) }
        let challenged = await eventually { socket.sent.count == 1 }
        XCTAssertTrue(challenged)
        let client = try Client(challenge: socket.sent[0], serverKey: key.publicKey)
        socket.push(client.hello)
        return (try await accepting.value, client)
    }

    func testChallengeIdentifiesThePhoneAndRejectsATamperedSignature() async throws {
        let key = TestKey(), socket = FakeSocket()
        let accepting = Task { try await SecureLocalConnection.accept(socket: socket, key: key) }
        let challenged = await eventually { socket.sent.count == 1 }
        XCTAssertTrue(challenged)
        let challenge = try JSON.parse(socket.sent[0])
        XCTAssertEqual(challenge["phone"]?.string, base32(key.publicKey))
        XCTAssertEqual(challenge["key"]?.string.flatMap { Data(base64Encoded: $0) }, key.publicKey)
        XCTAssertTrue(Client.verify(challenge: socket.sent[0], publicKey: key.publicKey))

        var object = try XCTUnwrap(challenge.object)
        var signature = try XCTUnwrap(object["sig"]?.string.flatMap { Data(base64Encoded: $0) })
        signature[0] ^= 1
        object["sig"] = .string(signature.base64EncodedString())
        XCTAssertFalse(Client.verify(challenge: JSON.object(object).serialized(), publicKey: key.publicKey))

        let client = try Client(challenge: socket.sent[0], serverKey: key.publicKey)
        socket.push(client.hello)
        _ = try await accepting.value
    }

    func testASealedRoundtripBothWays() async throws {
        let socket = FakeSocket(), key = TestKey()
        let (connection, client) = try await accepted(socket, key)

        socket.push(try client.next("hello from the computer"))
        let received = try await connection.receive()
        XCTAssertEqual(received, "hello from the computer")

        try await connection.send("hello from the phone")
        let sealed = await eventually { socket.sent.count == 2 }
        XCTAssertTrue(sealed)
        XCTAssertEqual(try client.open(socket.sent[1]), "hello from the phone")
        connection.close(code: 1000, reason: "")
    }

    func testAReplayedSequenceClosesTheLink() async throws {
        let socket = FakeSocket(), key = TestKey()
        let (connection, client) = try await accepted(socket, key)
        socket.push(try client.next("first"))
        let received = try await connection.receive()
        XCTAssertEqual(received, "first")
        socket.push(try client.seal("replay", sequence: 0))
        await assertReceiveFails(connection, socket)
    }

    func testAGapInSequenceClosesTheLink() async throws {
        let socket = FakeSocket(), key = TestKey()
        let (connection, client) = try await accepted(socket, key)
        socket.push(try client.seal("gap", sequence: 1))
        await assertReceiveFails(connection, socket)
    }

    func testWrongAADNonceOrCiphertextClosesTheLink() async throws {
        for make in [
            { (client: Client) in try client.seal("wrong aad", sequence: 0, direction: "s2c") },
            { (client: Client) in try client.seal("wrong nonce", sequence: 0, nonce: Data(repeating: 9, count: 12)) },
            { (client: Client) in
                var frame = try JSON.parse(try client.seal("tampered", sequence: 0)).object!
                var data = try XCTUnwrap(frame["data"]?.string.flatMap { Data(base64Encoded: $0) })
                data[data.count - 1] ^= 1
                frame["data"] = .string(data.base64EncodedString())
                return JSON.object(frame).serialized()
            },
        ] {
            let socket = FakeSocket(), key = TestKey()
            let (connection, client) = try await accepted(socket, key)
            socket.push(try make(client))
            await assertReceiveFails(connection, socket)
        }
    }

    func testAMalformedSecureHelloIsRefusedAndClosed() async throws {
        let socket = FakeSocket(), key = TestKey()
        let accepting = Task { try await SecureLocalConnection.accept(socket: socket, key: key) }
        let challenged = await eventually { socket.sent.count == 1 }
        XCTAssertTrue(challenged)
        socket.push((["t": "secure-hello", "v": 1] as JSON).serialized())
        do {
            _ = try await accepting.value
            XCTFail("a malformed hello must not produce a secure connection")
        } catch {}
        let closed = await eventually { socket.closed }
        XCTAssertTrue(closed)
    }

    func testPlaintextOverTheConfiguredLimitClosesTheLink() async throws {
        let socket = FakeSocket(), key = TestKey()
        let accepting = Task {
            try await SecureLocalConnection.accept(socket: socket, key: key, maxLine: 4_096, maxPlaintext: 8)
        }
        let challenged = await eventually { socket.sent.count == 1 }
        XCTAssertTrue(challenged)
        let client = try Client(challenge: socket.sent[0], serverKey: key.publicKey)
        socket.push(client.hello)
        let connection = try await accepting.value
        do {
            try await connection.send("123456789")
            XCTFail("a message past the plaintext limit must not be sent")
        } catch {}
        let closed = await eventually { socket.closed }
        XCTAssertTrue(closed)
    }

    private func assertReceiveFails(_ connection: SecureLocalConnection, _ socket: FakeSocket,
                                    file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await connection.receive()
            XCTFail("the bad frame was accepted", file: file, line: line)
        } catch {}
        let closed = await eventually { socket.closed }
        XCTAssertTrue(closed, "a crypto failure must close the line", file: file, line: line)
    }
}
#endif
