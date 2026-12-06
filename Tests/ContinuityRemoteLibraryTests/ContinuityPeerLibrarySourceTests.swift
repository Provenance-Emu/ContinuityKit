@testable import ContinuityRemoteLibrary
import ContinuityKit
import Foundation
import PVRemoteLibrary
import PVSystems
import XCTest

private let peerID = String(repeating: "ab", count: 32)
private let gameBytes = Data("rom bytes".utf8)
// SHA-256 of "rom bytes".
private let gameSHA = "8389992d3afe0811c2c4330fae2fce4223c95bcc1dd574186d452076be6edab6"

private actor StubCatalogue: ContinuityPeerCatalogue {
    var requests: [(systems: Set<String>, search: String, cursor: String?)] = []
    let json: Data

    init(json: String) { self.json = Data(json.utf8) }

    func page(systems: Set<String>, search: String, limit: Int,
              after cursor: String?) async throws -> ContinuityV2CataloguePage {
        requests.append((systems, search, cursor))
        return try JSONDecoder().decode(ContinuityV2CataloguePage.self, from: json)
    }

    func artwork(key: String, etag: String?) async throws -> ContinuityV2AnonymousCatalogueClient.Artwork {
        switch key {
        case "game-1": return etag == "v1" ? .unchanged : .image(Data([1, 2]), etag: "v1")
        default: return .missing
        }
    }
}

private struct StubTransfer: ContinuityPeerTransfer {
    let files: [ContinuityV2TransferManifest.File]
    var fails = false

    func manifest(for entry: ContinuityV2CatalogueEntry) async throws -> ContinuityV2TransferManifest {
        try ContinuityV2TransferManifest(key: entry.key, identity: entry.identity, files: files)
    }

    func download(_ file: ContinuityV2TransferManifest.File, key: String, to staging: URL,
                  progress: @escaping @Sendable (UInt64) -> Void) async throws {
        if fails { throw URLError(.networkConnectionLost) }
        try gameBytes.write(to: staging)
        progress(file.sizeBytes)
    }
}

private let pageJSON = """
{"catalogVersion":"r1","nextCursor":"c2","entries":[
 {"key":"game-1","hasArtwork":true,"identity":{"system":"com.provenance.gba","title":"Fixture Quest",
  "sizeBytes":9,"md5":"0123456789abcdef0123456789abcdef","discNumber":1,"revision":2}},
 {"key":"game-2","hasArtwork":false,"identity":{"system":"com.provenance.unknownsystem","title":"Other","sizeBytes":4}}
]}
"""

final class ContinuityPeerLibrarySourceTests: XCTestCase {
    private func record(systems: [String] = ["gba", "snes"]) throws -> ContinuityV2DiscoveryRecord {
        try XCTUnwrap(ContinuityV2DiscoveryRecord(app: .provenance, peerID: peerID, deviceType: "pd",
                                                  capabilities: [.library], systems: systems))
    }

    private func gameFile(path: String = "Fixture Quest.gba") -> ContinuityV2TransferManifest.File {
        .init(path: path, kind: "game", sizeBytes: UInt64(gameBytes.count), sha256: gameSHA, required: true)
    }

