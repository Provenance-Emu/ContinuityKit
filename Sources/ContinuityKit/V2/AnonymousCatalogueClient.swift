import Foundation

/// Reads titles and artwork. HTTP origins are always anonymous. Peer-pinned TLS may carry a browse grant.
/// Each operation checks the current interface list, including after a network change.
public struct ContinuityV2AnonymousCatalogueClient: Sendable {
    private enum Transport: Sendable {
        case http(URL, URLSession)
        #if canImport(Network) && !os(watchOS)
        case peer(ContinuityV2PeerConnection, ContinuityV2AuthPeer, String?)
        #endif
    }
    private let transport: Transport

    public enum Failure: Error {
        case invalidOrigin, invalidQuery, oversizedResponse, invalidResponse
        case authorizationRequired, catalogueChanged
        case httpStatus(Int)
    }

    public init(origin: URL) throws {
        try self.init(origin: origin, protocolClasses: nil)
    }

    init(origin: URL, protocolClasses: [AnyClass]?) throws {
        guard Self.isLocalOrigin(origin) else { throw Failure.invalidOrigin }
        let config = URLSessionConfiguration.ephemeral
        if let protocolClasses { config.protocolClasses = protocolClasses }
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.allowsCellularAccess = false
        config.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false,
                                          "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false]
        config.timeoutIntervalForResource = 30
        transport = .http(origin, URLSession(configuration: config))
    }

    #if canImport(Network) && !os(watchOS)
    /// Read public titles and artwork over a connection pinned to the advertised signing key.
    public init(connection: ContinuityV2PeerConnection, peer: ContinuityV2AuthPeer) {
        transport = .peer(connection, peer, nil)
    }

    /// Read a protected catalogue over the pinned connection used for authorization.
    public init(connection: ContinuityV2PeerConnection, peer: ContinuityV2AuthPeer,
                grant: ContinuityV2HostAuthorization.Token) throws {
        guard grant.scopes.contains("browse") else { throw Failure.authorizationRequired }
        transport = .peer(connection, peer, grant.token)
    }
    #endif

    public func page(systems: Set<String>, search: String = "", limit: Int = 50,
                     after cursor: String? = nil) async throws -> ContinuityV2CataloguePage {
        guard !systems.isEmpty, systems.allSatisfy({ !$0.isEmpty && !$0.contains(",") }),
              (1...ContinuityV2CatalogueRoutes.maxPageSize).contains(limit) else { throw Failure.invalidQuery }
        var query = [URLQueryItem(name: "systems", value: systems.sorted().joined(separator: ",")),
                     URLQueryItem(name: "limit", value: String(limit))]
        if !search.isEmpty { query.append(.init(name: "q", value: search)) }
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        let response = try await read("catalog", query: query, etag: nil, maximumBytes: 1 << 20)
        let page = try JSONDecoder().decode(ContinuityV2CataloguePage.self, from: response.body)
        guard page.entries.count <= limit, page.entries.allSatisfy({ systems.contains($0.identity.system) }),
              Set(page.entries.map(\.key)).count == page.entries.count,
              page.nextCursor == nil || (!page.entries.isEmpty && page.nextCursor != cursor) else { throw Failure.invalidResponse }
        return page
    }

    public enum Artwork: Sendable {
        case unchanged, missing
        case image(Data, etag: String?)
    }

    public func artwork(key: String, etag: String? = nil) async throws -> Artwork {
        do {
            let response = try await read("art", query: [.init(name: "key", value: key)], etag: etag, maximumBytes: 8 << 20)
            if response.status == 304 { return .unchanged }
            guard response.headers.first(where: { $0.key.lowercased() == "content-type" })?.value.lowercased().hasPrefix("image/") == true else { throw Failure.invalidResponse }
            return .image(response.body, etag: response.headers.first { $0.key.lowercased() == "etag" }?.value)
        } catch Failure.httpStatus(404) { return .missing }
    }

    private func read(_ route: String, query: [URLQueryItem], etag: String?, maximumBytes: Int) async throws -> ContinuityResponse {
        let result: ContinuityResponse
        switch transport {
        case let .http(origin, session):
            result = try await Self.readHTTP(origin: origin, session: session, route: route, query: query, etag: etag, maximumBytes: maximumBytes)
        #if canImport(Network) && !os(watchOS)
        case let .peer(connection, peer, token):
            var fields: [String: String] = [:]
            for item in query { fields[item.name] = item.value }
            var headers = etag.map { ["If-None-Match": $0] } ?? [:]
            if let token { headers["Authorization"] = "Bearer " + token }
            result = try await connection.sendAuthenticated(.init(method: "GET", path: "/continuity/v2/" + route, query: fields, headers: headers), peer: peer)
        #endif
        }
        switch result.status {
        case 200: break
        case 304 where etag != nil: return result
        case 401, 403: throw Failure.authorizationRequired
        case 409: throw Failure.catalogueChanged
        default: throw Failure.httpStatus(result.status)
        }
        guard result.body.count <= maximumBytes else { throw Failure.oversizedResponse }
        return result
    }

    private static func readHTTP(origin: URL, session: URLSession, route: String, query: [URLQueryItem], etag: String?,
                                 maximumBytes: Int) async throws -> ContinuityResponse {
        let destination = try await LocalOrigin.resolve(origin, scheme: "http")
        guard var parts = URLComponents(url: destination, resolvingAgainstBaseURL: false) else { throw Failure.invalidOrigin }
        parts.path = "/continuity/v2/" + route
        parts.queryItems = query
        guard let url = parts.url else { throw Failure.invalidQuery }
        var request = URLRequest(url: url)
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (bytes, result) = try await session.bytes(for: request, delegate: LocalRequestDelegate())
        defer { bytes.task.cancel() }
        guard let response = result as? HTTPURLResponse, response.url == url else { throw Failure.invalidResponse }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, item in
            if let key = item.key as? String, let value = item.value as? String { result[key] = value }
        }
        guard response.statusCode == 200 else { return ContinuityResponse(status: response.statusCode, headers: headers) }
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw Failure.oversizedResponse }
        var body = Data()
        for try await byte in bytes {
            guard body.count < maximumBytes else { throw Failure.oversizedResponse }
            body.append(byte)
        }
        return ContinuityResponse(status: response.statusCode, headers: headers, body: body)
    }

    private static func isLocalOrigin(_ origin: URL) -> Bool {
        LocalOrigin.accepts(origin, scheme: "http")
    }
}

final class LocalRequestDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}

public typealias ContinuityV2CatalogueClient = ContinuityV2AnonymousCatalogueClient
