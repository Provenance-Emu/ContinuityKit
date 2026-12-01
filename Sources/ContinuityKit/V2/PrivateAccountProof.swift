import CloudKit
import CryptoKit
import Foundation

/// A private CloudKit record binds the local signing identity to one live auth exchange.
/// Both apps supply the same entitled container. No Apple account identifier is exchanged.
public struct ContinuityV2PrivateAccountProof: Sendable {
    private let database: CKDatabase
    private static let recordType = "ContinuityAccountProof"

    public init(container: CKContainer) {
        database = container.privateCloudDatabase
    }

    /// Client side. Call only for an outgoing connection the app initiated to an
    /// authenticated server. The signing identity must belong to the local installation.
    public func publish(
        challenge: ContinuityV2HostAuthorization.Challenge,
        localIdentity: ContinuityPeerIdentity,
        app: String,
        scopes: [String],
        saveFormats: [String] = []
    ) async throws {
        _ = try await publishSignature(challenge: challenge, localIdentity: localIdentity, app: app, scopes: scopes, saveFormats: saveFormats)
    }

    /// Return the exact signed proof stored in CloudKit for the wire completion.
    public func publishSignature(
        challenge: ContinuityV2HostAuthorization.Challenge, localIdentity: ContinuityPeerIdentity,
        app: String, scopes: [String], saveFormats: [String] = []
    ) async throws -> Data {
        guard challenge.expiresAt > Date() else { throw ContinuityV2HostAuthorization.Failure.challengeExpired }
        let key = localIdentity.publicKeyData
        let client = ContinuityV2AuthPeer(
            pid: ContinuityV2AuthPeer.peerID(for: key), app: app, name: localIdentity.name, publicKey: key
        )
        let transcript = try ContinuityV2AuthTranscript(
            authID: challenge.authId, client: client, server: challenge.server,
            nonce: challenge.nonce, scopes: scopes, saveFormats: saveFormats
        )
        let record = CKRecord(recordType: Self.recordType, recordID: Self.recordID(client: client, server: challenge.server))
        let signature = try localIdentity.signingKey.signature(for: transcript.bytes)
        record["signature"] = signature
        // One slot per app pair and device key pair. A newer exchange can replace
        // the proof. A racing older exchange will require interactive approval.
        let result = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
        guard let saved = result.saveResults[record.recordID] else { throw ContinuityV2HostAuthorization.Failure.denied }
        _ = try saved.get()
        return signature
    }

    /// Host side. Failure, offline operation and concurrent replacement all fall back to PIN.
    func matches(client: ContinuityV2AuthPeer, server: ContinuityV2AuthPeer, signature: Data) async -> Bool {
        guard let record = try? await database.record(for: Self.recordID(client: client, server: server)),
              record.recordType == Self.recordType,
              let stored = record["signature"] as? Data else { return false }
        return stored == signature
    }

    private static func recordID(client: ContinuityV2AuthPeer, server: ContinuityV2AuthPeer) -> CKRecord.ID {
        CKRecord.ID(recordName: "continuity-\(client.app)-\(client.pid)-\(server.app)-\(server.pid)")
    }
}
