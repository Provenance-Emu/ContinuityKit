import ContinuityKit
import XCTest

final class LANHostnameTests: XCTestCase {
    func testLocalHostnameUsesValidatedOrigins() {
        XCTAssertEqual(LANFilter.baseURLs(port: 8080, interfaces: []),
                       LANFilter.baseURLs(port: 8080, interfaces: [], hostName: LANFilter.localHostName()))
        XCTAssertEqual(LANFilter.baseURLs(port: 8080, interfaces: [], hostName: "console", useTLS: true).first?.host, "console.local")
        XCTAssertTrue(LANFilter.baseURLs(port: 8080, interfaces: [], hostName: nil).isEmpty)
    }
}
