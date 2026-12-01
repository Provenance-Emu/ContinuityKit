import CryptoKit
import Foundation

/// Catalogue entries contain only fields the host may show to an anonymous LAN reader.
public struct ContinuityV2CatalogueEntry: Codable, Equatable, Sendable {
    public let key: String
    public let identity: ContinuityV2GameIdentity
    public let hasArtwork: Bool

    public init(key: String, identity: ContinuityV2GameIdentity, hasArtwork: Bool) {
        self.key = key
        self.identity = identity
        self.hasArtwork = hasArtwork
    }
}

public struct ContinuityV2CataloguePage: Codable, Sendable {
    public let catalogVersion: String
    public let entries: [ContinuityV2CatalogueEntry]
    public let nextCursor: String?
}

/// The host supplies a revision whenever its visible catalogue or art changes.
/// Load only items the host currently shares. Keys must be unique in the snapshot.
public protocol ContinuityV2CatalogueProviding: Sendable {
    func catalogue() async throws -> (version: String, entries: [ContinuityV2CatalogueEntry])
    func artwork(for key: String) async throws -> (data: Data, contentType: String)?
    /// Override with an indexed, live visibility lookup for large libraries.
    func isArtworkShared(for key: String) async throws -> Bool
}

public extension ContinuityV2CatalogueProviding {
    func isArtworkShared(for key: String) async throws -> Bool {
        try await catalogue().entries.contains { $0.key == key && $0.hasArtwork }
    }
}

public struct ContinuityV2CatalogueRoutes: Sendable {
    private let provider: any ContinuityV2CatalogueProviding
    private let authorization: ContinuityV2HostAuthorization
    private let sharingEnabled: @Sendable () -> Bool
    private let allowsAnonymousBrowse: @Sendable () -> Bool
    private actor SortedCatalogue {
        var version: String?
        var entries: [ContinuityV2CatalogueEntry] = []

        func ordered(version: String, entries: [ContinuityV2CatalogueEntry]) -> [ContinuityV2CatalogueEntry] {
            if self.version != version {
                self.entries = entries.sorted { $0.key < $1.key }
                self.version = version
            }
            return self.entries
        }
    }

    private let sortedCatalogue = SortedCatalogue()
    private let cursorKey = SymmetricKey(size: .bits256)
    public static let maxPageSize = 50

    public init(provider: any ContinuityV2CatalogueProviding, authorization: ContinuityV2HostAuthorization,
                sharingEnabled: @escaping @Sendable () -> Bool, allowsAnonymousBrowse: @escaping @Sendable () -> Bool) {
        self.provider = provider
        self.authorization = authorization
        self.sharingEnabled = sharingEnabled
        self.allowsAnonymousBrowse = allowsAnonymousBrowse
    }

    /// Dispatch from the v2 listener after its network admission check.
    public func handle(_ request: ContinuityV2Request) async -> ContinuityV2Response {
        guard sharingEnabled() else { return .error(404, "sharing disabled") }
        guard request.method == "GET" else { return .error(405, "GET required") }
        guard await canBrowse(request) else { return .error(401, "authorization required") }
        do {
            let result: ContinuityV2Response
            switch request.path {
            case "/continuity/v2/catalog":
                let systems = Set((request.query["systems"] ?? "").split(separator: ",").map(String.init))
                guard !systems.isEmpty, let limit = Int(request.query["limit"] ?? String(Self.maxPageSize)),
                      (1...Self.maxPageSize).contains(limit) else { return .error(400, "invalid systems or limit") }
                let snapshot = try await provider.catalogue()
                let entries = await sortedCatalogue.ordered(version: snapshot.version, entries: snapshot.entries)
                result = try page(request, version: snapshot.version, entries: entries, systems: systems, limit: limit)
            case "/continuity/v2/art":
                guard let key = request.query["key"], !key.isEmpty else { return .error(400, "missing artwork key") }
                guard try await provider.isArtworkShared(for: key),
                      let image = try await provider.artwork(for: key), try await provider.isArtworkShared(for: key) else { return .error(404, "artwork unavailable") }
                guard image.data.count <= 8 << 20, ["image/png", "image/jpeg", "image/webp", "image/heic", "image/gif"].contains(image.contentType) else {
                    return .error(404, "artwork unavailable")
                }
                result = cached(image.data, type: image.contentType, request: request)
            default: return .error(404, "unknown route")
            }
            guard sharingEnabled(), await canBrowse(request) else { return .error(403, "sharing disabled or access revoked") }
            return result
        } catch { return .error(500, "catalogue unavailable") }
    }

    private func canBrowse(_ request: ContinuityV2Request) async -> Bool {
        guard let header = request.header("Authorization") else { return allowsAnonymousBrowse() }
        guard header.hasPrefix("Bearer ") else { return false }
        return await authorization.authorize(token: String(header.dropFirst(7)), requiring: "browse") != nil
    }

    private func page(_ request: ContinuityV2Request, version: String, entries: [ContinuityV2CatalogueEntry],
                      systems: Set<String>, limit: Int) throws -> ContinuityV2Response {
        let search = request.query["q"] ?? ""
        let filtered = entries.filter {
            systems.contains($0.identity.system) && (search.isEmpty || $0.identity.title.localizedCaseInsensitiveContains(search))
        }
        let binding = [version, request.header("Authorization") ?? "", systems.sorted().joined(separator: ","), search, String(limit)]
        func cursor(_ offset: Int) throws -> String {
            let message = try JSONEncoder().encode(binding + [String(offset)])
            let tag = HMAC<SHA256>.authenticationCode(for: message, using: cursorKey)
            return "\(offset)." + Data(tag).base64EncodedString()
        }
        let offset: Int
        if let current = request.query["cursor"] {
            guard let parsed = Int(current.prefix(while: { $0 != "." })), (0..<filtered.count).contains(parsed),
                  current == (try cursor(parsed)) else {
                return .json(Data(#"{"error":{"code":"catalogChanged"}}"#.utf8), status: 409, headers: ["Cache-Control": "private, no-store"])
            }
            offset = parsed
        } else { offset = 0 }
        let chunk = Array(filtered.dropFirst(offset).prefix(limit))
        let next = offset + chunk.count
        let page = ContinuityV2CataloguePage(catalogVersion: version, entries: chunk,
            nextCursor: next < filtered.count ? try cursor(next) : nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return cached(try encoder.encode(page), type: "application/json", request: request)
    }

    private func cached(_ body: Data, type: String, request: ContinuityV2Request) -> ContinuityV2Response {
        let tag = "\"" + Data(SHA256.hash(data: body)).base64EncodedString() + "\""
        let headers = ["ETag": tag, "Cache-Control": "private, no-cache", "Content-Type": type]
        if request.header("If-None-Match") == tag { return .init(status: 304, headers: headers) }
        return .init(status: 200, headers: headers, body: .data(body))
    }
}
