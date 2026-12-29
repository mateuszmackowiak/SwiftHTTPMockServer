//
//
//  Created by Mateusz
//

import Foundation
import NIOHTTP1

public extension ServerStub {
    /// Forwards matching requests to `targetBaseURL` and replays the upstream response as the stub's response.
    ///
    /// The forwarded request preserves the original method, headers (minus hop-by-hop), body, and the request URI
    /// appended to `targetBaseURL`'s path. The handler awaits the upstream off the NIO event loop, so other
    /// requests are served meanwhile; it answers `504` if the upstream does not respond within `timeout`.
    convenience init(matchingRequest: @Sendable @escaping (HTTPRequest) -> Bool,
                     forwardingTo targetBaseURL: URL,
                     urlSession: URLSession = .shared,
                     timeout: TimeInterval = 30) {
        self.init(matchingRequest: matchingRequest,
                  handler: ServerStub.makeForwardingHandler(targetBaseURL: targetBaseURL,
                                                            urlSession: urlSession,
                                                            timeout: timeout))
    }

    /// Forwards every request to `targetBaseURL` — a transparent proxy stub. Place after validators and before more specific stubs as needed.
    convenience init(forwardingTo targetBaseURL: URL,
                     urlSession: URLSession = .shared,
                     timeout: TimeInterval = 30) {
        self.init(matchingRequest: { _ in true },
                  forwardingTo: targetBaseURL,
                  urlSession: urlSession,
                  timeout: timeout)
    }

    /// Forwards requests whose `uri` matches the given string to `targetBaseURL`.
    convenience init(uri: String,
                     forwardingTo targetBaseURL: URL,
                     urlSession: URLSession = .shared,
                     timeout: TimeInterval = 30) {
        self.init(matchingRequest: { $0.uri == uri },
                  forwardingTo: targetBaseURL,
                  urlSession: urlSession,
                  timeout: timeout)
    }

    /// Forwards requests whose `Host` header begins with `subdomain.` to `targetBaseURL`.
    ///
    /// Use when the client targets per-service subdomains of `.localhost` (e.g. `auth.localhost:4444`)
    /// and you want each subdomain proxied to a different real backend. Port in the Host header is ignored.
    /// Pass `""` to match hosts with no subdomain (single-label hosts like `localhost:4444`).
    convenience init(subdomain: String,
                     forwardingTo targetBaseURL: URL,
                     urlSession: URLSession = .shared,
                     timeout: TimeInterval = 30) {
        self.init(forwardingBySubdomain: [subdomain: targetBaseURL],
                  urlSession: urlSession,
                  timeout: timeout)
    }

    /// Forwards requests by subdomain — matches the leading label of the `Host` header against the
    /// dictionary keys and proxies to the mapped URL. Use to consolidate many per-service forwarding
    /// stubs into a single declaration. Port in the Host header is ignored; keys are case-insensitive.
    /// Use `""` as a key to match hosts with no subdomain (single-label hosts like `localhost:4444`).
    convenience init(forwardingBySubdomain: [String: URL],
                     urlSession: URLSession = .shared,
                     timeout: TimeInterval = 30) {
        let routing = Dictionary(uniqueKeysWithValues: forwardingBySubdomain.map { ($0.key.lowercased(), $0.value) })
        @Sendable func leadingLabel(_ request: HTTPRequest) -> String? {
            guard let hostHeader = request.headers.first(name: "host") else { return nil }
            let hostOnly = hostHeader.split(separator: ":").first.map(String.init) ?? hostHeader
            let labels = hostOnly.split(separator: ".")
            guard !labels.isEmpty else { return nil }
            if labels.count == 1 { return "" }
            return String(labels[0]).lowercased()
        }
        self.init(matchingRequest: { request in
            guard let label = leadingLabel(request) else { return false }
            return routing[label] != nil
        },
                  handler: ServerStub.makeForwardingHandler(targetBaseURLFor: { request in
            leadingLabel(request).flatMap { routing[$0] }
        }, urlSession: urlSession, timeout: timeout))
    }

    /// Forwards requests whose `uri` path starts with `pathPrefix` to `targetBaseURL`, stripping the prefix before forwarding.
    ///
    /// Use this when the client points to a single localhost host with a synthetic path prefix per upstream service
    /// and you want each prefix to be proxied to a different real backend.
    convenience init(pathPrefix: String,
                     forwardingTo targetBaseURL: URL,
                     urlSession: URLSession = .shared,
                     timeout: TimeInterval = 30) {
        let normalizedPrefix = pathPrefix.hasPrefix("/") ? pathPrefix : "/" + pathPrefix
        self.init(matchingRequest: { request in
            let path = requestPath(request.uri)
            guard path.hasPrefix(normalizedPrefix) else { return false }
            let remainder = path.dropFirst(normalizedPrefix.count)
            return remainder.isEmpty || remainder.hasPrefix("/")
        },
                  handler: ServerStub.makeForwardingHandler(targetBaseURL: targetBaseURL,
                                                            stripPathPrefix: normalizedPrefix,
                                                            urlSession: urlSession,
                                                            timeout: timeout))
    }

    private static func makeForwardingHandler(targetBaseURL: URL,
                                              stripPathPrefix: String? = nil,
                                              urlSession: URLSession,
                                              timeout: TimeInterval) -> @Sendable (HTTPRequest) async -> Response? {
        makeForwardingHandler(targetBaseURLFor: { _ in targetBaseURL },
                              stripPathPrefix: stripPathPrefix,
                              urlSession: urlSession,
                              timeout: timeout)
    }

    private static func makeForwardingHandler(targetBaseURLFor: @Sendable @escaping (HTTPRequest) -> URL?,
                                              stripPathPrefix: String? = nil,
                                              urlSession: URLSession,
                                              timeout: TimeInterval) -> @Sendable (HTTPRequest) async -> Response? {
        return { request in
            guard let targetBaseURL = targetBaseURLFor(request) else { return nil }
            let effectiveURI = stripPathPrefix.map { stripPrefix($0, from: request.uri) } ?? request.uri
            guard let forwardURL = combine(targetBaseURL: targetBaseURL, requestURI: effectiveURI) else {
                return .failure(statusCode: .badGateway,
                                responseError: ResponseError(code: "ForwardingStub_InvalidURL",
                                                             message: "Cannot build forward URL from \(targetBaseURL) + \(request.uri)"))
            }

            var urlRequest = URLRequest(url: forwardURL, timeoutInterval: timeout)
            urlRequest.httpMethod = request.method.rawValue
            for header in request.headers {
                if hopByHopHeaders.contains(header.name.lowercased()) { continue }
                urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
            }
            if let bodyData = request.body.data, !bodyData.isEmpty {
                urlRequest.httpBody = bodyData
            }

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await withTimeout(timeout) { [urlRequest] in
                    try await urlSession.data(for: urlRequest)
                }
            } catch is ForwardingTimeoutError {
                return .failure(statusCode: .gatewayTimeout,
                                responseError: ResponseError(code: "ForwardingStub_Timeout",
                                                             message: "Upstream \(forwardURL) did not respond within \(timeout)s"))
            } catch {
                return .failure(statusCode: .badGateway,
                                responseError: ResponseError(code: "ForwardingStub_RequestError",
                                                             message: String(describing: error)))
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                return .failure(statusCode: .badGateway,
                                responseError: ResponseError(code: "ForwardingStub_NoResponse",
                                                             message: "No HTTPURLResponse from \(forwardURL)"))
            }

            var headers: [String: String] = [:]
            var contentType = "application/octet-stream"
            for (key, value) in httpResponse.allHeaderFields {
                guard let keyString = key as? String, let valueString = value as? String else { continue }
                let lower = keyString.lowercased()
                if hopByHopHeaders.contains(lower) || lower == "content-length" { continue }
                if lower == "content-type" {
                    contentType = valueString
                    continue
                }
                if lower == "content-encoding" {
                    continue
                }
                headers[keyString] = valueString
            }

            return .success(responseBody: data,
                            statusCode: HTTPResponseStatus(statusCode: httpResponse.statusCode),
                            contentType: contentType,
                            headers: headers)
        }
    }
}

private struct ForwardingTimeoutError: Error {}

/// Runs `operation`, throwing `ForwardingTimeoutError` if it does not finish within `seconds`.
/// The loser is cancelled, so a timed-out `URLSession` request is cancelled too.
private func withTimeout<T: Sendable>(_ seconds: TimeInterval,
                                      _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            throw ForwardingTimeoutError()
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
    }
}

private let hopByHopHeaders: Set<String> = [
    "connection",
    "keep-alive",
    "transfer-encoding",
    "upgrade",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "host"
]

private func requestPath(_ uri: String) -> String {
    URLComponents(string: uri)?.path ?? uri
}

private func stripPrefix(_ prefix: String, from uri: String) -> String {
    guard var components = URLComponents(string: uri) else {
        return uri.hasPrefix(prefix) ? String(uri.dropFirst(prefix.count)) : uri
    }
    let path = components.path
    guard path.hasPrefix(prefix) else { return uri }
    let stripped = String(path.dropFirst(prefix.count))
    components.path = stripped.hasPrefix("/") ? stripped : "/" + stripped
    return components.string ?? uri
}

private func combine(targetBaseURL: URL, requestURI: String) -> URL? {
    guard var targetComponents = URLComponents(url: targetBaseURL, resolvingAgainstBaseURL: false) else {
        return nil
    }
    let incomingComponents = URLComponents(string: requestURI)
    let incomingPath = incomingComponents?.path ?? requestURI
    let incomingQuery = incomingComponents?.percentEncodedQuery

    let basePath = targetComponents.path
    let trimmedBase = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
    let normalizedIncoming = incomingPath.hasPrefix("/") ? incomingPath : "/" + incomingPath
    targetComponents.path = trimmedBase + normalizedIncoming
    if let incomingQuery {
        targetComponents.percentEncodedQuery = incomingQuery
    }
    return targetComponents.url
}
