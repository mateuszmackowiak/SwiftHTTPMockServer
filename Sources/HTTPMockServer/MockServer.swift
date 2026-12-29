//
//
//  Created by Mateusz
//

import Foundation
import NIO
import os

public final class MockServer: @unchecked Sendable {
    /// Thread-safe: every property access is guarded by a lock, so parallel tests may read and write it.
    public final class Configuration: @unchecked Sendable {
        private let lock = NSLock()
        private var _basicStubs: [ServerStub]
        private var _logger: Logger

        public var basicStubs: [ServerStub] {
            get { lock.withLock { _basicStubs } }
            set { lock.withLock { _basicStubs = newValue } }
        }

        public var logger: Logger {
            get { lock.withLock { _logger } }
            set { lock.withLock { _logger = newValue } }
        }

        public init(basicStubs: [ServerStub] = [], logger: Logger) {
            self._basicStubs = basicStubs
            self._logger = logger
        }
    }

    private static let configurationLock = NSLock()
    // Guarded by `configurationLock`.
    private nonisolated(unsafe) static var _configuration = Configuration(logger: Logger(subsystem: "com.mat.logger", category: "MockServer"))

    /// Shared configuration applied to servers when they start. Thread-safe.
    public static var configuration: Configuration {
        get { configurationLock.withLock { _configuration } }
        set { configurationLock.withLock { _configuration = newValue } }
    }

    public let host: String
    public private(set) var port: Int
    public var stubs: [ServerStub]
    public let acceptsTLSConnections: Bool
    public let unhandledBlock: @Sendable (HTTPRequest) -> Void
    public var baseURL: URL {
        URL(string: "http://\(host):\(port)")!
    }

    private let stateLock = NSLock()
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private var inFlight: InFlightRequests?

    /// How long `stop()` waits for in-flight (possibly async) handlers after cancelling them.
    private static let inFlightShutdownTimeout: TimeInterval = 5

    public init(host: String = "127.0.0.1",
                port: Int = .random(in: 6000...8000),
                stubs: [ServerStub],
                acceptsTLSConnections: Bool = true,
                unhandledBlock: @Sendable @escaping (HTTPRequest) -> Void = { _ in }) {
        self.host = host
        self.port = port
        self.stubs = stubs
        self.acceptsTLSConnections = acceptsTLSConnections
        self.unhandledBlock = unhandledBlock
    }

    private func makeBootstrap(group: MultiThreadedEventLoopGroup, inFlight: InFlightRequests) -> ServerBootstrap {
        let stubs = self.stubs + Self.configuration.basicStubs
        let acceptsTLSConnections = self.acceptsTLSConnections
        let baseURL = baseURL
        let unhandledBlock = self.unhandledBlock
        return ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 256)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                let tlsHandlers = acceptsTLSConnections ? [TLSHandler(logger: { Self.configuration.logger })] : []
                return channel.pipeline.addHandlers(tlsHandlers).flatMap {
                    channel.pipeline.configureHTTPServerPipeline()
                }.flatMap {
                    channel.pipeline.addHandlers([
                        HTTPRequestPartDecoder(baseURL: baseURL),
                        StubHandler(stubs: stubs,
                                    logger: { Self.configuration.logger },
                                    unhandledBlock: unhandledBlock,
                                    inFlight: inFlight)
                    ])
                }
            }
            .childChannelOption(.socketOption(.tcp_nodelay), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.maxMessagesPerRead, value: 16)
            .childChannelOption(.recvAllocator, value: AdaptiveRecvByteBufferAllocator())
    }

    private static let bindRetryAttempts = 8

    public func start() throws {
        stateLock.withLock {
            precondition(channel == nil, "MockServer already started")
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let inFlight = InFlightRequests()
        var lastError: Error?
        for attempt in 0...Self.bindRetryAttempts {
            Self.configuration.logger.log("Starting server at \(self.baseURL)")
            do {
                let channel = try makeBootstrap(group: group, inFlight: inFlight).bind(host: host, port: port).wait()
                stateLock.withLock {
                    if let actualPort = channel.localAddress?.port { self.port = actualPort }
                    self.group = group
                    self.channel = channel
                    self.inFlight = inFlight
                }
                return
            } catch {
                lastError = error
                if attempt < Self.bindRetryAttempts {
                    self.port = .random(in: 6000...8000)
                }
            }
        }
        try? group.syncShutdownGracefully()
        throw lastError ?? NSError(domain: "MockServer", code: -1)
    }

    public func start() async throws {
        stateLock.withLock {
            precondition(channel == nil, "MockServer already started")
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let inFlight = InFlightRequests()
        var lastError: Error?
        for attempt in 0...Self.bindRetryAttempts {
            Self.configuration.logger.log("Starting server at \(self.baseURL)")
            do {
                let channel = try await makeBootstrap(group: group, inFlight: inFlight).bind(host: host, port: port).get()
                stateLock.withLock {
                    if let actualPort = channel.localAddress?.port { self.port = actualPort }
                    self.group = group
                    self.channel = channel
                    self.inFlight = inFlight
                }
                return
            } catch {
                lastError = error
                if attempt < Self.bindRetryAttempts {
                    self.port = .random(in: 6000...8000)
                }
            }
        }
        try? await group.shutdownGracefully()
        throw lastError ?? NSError(domain: "MockServer", code: -1)
    }

    public func stop() throws {
        let (channel, group, inFlight) = stateLock.withLock {
            let c = self.channel
            let g = self.group
            let f = self.inFlight
            self.channel = nil
            self.group = nil
            self.inFlight = nil
            return (c, g, f)
        }
        guard let group = group else { return }
        try? channel?.close().wait()
        inFlight?.cancelAllAndWait(timeout: Self.inFlightShutdownTimeout)
        try group.syncShutdownGracefully()
        Self.configuration.logger.log("Stopped server at \(self.baseURL)")
    }

    deinit {
        let (channel, group, inFlight) = stateLock.withLock {
            let c = self.channel
            let g = self.group
            let f = self.inFlight
            self.channel = nil
            self.group = nil
            self.inFlight = nil
            return (c, g, f)
        }
        try? channel?.close().wait()
        inFlight?.cancelAllAndWait(timeout: Self.inFlightShutdownTimeout)
        try? group?.syncShutdownGracefully()
    }
}

extension MockServer {
    private struct UncheckedBox<Value>: @unchecked Sendable {
        let value: Value
    }

    /// Plumbing for the `@MockServer` expansion in `@MainActor` isolated test classes.
    ///
    /// `setUpWithError`/`tearDownWithError` override nonisolated declarations, so they stay
    /// nonisolated even in a `@MainActor` class and cannot reach the isolated server property.
    /// XCTest calls them on the main thread, so hopping back is safe.
    public static func _onMainActor<Object>(_ object: Object,
                                            _ body: @MainActor @Sendable (Object) throws -> Void) rethrows {
        let box = UncheckedBox(value: object)
        try MainActor.assumeIsolated { try body(box.value) }
    }
}
