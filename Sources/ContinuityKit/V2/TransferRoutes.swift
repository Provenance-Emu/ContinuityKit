import CryptoKit
import Foundation

/// Keep local URLs on the host. Only the manifest and explicitly approved bytes
/// leave the device. The app owns exclusions and single-game save extraction.
public struct ContinuityV2HostedTransfer: Sendable {
    public let manifest: ContinuityV2TransferManifest
    public let files: [String: URL]
    private final class SnapshotLifetime: Sendable {
        let cleanup: @Sendable () -> Void
        init(_ cleanup: @escaping @Sendable () -> Void) { self.cleanup = cleanup }
        deinit { cleanup() }
    }
    private let lifetime: SnapshotLifetime?

    public init(manifest: ContinuityV2TransferManifest, files: [String: URL], cleanup: (@Sendable () -> Void)? = nil) {
        self.lifetime = cleanup.map(SnapshotLifetime.init)
        self.manifest = manifest
        self.files = files
    }
}

public protocol ContinuityV2TransferProviding: Sendable {
    func transfer(key: String, include: Set<String>, grant: ContinuityV2HostAuthorization.Grant) async throws -> ContinuityV2HostedTransfer?
    func isShared(key: String) async -> Bool
}

public actor ContinuityV2TransferRoutes {
    private struct Key: Hashable {
        let token: SHA256Digest
        let game: String
        let session: Bool
        let snapshot = UUID()
    }
    private enum Origin {
        case library
        case session(UUID)

        var scope: String {
            switch self {
            case .library: return "copy"
            case .session: return "continue"
            }
        }
    }

    private struct Approved {
        let origin: Origin
        let transfer: ContinuityV2HostedTransfer
        let expires: ContinuousClock.Instant
    }
    private let provider: any ContinuityV2TransferProviding
    private let authorization: ContinuityV2HostAuthorization
    private let sharingEnabled: @Sendable () -> Bool
    private let sessionSharingEnabled: @Sendable () -> Bool
    private let sharesBIOS: @Sendable () -> Bool
    private let sessions: (any ContinuityV2SessionProviding)?
    private var expiryTask: Task<Void, Never>?
    private var mintInProgress = false
    private var approved: [Key: Approved] = [:]

    public init(provider: any ContinuityV2TransferProviding, authorization: ContinuityV2HostAuthorization,
                sharingEnabled: @escaping @Sendable () -> Bool, sharesBIOS: @escaping @Sendable () -> Bool = { false },
                sessions: (any ContinuityV2SessionProviding)? = nil, sessionSharingEnabled: (@Sendable () -> Bool)? = nil) {
        self.sessions = sessions
        self.sessionSharingEnabled = sessionSharingEnabled ?? sharingEnabled
        self.provider = provider
        self.authorization = authorization
        self.sharingEnabled = sharingEnabled
        self.sharesBIOS = sharesBIOS
    }

    deinit { expiryTask?.cancel() }

    private func hasCapacity(for token: SHA256Digest) -> Bool {
        approved.count < 128 && approved.keys.filter { $0.token == token }.count < 8
    }

    private func scheduleExpiry() {
        guard expiryTask == nil, let deadline = approved.values.map(\.expires).min() else { return }
        expiryTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            await self?.expireTransfers()
        }
    }

    private func expireTransfers() {
        approved = approved.filter { $0.value.expires > .now }
        expiryTask = nil
        scheduleExpiry()
    }

    public func handle(_ request: ContinuityV2Request) async -> ContinuityV2Response {
        guard let header = request.header("Authorization"), header.hasPrefix("Bearer ") else { return .error(401, "token required") }
        let token = String(header.dropFirst(7))
        guard await authorization.hasValidToken(token) else { return .error(401, "invalid token") }
        approved = approved.filter { $0.value.expires > .now }
        if request.path == "/continuity/v2/session" || request.path == "/continuity/v2/session/mint" {
            guard sessionSharingEnabled() else { return .error(404, "session sharing disabled") }
            return await session(request, token: token)
        }
        guard request.method == "GET", let game = request.query["key"], !game.isEmpty else { return .error(400, "game key required") }
        let digest = SHA256.hash(data: Data(token.utf8))
        let key = Key(token: digest, game: game, session: false)
        switch request.path {
        case "/continuity/v2/manifest":
            guard sharingEnabled() else { return .error(404, "sharing disabled") }
            guard let grant = await authorization.authorize(token: token, requiring: "copy") else { return .error(403, "copy access required") }
            guard await provider.isShared(key: game) else { return .error(404, "game unavailable") }
            guard hasCapacity(for: digest) else { return .error(429, "too many active transfers") }
            var include = Set((request.query["include"] ?? "").split(separator: ",").map(String.init))
            include.formIntersection(["saves", "bios", "extras"])
            if !grant.scopes.contains("saves") { include.remove("saves") }
            if !grant.verifiedSameAccount || !sharesBIOS() { include.remove("bios") }
            do {
                guard let result = try await provider.transfer(key: game, include: include, grant: grant),
                      result.manifest.key == game, result.manifest.files.first?.kind == "game",
                      result.manifest.files.allSatisfy({ file in
                          allowed(file.kind, include: include, grant: grant) && result.files[file.path]?.isFileURL == true
                      }) else { return .error(404, "transfer unavailable") }
                guard let current = await authorization.authorize(token: token, requiring: "copy"),
                      result.manifest.files.allSatisfy({ allowed($0.kind, include: include, grant: current) }),
                      await provider.isShared(key: game), sharingEnabled() else { return .error(403, "access revoked") }
                guard hasCapacity(for: key.token) else { return .error(429, "too many active transfers") }
                approved[key] = Approved(origin: .library, transfer: result, expires: .now.advanced(by: .seconds(3600)))
                scheduleExpiry()
                return .json(try JSONEncoder().encode(result.manifest), headers: ["Cache-Control": "private, no-store"])
            } catch { return .error(500, "manifest unavailable") }
        case "/continuity/v2/file":
            guard let path = request.query["path"] else { return .error(400, "file path required") }
            let requestedSource = request.query["source"]
            guard requestedSource == nil || requestedSource == "library" || requestedSource == "session" else {
                return .error(400, "invalid transfer source")
            }
            let checksum = request.query["sha256"]
            let matches = approved.filter { key, value in
                key.token == digest && key.game == game &&
                    (requestedSource == nil || key.session == (requestedSource == "session")) &&
                    value.transfer.manifest.files.contains { $0.path == path && (checksum == nil || $0.sha256 == checksum) }
            }
            // Old clients can omit the digest when only one version of the file exists.
            let versions = Set(matches.values.compactMap { $0.transfer.manifest.files.first { $0.path == path }?.sha256 })
            guard Set(matches.keys.map(\.session)).count <= 1, versions.count <= 1 else {
                return .error(409, "specify the source and file digest")
            }
            let matching = matches.values.sorted { $0.expires > $1.expires }
            guard let issued = matching.first,
                  let descriptor = issued.transfer.manifest.files.first(where: { $0.path == path }),
                  let url = issued.transfer.files[path] else { return .error(404, "file unavailable") }
            guard let grant = await authorization.authorize(token: token, requiring: issued.origin.scope),
                  allowed(descriptor.kind, include: ["saves", "bios", "extras"], grant: grant)
            else { return .error(403, "access revoked") }
            switch issued.origin {
            case .library:
                guard await provider.isShared(key: game), sharingEnabled() else { return .error(403, "access revoked") }
            case .session(let id):
                guard await sessions?.currentSession()?.id == id, sessionSharingEnabled() else { return .error(403, "access revoked") }
            }
            guard let size = Int64(exactly: descriptor.sizeBytes),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.int64Value == size else { return .error(404, "file changed") }
            var headers = ["Accept-Ranges": "bytes", "Cache-Control": "private, no-store"]
            if let value = request.header("Range") {
                guard let range = ByteRangeRequest.parse(header: value), let length = range.length(totalSize: size) else {
                    headers["Content-Range"] = "bytes */\(size)"
                    return .init(status: 416, headers: headers)
                }
                headers["Content-Range"] = range.contentRange(totalSize: size)
                var response = ContinuityV2Response(status: 206, headers: headers, body: .file(url, offset: range.offset, length: length))
                response.retainedTransfer = issued.transfer
                return response
            }
            var response = ContinuityV2Response(status: 200, headers: headers, body: .file(url, offset: 0, length: size))
            response.retainedTransfer = issued.transfer
            return response
        default: return .error(404, "unknown route")
        }
    }

    private struct MintRequest: Decodable { let key: String }

    private func session(_ request: ContinuityV2Request, token: String) async -> ContinuityV2Response {
        guard let grant = await authorization.authorize(token: token, requiring: "continue") else { return .error(403, "continue access required") }
        guard let sessions, let active = await sessions.currentSession() else { return .error(404, "no active session") }
        if request.path == "/continuity/v2/session" {
            guard request.method == "GET" else { return .error(405, "GET required") }
            guard await authorization.authorize(token: token, requiring: "continue") != nil else { return .error(403, "access revoked") }
            guard let latest = await sessions.currentSession(), latest.id == active.id, sessionSharingEnabled() else { return .error(409, "session changed", code: "sessionChanged") }
            return encoded(latest.description)
        }
        guard request.method == "POST" else { return .error(405, "POST required") }
        guard let data = request.body, let body = try? JSONDecoder().decode(MintRequest.self, from: data) else { return .error(400, "game key required") }
        guard body.key == active.description.key else { return .error(409, "session changed", code: "sessionChanged") }
        let key = Key(token: SHA256.hash(data: Data(token.utf8)), game: body.key, session: true)
        guard !mintInProgress, hasCapacity(for: key.token) else { return .error(429, "mint busy") }
        mintInProgress = true
        defer { mintInProgress = false }
        do {
            guard let transfer = try await sessions.mint(active, grant: grant),
                  transfer.manifest.key == body.key, transfer.manifest.identity == active.description.identity,
                  transfer.manifest.files.first?.kind == "game",
                  await sessions.currentSession()?.id == active.id else { return .error(409, "session changed", code: "sessionChanged") }
            guard let current = await authorization.authorize(token: token, requiring: "continue"),
                  transfer.manifest.files.allSatisfy({ file in
                      allowed(file.kind, include: ["saves"], grant: current) && transfer.files[file.path]?.isFileURL == true
                  }) else { return .error(403, "access revoked") }
            guard await sessions.currentSession()?.id == active.id, sessionSharingEnabled() else { return .error(409, "session changed", code: "sessionChanged") }
            guard hasCapacity(for: key.token) else { return .error(429, "too many active transfers") }
            approved[key] = Approved(origin: .session(active.id), transfer: transfer, expires: .now.advanced(by: .seconds(3600)))
            scheduleExpiry()
            return encoded(transfer.manifest)
        } catch { return .error(500, "session unavailable") }
    }

    private func encoded(_ body: some Encodable) -> ContinuityV2Response {
        guard let data = try? JSONEncoder().encode(body) else { return .error(500, "encoding failed") }
        return .json(data, headers: ["Cache-Control": "private, no-store"])
    }

    private func allowed(_ kind: String, include: Set<String>, grant: ContinuityV2HostAuthorization.Grant) -> Bool {
        if kind == "game" || kind == "artwork" { return true }
        if kind == "bios" { return include.contains("bios") && grant.verifiedSameAccount && sharesBIOS() }
        if kind.hasPrefix("save.") { return include.contains("saves") && grant.scopes.contains("saves") && grant.saveFormats.contains(kind) }
        return kind.hasPrefix("extra.") && include.contains("extras")
    }
}
