import ContinuityKit
import Foundation
import XCTest

final class V2TransferManifestTests: XCTestCase {
    private typealias Manifest = ContinuityV2TransferManifest

    private func fixture(_ name: String, _ keys: [String]) throws -> Data {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/wire/v2/fixtures")
        var value = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(name)))
        for key in keys { value = try XCTUnwrap((value as? [String: Any])?[key]) }
        return try JSONSerialization.data(withJSONObject: value)
    }

    func testCatalogueAndMintUseTheSameManifestShape() throws {
        for (name, example) in [("transfer.json", "approved"), ("session.json", "mint")] {
            let data = try fixture(name, [example, "response", "body"])
            let manifest = try JSONDecoder().decode(Manifest.self, from: data)
            XCTAssertEqual(manifest.identity.discNumber, 0)
            XCTAssertEqual(manifest.identity.revision, 1)
            let files = try manifest.filesForTransfer(supportedKinds: ["game"], caseSensitive: false)
            XCTAssertEqual(files.map(\.path), ["demo.gdi", "track 1.bin"])
            let encoded = try JSONEncoder().encode(manifest)
            XCTAssertEqual(try JSONDecoder().decode(Manifest.self, from: encoded), manifest)
            XCTAssertThrowsError(try manifest.filesForTransfer(supportedKinds: [], caseSensitive: true))
        }
    }

    func testUnsafePathsAndDigestsFailBeforeFileSelection() throws {
        let data = try fixture("rejected.json", ["unsafeManifest", "body"])
        XCTAssertThrowsError(try JSONDecoder().decode(Manifest.self, from: data))
        let identity = ContinuityV2GameIdentity(system: "com.provenance.gamecube", title: "Disc", sizeBytes: 1)
        let digest = String(repeating: "0", count: 64)
        func manifest(_ paths: [String], sha256: String) throws -> Manifest {
            try Manifest(key: "disc", identity: identity, files: paths.map {
                .init(path: $0, kind: "game", sizeBytes: 1, sha256: sha256, required: true)
            })
        }
        for paths in [["/disc"], ["a//disc"], ["dir", "dir/disc"], ["dir/disc", "dir"], ["disc", "disc"]] {
            XCTAssertThrowsError(try manifest(paths, sha256: digest))
        }
        XCTAssertThrowsError(try manifest(["disc"], sha256: "abcd"))
        let distinct = try manifest(["Dir/disc", "dir/DISC"], sha256: digest)
        XCTAssertThrowsError(try distinct.filesForTransfer(supportedKinds: ["game"], caseSensitive: false))
        XCTAssertEqual(try distinct.filesForTransfer(supportedKinds: ["game"], caseSensitive: true).count, 2)
    }
}
