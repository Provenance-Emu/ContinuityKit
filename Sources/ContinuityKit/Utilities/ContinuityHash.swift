import CryptoKit
import Foundation

@frozen public enum ContinuityHash {
    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Streaming file hash (1 MiB chunks) — game files run to gigabytes.
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            // FileHandle can autorelease each read until the caller returns.
            // Keep temporary allocations bounded even for multi-disc transfers.
            let data = try autoreleasepool { try handle.read(upToCount: 1_048_576) }
            guard let chunk = data, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
