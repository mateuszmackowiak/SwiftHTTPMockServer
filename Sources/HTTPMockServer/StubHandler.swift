//
//
//  Created by Mateusz
//

import Foundation
import NIO
import NIOHTTP1
import os

final class StubHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = HTTPRequest
    typealias InboundOut = HTTPServerResponsePart
    let logger: @Sendable () -> Logger
    let stubs: [ServerStub]
    let unhandledBlock: @Sendable (HTTPRequest) -> Void
    let inFlight: InFlightRequests

    init(stubs: [ServerStub],
         logger: @Sendable @escaping () -> Logger,
         unhandledBlock: @Sendable @escaping (HTTPRequest) -> Void,
         inFlight: InFlightRequests) {
        self.stubs = stubs
        self.logger = logger
        self.unhandledBlock = unhandledBlock
        self.inFlight = inFlight
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let request = unwrapInboundIn(data)
        let channel = context.channel
        let stubs = self.stubs
        // Handlers may be async, so resolve off the event loop and hop back only to write.
        inFlight.run { [self] in
            let resolved = await Self.resolve(request, stubs: stubs)
            channel.eventLoop.execute {
                if let resolved {
                    self.writeResponse(resolved.response, of: resolved.stub, for: request, to: channel)
                } else {
                    self.writeUnhandled(request, to: channel)
                }
            }
        }
    }

    private static func resolve(_ request: HTTPRequest,
                                stubs: [ServerStub]) async -> (stub: ServerStub, response: ServerStub.Response)? {
        for stub in stubs {
            guard stub.matchingRequest(request), let response = await stub.handler(request) else {
                continue
            }
            return (stub, response)
        }
        return nil
    }

    private func writeResponse(_ response: ServerStub.Response,
                               of stub: ServerStub,
                               for request: HTTPRequest,
                               to channel: Channel) {
        logger().notice("Handling \(String(describing: request), privacy: .private) with \(String(describing: response), privacy: .private)")
        stub.appendToHistory(response)
        let responseBodyData: Data
        let status: HTTPResponseStatus
        let responseContentType: String
        var httpHeaders = HTTPHeaders()

        switch response {
        case .success(let responseBody, let statusCode, let contentType, let headers):
            responseBodyData = responseBody
            status = statusCode
            headers.forEach {
                httpHeaders.add(name: $0.key, value: $0.value)
            }
            responseContentType = contentType
        case .failure(let statusCode, let body, let headers):
            responseBodyData = body
            status = statusCode
            responseContentType = "application/json"
            headers.forEach {
                httpHeaders.add(name: $0.key, value: $0.value)
            }
        case .connectionDropped:
            channel.close(promise: nil)
            return
        }

        httpHeaders.replaceOrAdd(name: "Content-Length", value: "\(responseBodyData.count)")
        httpHeaders.replaceOrAdd(name: "Content-Type", value: responseContentType)

        let responseHead = HTTPResponseHead(version: request.version, status: status, headers: httpHeaders)
        channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)

        var buffer = channel.allocator.buffer(capacity: responseBodyData.count)
        buffer.writeBytes(responseBodyData)
        channel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)

        _ = channel.writeAndFlush(HTTPServerResponsePart.end(nil)).flatMap {
            channel.close()
        }
    }

    private func writeUnhandled(_ request: HTTPRequest, to channel: Channel) {
        unhandledBlock(request)

        logger().warning("Unsupported handling of \(String(describing: request))")

        let responseBodyData = (try? JSONEncoder().encode(ResponseError(code: "Not found", message: "Not found service for \(request)"))) ?? Data()
        var httpHeaders = HTTPHeaders()
        httpHeaders.replaceOrAdd(name: "Content-Length", value: "\(responseBodyData.count)")
        httpHeaders.replaceOrAdd(name: "Content-Type", value: "application/json")
        let responseHead = HTTPResponseHead(version: .init(major: 1, minor: 1), status: .notFound, headers: httpHeaders)
        channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
        var buffer = channel.allocator.buffer(capacity: responseBodyData.count)
        buffer.writeBytes(responseBodyData)
        channel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
        channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
            channel.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger().fault("Error caught \(error)")
        context.fireErrorCaught(error)
    }

    func channelRegistered(context: ChannelHandlerContext) {
        logger().debug("Channel registered")
        context.fireChannelRegistered()
    }

    func channelUnregistered(context: ChannelHandlerContext) {
        logger().debug("Channel unregistered")
        context.fireChannelUnregistered()
    }

    func channelActive(context: ChannelHandlerContext) {
        logger().debug("Channel active")
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        logger().debug("Channel inactive")
        context.fireChannelInactive()
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        logger().log("Channel readComplete")
        context.fireChannelReadComplete()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        logger().debug("Channel writabilityChanged \(context.channel.isWritable)")
        context.fireChannelWritabilityChanged()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        logger().debug("Channel userInboundEventTriggered \(String(describing: event))")
        context.fireUserInboundEventTriggered(event)
    }
}
