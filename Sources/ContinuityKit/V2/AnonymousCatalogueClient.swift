import Foundation

/// Read-only LAN access for a peer whose owner permits anonymous browsing.
/// Each operation checks the current interface list, including after a network change.
public struct ContinuityV2AnonymousCatalogueClient: Sendable {
    private let origin: URL
    private let session: URLSession

    public enum Failure: Error {
        case invalidOrigin, invalidQuery, oversizedResponse, invalidResponse
        case authorizationRequired, catalogueChanged
        case httpStatus(Int)
    }

    public init(origin: URL) throws {
        guard Self.isLocalOrigin(origin) else { throw Failure.invalidOrigin }
        self.origin = origin
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.allowsCellularAccess = false
        config.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false,
                                          "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false]
        config.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: config)
    }

    public func page(systems: Set<String>, search: String = "", limit: Int = 50,
                     after cursor: String? = nil) async throws -> ContinuityV2CataloguePage {
        guard !systems.isEmpty, systems.allSatisfy({ !$0.isEmpty && !$0.contains(",") }),
              (1...ContinuityV2CatalogueRoutes.maxPageSize).contains(limit) else { throw Failure.invalidQuery }
        var query = [URLQueryItem(name: "systems", value: systems.sorted().joined(separator: ",")),
                     URLQueryItem(name: "limit", value: String(limit))]
        if !search.isEmpty { query.append(.init(name: "q", value: search)) }
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        let (data, _) = try await read("catalog", query: query, etag: nil, maximumBytes: 1 << 20)
        let page = try JSONDecoder().decode(ContinuityV2CataloguePage.self, from: data)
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
            let (data, response) = try await read("art", query: [.init(name: "key", value: key)], etag: etag, maximumBytes: 8 << 20)
            if response.statusCode == 304 { return .unchanged }
            guard response.mimeType?.hasPrefix("image/") == true else { throw Failure.invalidResponse }
            return .image(data, etag: response.value(forHTTPHeaderField: "ETag"))
        } catch Failure.httpStatus(404) { return .missing }
    }

    private func read(_ route: String, query: [URLQueryItem], etag: String?, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
        guard Self.isLocalOrigin(origin), var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false) else { throw Failure.invalidOrigin }
        parts.path = "/continuity/v2/" + route
        parts.queryItems = query
        guard let url = parts.url else { throw Failure.invalidQuery }
        var request = URLRequest(url: url)
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (bytes, result) = try await session.bytes(for: request, delegate: LocalRequestDelegate())
        guard let response = result as? HTTPURLResponse, response.url == url else { throw Failure.invalidResponse }
        defer { bytes.task.cancel() }
        switch response.statusCode {
        case 200: break
        case 304 where etag != nil: return (Data(), response)
        case 401, 403: throw Failure.authorizationRequired
        case 409: throw Failure.catalogueChanged
        default: throw Failure.httpStatus(response.statusCode)
        }
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw Failure.oversizedResponse }
        var body = Data()
        for try await byte in bytes {
            guard body.count < maximumBytes else { throw Failure.oversizedResponse }
            body.append(byte)
        }
        return (body, response)
    }

    private static func isLocalOrigin(_ origin: URL) -> Bool {
        guard let parts = URLComponents(url: origin, resolvingAgainstBaseURL: false), parts.scheme == "http",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil, parts.path.isEmpty,
              let host = parts.host else { return false }
        let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard let address = IPAddressBytes(string: literal), !address.unmapped.isLoopback else { return false }
        return LANFilter.isAllowed(address, interfaces: LANFilter.currentInterfaces())
    }
}

private final class LocalRequestDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
