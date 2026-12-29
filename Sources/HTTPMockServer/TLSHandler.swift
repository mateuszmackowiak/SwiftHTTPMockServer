//
//
//  Created by Mateusz
//

import NIO
import NIOSSL
import os

final class TLSHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private static let handshakeRecordType: UInt8 = 0x16

    private let logger: @Sendable () -> Logger
    private var isTLS = false

    init(logger: @Sendable @escaping () -> Logger) {
        self.logger = logger
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !isTLS else {
            context.fireChannelRead(data)
            return
        }
        let buffer = unwrapInboundIn(data)
        guard buffer.getInteger(at: buffer.readerIndex, as: UInt8.self) == Self.handshakeRecordType else {
            context.fireChannelRead(data)
            context.pipeline.syncOperations.removeHandler(self, promise: nil)
            return
        }
        isTLS = true
        logger().notice("Client opened a TLS connection")
        do {
            let sslHandler = NIOSSLServerHandler(context: try SelfSignedIdentity.sslContext.get())
            try context.pipeline.syncOperations.addHandler(sslHandler, position: .before(self))
            context.pipeline.fireChannelRead(buffer)
        } catch {
            errorCaught(context: context, error: error)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        guard isTLS else {
            context.fireErrorCaught(error)
            return
        }
        logger().error("TLS connection failed: \(String(describing: error), privacy: .public)")
        context.close(promise: nil)
    }
}
