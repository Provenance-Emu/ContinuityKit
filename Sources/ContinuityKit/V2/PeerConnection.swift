#if canImport(Network) && !os(watchOS)
import Foundation
import Security

/// An HTTPS connection to one on-link IP and one app signing identity.
public final class ContinuityV2PeerConnection: ContinuityV2AccessClient.Connection, Sendable {
    private let origin: URL
    private let peer: ContinuityV2AuthPeer
    private let session: URLSession

    public init(origin: URL, peer: ContinuityV2AuthPeer) throws {
        guard Self.lanOrigin(origin), peer.pid == ContinuityV2AuthPeer.peerID(for: peer.publicKey),
              peer.publicKey.count == 32 else { throw URLError(.badURL) }
        self.origin = origin
        self.peer = peer
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.allowsCellularAccess = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false,
            "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false]
        self.session = URLSession(configuration: config, delegate: PeerDelegate(peer: peer), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public func sendPairing(_ request: ContinuityV2Request) async throws -> ContinuityResponse {
        try await sendAuthenticated(request, peer: peer)
    }

    public func sendAuthenticated(_ request: ContinuityV2Request, peer: ContinuityV2AuthPeer) async throws -> ContinuityResponse {
        guard self.peer.publicKey == peer.publicKey, self.peer.app == peer.app, self.peer.pid == peer.pid else { throw URLError(.userAuthenticationRequired) }
        let (bytes, response) = try await open(request)
        defer { bytes.task.cancel() }
        let limit = request.path == "/continuity/v2/art" ? 8 << 20 : 1 << 20
        guard response.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return ContinuityResponse(status: response.statusCode, headers: response.allHeaderFields.reduce(into: [:]) { result, item in
            if let key = item.key as? String, let value = item.value as? String { result[key] = value }
        }, body: data)
    }

    public func currentSession(token: String) async throws -> ContinuityV2Session {
        try await json(.init(method: "GET", path: "/continuity/v2/session", headers: ["Authorization": "Bearer " + token]))
    }

    public func mint(_ running: ContinuityV2Session, token: String) async throws -> ContinuityV2TransferManifest {
        let manifest: ContinuityV2TransferManifest = try await json(.init(method: "POST", path: "/continuity/v2/session/mint",
            headers: ["Authorization": "Bearer " + token, "Content-Type": "application/json"],
            body: try JSONEncoder().encode(["key": running.key])))
        guard manifest.key == running.key, manifest.identity == running.identity, manifest.files.first?.kind == "game"
        else { throw URLError(.badServerResponse) }
        return manifest
    }

    private func json<T: Decodable>(_ request: ContinuityV2Request) async throws -> T {
        let response = try await sendAuthenticated(request, peer: peer)
        guard response.status == 200 else { throw ContinuityV2AccessClient.Failure.httpStatus(response.status) }
        return try JSONDecoder().decode(T.self, from: response.body)
    }

    public enum TransferSource: String, Sendable { case library, session }

    /// Resume into a caller-owned staging file outside importer paths. A caller must
    /// serialize access to this staging URL and publish it only after this returns.
    public func download(_ file: ContinuityV2TransferManifest.File, key: String, token: String, staging: URL,
                         source: TransferSource? = nil, progress: @Sendable (UInt64) -> Void = { _ in }) async throws {
        let manager = FileManager.default
        guard staging.isFileURL, file.sizeBytes <= UInt64(Int64.max) else { throw URLError(.badURL) }
        if !manager.fileExists(atPath: staging.path) {
            guard manager.createFile(atPath: staging.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        }
        let attrs = try manager.attributesOfItem(atPath: staging.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        let handle = try FileHandle(forWritingTo: staging)
        defer { try? handle.close() }
        var offset = size.uint64Value
        for attempt in 0...2 {
            try Task.checkCancellation()
            if offset == file.sizeBytes, try ContinuityHash.sha256Hex(ofFileAt: staging) == file.sha256 {
                progress(offset)
                return
            }
            if offset >= file.sizeBytes {
                try handle.truncate(atOffset: 0)
                offset = 0
            }
            var headers = ["Authorization": "Bearer " + token, "Accept-Encoding": "identity"]
            if offset > 0 { headers["Range"] = "bytes=\(offset)-" }
            var query = ["key": key, "path": file.path]
            query["source"] = source?.rawValue
            let (bytes, response) = try await open(.init(method: "GET", path: "/continuity/v2/file",
                query: query, headers: headers))
            defer { bytes.task.cancel() }
            if response.statusCode == 416 || response.statusCode == 206 && (offset == 0 ||
                response.value(forHTTPHeaderField: "Content-Range") != "bytes \(offset)-\(file.sizeBytes - 1)/\(file.sizeBytes)") {
                try handle.truncate(atOffset: 0)
                offset = 0
                if attempt == 2 { throw URLError(.badServerResponse) }
                continue
            }
            if response.statusCode == 200 {
                offset = 0
                try handle.truncate(atOffset: 0)
            } else if response.statusCode != 206 { throw ContinuityV2AccessClient.Failure.httpStatus(response.statusCode) }
            guard response.expectedContentLength == Int64(file.sizeBytes - offset) else { throw URLError(.badServerResponse) }
            try handle.seek(toOffset: offset)
            var buffer = Data()
            for try await byte in bytes {
                guard offset < file.sizeBytes else { throw URLError(.dataLengthExceedsMaximum) }
                buffer.append(byte)
                offset += 1
                if buffer.count == 65536 {
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                    progress(offset)
                    try Task.checkCancellation()
                }
            }
            try handle.write(contentsOf: buffer)
            guard offset == file.sizeBytes else { throw URLError(.networkConnectionLost) }
            guard try ContinuityHash.sha256Hex(ofFileAt: staging) == file.sha256 else {
                try handle.truncate(atOffset: 0)
                throw URLError(.cannotDecodeContentData)
            }
            progress(offset)
            return
        }
    }

    private func open(_ wire: ContinuityV2Request) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        guard Self.lanOrigin(origin), wire.path.hasPrefix("/continuity/v2/"),
              var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        components.path = wire.path
        if !wire.query.isEmpty { components.queryItems = wire.query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        // Pair approval and save minting can wait on a device owner or Dolphin.
        if wire.method == "POST" { request.timeoutInterval = 135 }
        request.httpMethod = wire.method
        request.httpBody = wire.body
        for (key, value) in wire.headers { request.setValue(value, forHTTPHeaderField: key) }
        let (bytes, result) = try await session.bytes(for: request)
        guard let http = result as? HTTPURLResponse, http.url == url else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        return (bytes, http)
    }

    private static func lanOrigin(_ url: URL) -> Bool {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "https" else { return false }
        parts.scheme = "http"
        return parts.url.map(ContinuityV2AnonymousCatalogueClient.isLocalOrigin) ?? false
    }
}

private final class PeerDelegate: NSObject, URLSessionTaskDelegate {
    let peer: ContinuityV2AuthPeer
    init(peer: ContinuityV2AuthPeer) { self.peer = peer }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              ContinuityV2PeerTLS.verifies(leaf, for: peer) else { return completionHandler(.cancelAuthenticationChallenge, nil) }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif
