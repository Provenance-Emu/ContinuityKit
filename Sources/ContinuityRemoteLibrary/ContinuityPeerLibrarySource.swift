import ContinuityKit
import Foundation
import PVRemoteLibrary
import PVSystems

/// Reads a peer's titles and artwork. `ContinuityV2AnonymousCatalogueClient` is the real one.
public protocol ContinuityPeerCatalogue: Sendable {
    func page(systems: Set<String>, search: String, limit: Int,
              after cursor: String?) async throws -> ContinuityV2CataloguePage
    func artwork(key: String, etag: String?) async throws -> ContinuityV2AnonymousCatalogueClient.Artwork
}

extension ContinuityV2AnonymousCatalogueClient: ContinuityPeerCatalogue {}

/// Copies one game's files from a peer that has granted this device a token.
public protocol ContinuityPeerTransfer: Sendable {
    func manifest(for entry: ContinuityV2CatalogueEntry) async throws -> ContinuityV2TransferManifest
    /// Resumes into `staging` and verifies the file's SHA-256 before returning.
    func download(_ file: ContinuityV2TransferManifest.File, key: String, to staging: URL,
                  progress: @escaping @Sendable (UInt64) -> Void) async throws
}

#if canImport(Network) && !os(watchOS)
/// The pinned peer connection and a token whose grant covers library copies.
public struct ContinuityPeerGrantTransfer: ContinuityPeerTransfer {
    private let connection: ContinuityV2PeerConnection
    private let token: String

    public init(connection: ContinuityV2PeerConnection, token: String) {
        self.connection = connection
        self.token = token
    }

    public func manifest(for entry: ContinuityV2CatalogueEntry) async throws -> ContinuityV2TransferManifest {
        try await connection.libraryManifest(for: entry, token: token)
    }

    public func download(_ file: ContinuityV2TransferManifest.File, key: String, to staging: URL,
                         progress: @escaping @Sendable (UInt64) -> Void) async throws {
        try await connection.download(file, key: key, token: token, staging: staging, source: .library,
                                      progress: progress)
    }
}
#endif

public enum ContinuityPeerSourceError: Error, Equatable {
    /// Browsing works, but copying needs a grant from the peer first.
    case notAuthorized
    /// The game was not on a page this source listed.
    case unknownGame
    /// The peer's manifest does not start with a game file.
    case noGameFile
    /// The manifest's file sizes add up to more than can be counted.
    case invalidManifest
}

