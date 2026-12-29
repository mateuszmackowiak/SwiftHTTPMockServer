//
//
//  Created by Mateusz
//

import CryptoKit
import Foundation
import NIOSSL

enum SelfSignedIdentity {
    static let sslContext = Result { try makeSSLContext() }

    private static func makeSSLContext() throws -> NIOSSLContext {
        let key = P256.Signing.PrivateKey()
        let ecdsaWithSHA256 = der(0x30, Data([0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        let commonName = der(0x30, Data([0x06, 0x03, 0x55, 0x04, 0x03]) + der(0x0C, Data("localhost".utf8)))
        let name = der(0x30, der(0x31, commonName))
        let validity = der(0x30, der(0x17, Data("260101000000Z".utf8)) + der(0x17, Data("491231235959Z".utf8)))
        let serialNumber = der(0x02, Data([0x01]))
        let body = der(
            0x30,
            serialNumber + ecdsaWithSHA256 + name + validity + name + key.publicKey.derRepresentation
        )
        let signature = try key.signature(for: body).derRepresentation
        let certificateData = der(0x30, body + ecdsaWithSHA256 + der(0x03, Data([0x00]) + signature))
        let certificate = try NIOSSLCertificate(bytes: [UInt8](certificateData), format: .der)
        let privateKey = try NIOSSLPrivateKey(bytes: [UInt8](key.derRepresentation), format: .der)
        return try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: [.certificate(certificate)],
            privateKey: .privateKey(privateKey)
        ))
    }

    private static func der(_ tag: UInt8, _ content: Data) -> Data {
        let count = content.count
        let length: [UInt8] = switch count {
        case ..<0x80: [UInt8(count)]
        case ..<0x100: [0x81, UInt8(count)]
        default: [0x82, UInt8(count >> 8), UInt8(count & 0xFF)]
        }
        return Data([tag] + length) + content
    }
}
