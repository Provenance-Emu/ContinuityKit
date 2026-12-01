import CryptoKit
import Foundation

/// Keep local URLs on the host. Only the manifest and explicitly approved bytes
/// leave the device. The app owns exclusions and single-game save extraction.
public struct ContinuityV2HostedTransfer: Sendable {
    public let manifest: ContinuityV2TransferManifest
    public let files: [String: URL]
    public init(manifest: ContinuityV2TransferManifest, files: [String: URL]) {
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
    }
    private struct Approved {
        let transfer: ContinuityV2HostedTransfer
        let expires: ContinuousClock.Instant
    }
    private let provider: any ContinuityV2TransferProviding
    private let authorization: ContinuityV2HostAuthorization
    private let sharingEnabled: @Sendable () -> Bool
    private let sharesBIOS: @Sendable () -> Bool
    private var approved: [Key: Approved] = [:]

    public init(provider: any ContinuityV2TransferProviding, authorization: ContinuityV2HostAuthorization,
                sharingEnabled: @escaping @Sendable () -> Bool, sharesBIOS: @escaping @Sendable () -> Bool = { false }) {
        self.provider = provider
        self.authorization = authorization
        self.sharingEnabled = sharingEnabled
        self.sharesBIOS = sharesBIOS
    }

    public func handle(_ request: ContinuityV2Request) async -> ContinuityV2Response {
        guard sharingEnabled() else { return .error(404, "sharing disabled") }
        guard request.method == "GET", let game = request.query["key"], !game.isEmpty else { return .error(400, "game key required") }
        guard let header = request.header("Authorization"), header.hasPrefix("Bearer ") else { return .error(401, "token required") }
        let token = String(header.dropFirst(7))
        guard await authorization.hasValidToken(token) else { return .error(401, "invalid token") }
        guard await authorization.authorize(token: token, requiring: "copy") != nil else { return .error(403, "copy access required") }
        guard await provider.isShared(key: game) else { return .error(404, "game unavailable") }
        guard let grant = await authorization.authorize(token: token, requiring: "copy"), sharingEnabled() else { return .error(403, "access revoked") }
        let key = Key(token: SHA256.hash(data: Data(token.utf8)), game: game)
        approved = approved.filter { $0.value.expires > .now }
        switch request.path {
        case "/continuity/v2/manifest":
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
                guard approved[key] != nil || approved.count < 128 else { return .error(429, "too many active transfers") }
                approved[key] = Approved(transfer: result, expires: .now.advanced(by: .seconds(3600)))
                return .json(try JSONEncoder().encode(result.manifest), headers: ["Cache-Control": "private, no-store"])
            } catch { return .error(500, "manifest unavailable") }
        case "/continuity/v2/file":
            guard let path = request.query["path"], let transfer = approved[key]?.transfer,
                  let descriptor = transfer.manifest.files.first(where: { $0.path == path }),
                  allowed(descriptor.kind, include: ["saves", "bios", "extras"], grant: grant),
                  let url = transfer.files[path], sharingEnabled() else { return .error(404, "file unavailable") }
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
                return .init(status: 206, headers: headers, body: .file(url, offset: range.offset, length: length))
            }
            return .init(status: 200, headers: headers, body: .file(url, offset: 0, length: size))
        default: return .error(404, "unknown route")
        }
    }

    private func allowed(_ kind: String, include: Set<String>, grant: ContinuityV2HostAuthorization.Grant) -> Bool {
        if kind == "game" || kind == "artwork" { return true }
        if kind == "bios" { return include.contains("bios") && grant.verifiedSameAccount && sharesBIOS() }
        if kind.hasPrefix("save.") { return include.contains("saves") && grant.scopes.contains("saves") && grant.saveFormats.contains(kind) }
        return kind.hasPrefix("extra.") && include.contains("extras")
    }
}