/// A nearby Continuity v2 peer as a `RemoteLibrarySource`.
public actor ContinuityPeerLibrarySource: RemoteLibrarySource {
    /// Catalogue page size; the protocol allows up to `ContinuityV2CatalogueRoutes.maxPageSize`.
    public static let pageSize = 50
    /// Manifest kinds a copy keeps. Optional other kinds are skipped; a required one fails the copy.
    static let supportedKinds: Set<String> = ["game"]
    static let systemPrefix = "com.provenance."

    public nonisolated let info: LibrarySourceInfo
    public nonisolated var capabilities: SourceCapabilities { [.serverSearch, .paging] }

    private let systems: Set<String>
    private let catalogue: any ContinuityPeerCatalogue
    private let transfer: (any ContinuityPeerTransfer)?
    private var entries: [String: ContinuityV2CatalogueEntry] = [:]

    /// `transfer` is nil until the peer has granted copies; the catalogue still browses.
    public init(record: ContinuityV2DiscoveryRecord, name: String, catalogue: any ContinuityPeerCatalogue,
                transfer: (any ContinuityPeerTransfer)? = nil) {
        info = LibrarySourceInfo(id: Self.sourceID(peerID: record.peerID), kind: .peer, name: name,
                                 symbol: Self.symbol(deviceType: record.deviceType))
        // The advert carries compact identifiers; the catalogue route takes full ones.
        let advertised = Set(record.systems.map { Self.systemPrefix + $0 })
        systems = advertised.isEmpty ? Set(SystemIdentifier.allCases.map(\.rawValue)) : advertised
        self.catalogue = catalogue
        self.transfer = transfer
    }

    public static func sourceID(peerID: String) -> LibrarySourceID {
        LibrarySourceID(rawValue: "continuity:" + peerID)
    }

    static func symbol(deviceType: String?) -> String {
        switch deviceType {
        case "pd": return "ipad"
        case "tv": return "appletv"
        case "mc": return "desktopcomputer"
        default: return "iphone"
        }
    }

    public func page(_ query: CatalogueQuery, after cursor: CatalogueCursor?) async throws -> CataloguePage {
        let wanted = query.systems.map { Set($0.map(\.rawValue)).intersection(systems) } ?? systems
        guard !wanted.isEmpty else { return CataloguePage(games: []) }
        let page = try await catalogue.page(systems: wanted, search: query.search, limit: Self.pageSize,
                                            after: cursor?.rawValue)
        for entry in page.entries { entries[entry.key] = entry }
        return CataloguePage(games: page.entries.map { Self.game(from: $0, source: info.id) },
                             next: page.nextCursor.map(CatalogueCursor.init))
    }

    public func artwork(for game: LibraryGame, etag: String?) async throws -> ArtworkResult {
        guard let key = game.artKey else { return ArtworkResult.none }
        switch try await catalogue.artwork(key: key, etag: etag) {
        case .unchanged: return .notModified
        case .missing: return ArtworkResult.none
        case let .image(data, etag): return .image(data, etag: etag)
        @unknown default: return ArtworkResult.none
        }
    }

    public func fetch(
        _ game: LibraryGame, into directory: URL, progress: @escaping @Sendable (FetchProgress) -> Void
    ) async throws -> FetchedGame {
        guard let transfer else { throw ContinuityPeerSourceError.notAuthorized }
        guard let entry = entries[game.sourceGameID] else { throw ContinuityPeerSourceError.unknownGame }
        progress(.preparing)
        let manifest = try await transfer.manifest(for: entry)
        let files = try manifest.filesForTransfer(supportedKinds: Self.supportedKinds,
                                                  caseSensitive: Self.isCaseSensitive(directory))
        guard files.first?.kind == "game" else { throw ContinuityPeerSourceError.noGameFile }
        // Sizes come from the peer: refuse a total that would overflow rather than trap.
        var sum: UInt64 = 0
        for file in files {
            let (next, overflow) = sum.addingReportingOverflow(file.sizeBytes)
            guard !overflow else { throw ContinuityPeerSourceError.invalidManifest }
            sum = next
        }

        let manager = FileManager.default
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let total = Double(max(sum, 1))
        var done: UInt64 = 0
        var urls: [URL] = []
        do {
            for file in files {
                let url = folder.appendingPathComponent(file.path, isDirectory: false)
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let base = done
                try await transfer.download(file, key: entry.key, to: url) { bytes in
                    progress(.downloading(min((Double(base) + Double(bytes)) / total, 1)))
                }
                done += file.sizeBytes
                urls.append(url)
            }
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
        return FetchedGame(directory: folder, files: urls)
    }

    /// Unknown counts as case-insensitive, the stricter check and the iOS and tvOS default.
    static func isCaseSensitive(_ directory: URL) -> Bool {
        var probe = directory
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        let values = try? probe.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return values?.volumeSupportsCaseSensitiveNames ?? false
    }

    static func game(from entry: ContinuityV2CatalogueEntry, source: LibrarySourceID) -> LibraryGame {
        let identity = entry.identity
        let system = SystemIdentifier(rawValue: identity.system)
        return LibraryGame(
            source: source, sourceGameID: entry.key, title: identity.title, system: system,
            platformName: system?.fullName ?? identity.system, md5: identity.md5,
            sizeBytes: Int64(clamping: identity.sizeBytes), artKey: entry.hasArtwork ? entry.key : nil,
            gameID: identity.gameId, discNumber: identity.discNumber.map { Int(clamping: $0) },
            revision: identity.revision.map { Int(clamping: $0) }
        )
    }
}
