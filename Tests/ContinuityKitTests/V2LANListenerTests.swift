#if canImport(Network) && !os(watchOS)
import Foundation
import XCTest
@testable import ContinuityKit

final class V2LANListenerTests: XCTestCase {
    func testPublicReadReachesHandlerAndPrivateRouteRequiresTLS() async throws {
        let listener = ContinuityV2LANListener(name: "Continuity test", allowsAnonymousBrowse: { true }) { request in
            .json(Data((request.remoteAddress ?? "").utf8))
        }
        let port = try await listener.start(firstPort: UInt16.random(in: 41000...49000))
        defer { listener.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/continuity/v2/"))
        let (body, response) = try await session.data(from: base.appendingPathComponent("catalog"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "127.0.0.1")
        let (_, restricted) = try await session.data(from: base.appendingPathComponent("session"))
        XCTAssertEqual((restricted as? HTTPURLResponse)?.statusCode, 403)
    }
}
#endif