    func testInfoNamesThePeer() throws {
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Joe's iPad",
                                                 catalogue: StubCatalogue(json: pageJSON))
        XCTAssertEqual(source.info.id.rawValue, "continuity:" + peerID)
        XCTAssertEqual(source.info.kind, .peer)
        XCTAssertEqual(source.info.symbol, "ipad")
        XCTAssertTrue(source.capabilities.contains(.paging))
    }

    func testPageAsksForFullSystemIdentifiersAndMapsEntries() async throws {
        let catalogue = StubCatalogue(json: pageJSON)
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Peer", catalogue: catalogue)

        let page = try await source.page(CatalogueQuery(search: "quest"), after: CatalogueCursor("c1"))

        let requests = await catalogue.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.systems, ["com.provenance.gba", "com.provenance.snes"])
        XCTAssertEqual(request.search, "quest")
        XCTAssertEqual(request.cursor, "c1")
        XCTAssertEqual(page.next, CatalogueCursor("c2"))
        XCTAssertEqual(page.games.count, 2)
        let game = page.games[0]
        XCTAssertEqual(game.sourceGameID, "game-1")
        XCTAssertEqual(game.system, .GBA)
        XCTAssertEqual(game.md5, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(game.sizeBytes, 9)
        XCTAssertEqual(game.artKey, "game-1")
        XCTAssertEqual(game.discNumber, 1)
        XCTAssertEqual(game.revision, 2)
        XCTAssertNil(page.games[1].system)
        XCTAssertEqual(page.games[1].platformName, "com.provenance.unknownsystem")
        XCTAssertNil(page.games[1].artKey)
    }

    func testPageWithNoSharedSystemSkipsTheRequest() async throws {
        let catalogue = StubCatalogue(json: pageJSON)
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Peer", catalogue: catalogue)

        let page = try await source.page(CatalogueQuery(systems: [.N64]), after: nil)

        XCTAssertTrue(page.games.isEmpty)
        let requests = await catalogue.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testArtworkMapsEachAnswer() async throws {
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Peer",
                                                 catalogue: StubCatalogue(json: pageJSON))
        let games = try await source.page(CatalogueQuery(), after: nil).games

        let fresh = try await source.artwork(for: games[0], etag: nil)
        XCTAssertEqual(fresh, .image(Data([1, 2]), etag: "v1"))
        let unchanged = try await source.artwork(for: games[0], etag: "v1")
        XCTAssertEqual(unchanged, .notModified)
        let none = try await source.artwork(for: games[1], etag: nil)
        XCTAssertEqual(none, ArtworkResult.none)
    }

    func testFetchWithoutGrantIsRefused() async throws {
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Peer",
                                                 catalogue: StubCatalogue(json: pageJSON))
        let game = try await source.page(CatalogueQuery(), after: nil).games[0]

        do {
            _ = try await source.fetch(game, into: FileManager.default.temporaryDirectory) { _ in }
            XCTFail("expected notAuthorized")
        } catch let error as ContinuityPeerSourceError {
            XCTAssertEqual(error, .notAuthorized)
        }
    }

    func testFetchWritesFilesIntoANewFolder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Peer",
                                                 catalogue: StubCatalogue(json: pageJSON),
                                                 transfer: StubTransfer(files: [gameFile(path: "disc/Fixture Quest.gba")]))
        let game = try await source.page(CatalogueQuery(), after: nil).games[0]

        let fetched = try await source.fetch(game, into: directory) { _ in }

        XCTAssertEqual(fetched.directory.deletingLastPathComponent().standardizedFileURL,
                       directory.standardizedFileURL)
        XCTAssertEqual(fetched.files.map(\.lastPathComponent), ["Fixture Quest.gba"])
        XCTAssertEqual(try Data(contentsOf: fetched.files[0]), gameBytes)
    }

    func testFailedFetchRemovesItsFolder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Peer",
                                                 catalogue: StubCatalogue(json: pageJSON),
                                                 transfer: StubTransfer(files: [gameFile()], fails: true))
        let game = try await source.page(CatalogueQuery(), after: nil).games[0]

        do {
            _ = try await source.fetch(game, into: directory) { _ in }
            XCTFail("expected the download error")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testOverflowingManifestSizesAreRefused() async throws {
        let huge = ContinuityV2TransferManifest.File(path: "a.gba", kind: "game", sizeBytes: .max, sha256: gameSHA,
                                                     required: true)
        let more = ContinuityV2TransferManifest.File(path: "b.gba", kind: "game", sizeBytes: 1, sha256: gameSHA,
                                                     required: false)
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Peer",
                                                 catalogue: StubCatalogue(json: pageJSON),
                                                 transfer: StubTransfer(files: [huge, more]))
        let game = try await source.page(CatalogueQuery(), after: nil).games[0]
        do {
            _ = try await source.fetch(game, into: FileManager.default.temporaryDirectory) { _ in }
            XCTFail("expected invalidManifest")
        } catch let error as ContinuityPeerSourceError {
            XCTAssertEqual(error, .invalidManifest)
        }
    }

    func testUnlistedGameIsUnknown() async throws {
        let source = ContinuityPeerLibrarySource(record: try record(), name: "Peer",
                                                 catalogue: StubCatalogue(json: pageJSON),
                                                 transfer: StubTransfer(files: [gameFile()]))
        let stranger = LibraryGame(source: source.info.id, sourceGameID: "never-listed", title: "X",
                                   system: .GBA, platformName: "GBA")
        do {
            _ = try await source.fetch(stranger, into: FileManager.default.temporaryDirectory) { _ in }
            XCTFail("expected unknownGame")
        } catch let error as ContinuityPeerSourceError {
            XCTAssertEqual(error, .unknownGame)
        }
    }
}
