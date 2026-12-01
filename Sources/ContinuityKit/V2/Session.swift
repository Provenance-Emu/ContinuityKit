import Foundation

public struct ContinuityV2Session: Codable, Equatable, Sendable {
    public let key: String
    public let identity: ContinuityV2GameIdentity

    public init(key: String, identity: ContinuityV2GameIdentity) {
        self.key = key
        self.identity = identity
    }
}

/// Host-only generation distinguishes two sessions of the same game.
public struct ContinuityV2ActiveSession: Sendable {
    public let id: UUID
    public let description: ContinuityV2Session

    public init(id: UUID = UUID(), description: ContinuityV2Session) {
        self.id = id
        self.description = description
    }
}

public protocol ContinuityV2SessionProviding: Sendable {
    func currentSession() async -> ContinuityV2ActiveSession?
    /// Return the game and any explicitly authorized, compatible save snapshots.
    /// Snapshots must stay immutable while they can be served.
    func mint(_ session: ContinuityV2ActiveSession, grant: ContinuityV2HostAuthorization.Grant) async throws -> ContinuityV2HostedTransfer?
}
