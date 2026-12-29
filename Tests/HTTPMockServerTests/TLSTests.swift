//
//
//  Created by Mateusz
//

#if canImport(Testing)

import Foundation
import HTTPMockServer
import Network
import Testing

@Suite
@MockServer
final class TLSTests {
    @Stub(uri: "/tlsTests/ok")
    let okResponse = ServerStub.Response.success(responseBody: Data(#"{ "ok": true }"#.utf8))

    @Stub
    private lazy var echoStub = ServerStub(matchingRequest: { $0.uri == "/tlsTests/echo" },
                                           handler: { .success(responseBody: $0.body.data ?? Data()) })

    @Test("Stub answers over TLS and plain HTTP on the same port")
    func testTLSAndPlainHTTP() async throws {
        try await expectOK(scheme: "https")
        try await expectOK(scheme: "http")
        try await expectOK(scheme: "https")
    }

    @Test("Body larger than a TLS record survives the round trip")
    func testLargeBody() async throws {
        let body = Data((0..<200_000).map { UInt8($0 % 251) })
        var request = URLRequest(url: try url(scheme: "https", path: "echo"))
        request.httpMethod = "POST"
        request.httpBody = body

        let (data, _) = try await URLSession.shared.data(for: request, delegate: TrustingDelegate())

        #expect(data == body)
    }

    @Test("Connection closed right after the handshake does not break later requests")
    func testClosedAfterHandshake() async throws {
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, .global())
        let connection = try makeConnection(using: NWParameters(tls: options))

        try await connection.waitUntilReady()
        connection.cancel()

        try await expectOK(scheme: "http")
        try await expectOK(scheme: "https")
    }

    @Test("TLS is recognised when the first byte arrives on its own")
    func testFirstTLSByteAlone() async throws {
        let response = try await sendFirstByteAlone(Self.clientHello)

        #expect(response.first == 0x16)
    }

    @Test("HTTP is recognised when the first byte arrives on its own")
    func testFirstHTTPByteAlone() async throws {
        let response = try await sendFirstByteAlone(Data("GET /tlsTests/ok HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))

        #expect(response.starts(with: Data("HTTP/1.1 200".utf8)))
    }

    private static let clientHello: Data = {
        let extensions: [UInt8] = [
            0x00, 0x0A, 0x00, 0x04, 0x00, 0x02, 0x00, 0x17,
            0x00, 0x0B, 0x00, 0x02, 0x01, 0x00,
            0x00, 0x0D, 0x00, 0x04, 0x00, 0x02, 0x04, 0x03
        ]
        let hello: [UInt8] = [0x03, 0x03] + [UInt8](repeating: 0x42, count: 32)
            + [0x00, 0x00, 0x02, 0xC0, 0x2B, 0x01, 0x00, 0x00, UInt8(extensions.count)] + extensions
        let handshake: [UInt8] = [0x01, 0x00, 0x00, UInt8(hello.count)] + hello
        return Data([0x16, 0x03, 0x01, 0x00, UInt8(handshake.count)] + handshake)
    }()

    private func url(scheme: String, path: String) throws -> URL {
        try #require(URL(string: "\(scheme)://127.0.0.1:\(_server.port)/tlsTests/\(path)"))
    }

    private func expectOK(scheme: String) async throws {
        let request = URLRequest(url: try url(scheme: scheme, path: "ok"))

        let (data, response) = try await URLSession.shared.data(for: request, delegate: TrustingDelegate())

        #expect(data == Data(#"{ "ok": true }"#.utf8))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }

    private func makeConnection(using parameters: NWParameters) throws -> NWConnection {
        let port = try #require(NWEndpoint.Port(rawValue: UInt16(_server.port)))
        return NWConnection(host: "127.0.0.1", port: port, using: parameters)
    }

    private func sendFirstByteAlone(_ data: Data) async throws -> Data {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let connection = try makeConnection(using: NWParameters(tls: nil, tcp: options))
        defer { connection.cancel() }
        try await connection.waitUntilReady()
        try await connection.sendAll(data.prefix(1))
        try await Task.sleep(nanoseconds: 100_000_000)
        try await connection.sendAll(data.dropFirst())
        return try await connection.receiveSome()
    }
}

@Suite
@MockServer(acceptsTLSConnections: false)
final class TLSDisabledTests {
    @Test("TLS is refused when turned off")
    func testTLSRefused() async throws {
        let url = try #require(URL(string: "https://127.0.0.1:\(_server.port)"))

        await #expect(throws: URLError.self) {
            try await URLSession.shared.data(for: URLRequest(url: url), delegate: TrustingDelegate())
        }
    }
}

private final class TrustingDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}

private extension NWConnection {
    func waitUntilReady() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error), .waiting(let error):
                    self?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            start(queue: DispatchQueue(label: "TLSTests"))
        }
    }

    func sendAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func receiveSome() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }
}

#endif
