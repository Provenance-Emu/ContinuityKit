import CryptoKit
import Foundation

/// In-memory authorization state for one Continuity v2 listener.
public actor ContinuityV2HostAuthorization {
    public enum Policy: Sendable {
        case deny
        case ask
        case grant(Set<String>)
    }

    public enum Failure: Error, Equatable {
        case challengeExpired
        case denied
        case capacityReached
    }

    public struct Challenge: Codable, Sendable {
        public let authId: String
        public let server: ContinuityV2AuthPeer
        public let nonce: Data
        public let expiresAt: Date
    }

    public struct Approval: Sendable {
        public let authId: String
        public let client: ContinuityV2AuthPeer
        public let scopes: [String]
    }

    public struct Token: Codable, Sendable {
        public let token: String
        public let scopes: [String]
        public let expiresAt: Date
    }

    public struct Grant: Sendable {
        public let client: ContinuityV2AuthPeer
        public let scopes: Set<String>
        public let saveFormats: [String]
        public let verifiedSameAccount: Bool
    }

    public enum Completion: Sendable {
        case needsApproval(Approval)
        case pending
        case authorized(Token)
    }

    private enum Decision {
        case awaitingSignature
        case awaitingApproval(Data)
        case approved(Data, Set<String>)
    }

    private struct Exchange {
        let client: ContinuityV2AuthPeer
        let source: String
        let transcript: ContinuityV2AuthTranscript
        let requested: Set<String>
        let saveFormats: [String]
        let expiresAt: Date
        var accountScopes: (@Sendable () -> Set<String>)?
        var decision: Decision = .awaitingSignature
    }

    private struct IssuedGrant {
        let grant: Grant
        let accountScopes: (@Sendable () -> Set<String>)?
        let requiresTrustedPolicy: Bool
        let expiresAt: Date
    }

    public static let tokenLifetime: TimeInterval = 3600
    private static let supportedScopes: Set<String> = ["browse", "copy", "saves", "continue"]

    private let server: ContinuityV2AuthPeer
    private let policy: @Sendable (ContinuityV2AuthPeer) -> Policy
    private let now: @Sendable () -> Date
    private var exchanges: [String: Exchange] = [:]
    private var recentAccountChecks: [(source: String, date: Date)] = []
    private var grants: [SHA256Digest: IssuedGrant] = [:]

    /// Policy must read current trust and sharing settings on every invocation.
    public init(
        server: ContinuityV2AuthPeer,
        policy: @escaping @Sendable (ContinuityV2AuthPeer) -> Policy,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.server = server
        self.policy = policy
        self.now = now
    }

    /// Source is the transport-observed, normalized remote IP address without its port.
    public func start(
        source: String,
        client: ContinuityV2AuthPeer,
        scopes: [String],
        saveFormats: [String] = []
    ) throws -> Challenge {
        let time = now()
        prune(at: time)
        let sourceCount = exchanges.values.filter { $0.source == source }.count
        guard exchanges.count < 32, sourceCount < 4 else { throw Failure.capacityReached }
        let id = UUID().uuidString.lowercased()
        let nonce = ContinuityPairingMath.makeNonce()
        let transcript = try ContinuityV2AuthTranscript(
            authID: id, client: client, server: server, nonce: nonce, scopes: scopes, saveFormats: saveFormats
        )
        let expiresAt = time.addingTimeInterval(120)
        exchanges[id] = Exchange(
            client: client, source: source, transcript: transcript, requested: Self.supportedScopes.intersection(scopes),
            saveFormats: saveFormats, expiresAt: expiresAt
        )
        return Challenge(authId: id, server: server, nonce: nonce, expiresAt: expiresAt)
    }

    public func complete(authId: String, signature: Data, checkAccount: Bool = false) throws -> Completion {
        let time = now()
        prune(at: time)
        guard var exchange = exchanges[authId] else { throw Failure.challengeExpired }

        switch exchange.decision {
        case .awaitingSignature:
            guard exchange.transcript.verifies(clientSignature: signature) else { throw Failure.denied }
            switch policy(exchange.client) {
            case .deny:
                exchanges[authId] = nil
                throw Failure.denied
            case .ask:
                guard !exchange.requested.isEmpty else {
                    exchanges[authId] = nil
                    throw Failure.denied
                }
                exchange.decision = .awaitingApproval(signature)
                exchanges[authId] = exchange
                return .needsApproval(Approval(authId: authId, client: exchange.client, scopes: exchange.requested.sorted()))
            case .grant(let allowed):
                if checkAccount {
                    exchange.decision = .awaitingApproval(signature)
                    exchanges[authId] = exchange
                    return .needsApproval(Approval(authId: authId, client: exchange.client, scopes: exchange.requested.sorted()))
                }
                return try issue(authId: authId, exchange: exchange, allowed: allowed, at: time, requiresTrustedPolicy: true)
            }
        case .awaitingApproval(let accepted):
            guard signature == accepted else { throw Failure.denied }
            if case .deny = policy(exchange.client) {
                exchanges[authId] = nil
                throw Failure.denied
            }
            return .pending
        case .approved(let accepted, let allowed):
            guard signature == accepted else { throw Failure.denied }
            switch policy(exchange.client) {
            case .deny:
                exchanges[authId] = nil
                throw Failure.denied
            case .ask:
                return try issue(authId: authId, exchange: exchange, allowed: allowed, at: time)
            case .grant(let current):
                // An account proof confirms ownership without taking away scopes
                // the owner already granted this app. Trust revocation still wins.
                let effective = exchange.accountScopes != nil ? current : allowed.intersection(current)
                return try issue(authId: authId, exchange: exchange, allowed: effective, at: time, requiresTrustedPolicy: true)
            }
        }
    }

    func issueForTrustedPeer(authId: String, signature: Data) throws -> Token? {
        let time = now()
        prune(at: time)
        guard let exchange = exchanges[authId], case .awaitingApproval(let accepted) = exchange.decision,
              accepted == signature, case .grant(let scopes) = policy(exchange.client) else { return nil }
        guard case .authorized(let token) = try issue(authId: authId, exchange: exchange, allowed: scopes, at: time,
                                                     requiresTrustedPolicy: true) else { return nil }
        return token
    }

    /// Resolves a verified prompt. An empty grant records denial until expiry or collection.
    @discardableResult
    public func resolveApproval(authId: String, allowing scopes: Set<String>) -> Bool {
        prune(at: now())
        guard var exchange = exchanges[authId], case .awaitingApproval(let signature) = exchange.decision else { return false }
        exchange.decision = .approved(signature, scopes)
        exchanges[authId] = exchange
        return true
    }

    func isAwaitingApproval(_ id: String) -> Bool {
        prune(at: now())
        guard let exchange = exchanges[id], case .awaitingApproval = exchange.decision else { return false }
        if case .deny = policy(exchange.client) { return false }
        return true
    }

    /// Attempt automatic approval only after verifying the peer's signature and the
    /// transport's server identity. The host supplies its enabled same-account scopes.
    /// A false result leaves the ordinary PIN approval path available.
    /// Hosts using a fixed snapshot must revoke all exchanges and grants when settings change.
    @available(*, deprecated, message: "Pass a closure that reads current same-account scopes when settings can change.")
    public func resolveSameAccount(
        authId: String, proof: ContinuityV2PrivateAccountProof, allowing scopes: Set<String>
    ) async -> Bool {
        await resolveSameAccount(authId: authId, proof: proof, allowing: { scopes })
    }

    public func resolveSameAccount(
        authId: String, proof: ContinuityV2PrivateAccountProof,
        allowing accountScopes: @escaping @Sendable () -> Set<String>
    ) async -> Bool {
        prune(at: now())
        guard let exchange = exchanges[authId], !exchange.requested.isDisjoint(with: accountScopes()),
              case .awaitingApproval(let signature) = exchange.decision else { return false }
        let time = now()
        recentAccountChecks.removeAll { time.timeIntervalSince($0.date) >= 60 }
        guard recentAccountChecks.count < 24,
              recentAccountChecks.filter({ $0.source == exchange.source }).count < 4 else { return false }
        recentAccountChecks.append((exchange.source, time))
        guard await proof.matches(client: exchange.client, server: server, signature: signature) else { return false }
        // CloudKit suspended this actor. resolveApproval rechecks expiry, revocation
        // and pending state, and complete rechecks live host policy before issuance.
        let allowed = exchange.requested.intersection(accountScopes())
        guard !allowed.isEmpty, resolveApproval(authId: authId, allowing: allowed) else { return false }
        exchanges[authId]?.accountScopes = accountScopes
        return true
    }

    public func hasValidToken(_ token: String) -> Bool {
        prune(at: now())
        guard let issued = grants[SHA256.hash(data: Data(token.utf8))] else { return false }
        return !effectiveScopes(for: issued).isEmpty
    }

    /// Checks a scoped bearer grant against live policy. The same peer may hold separate app grants.
    public func authorize(token: String, requiring scope: String) -> Grant? {
        prune(at: now())
        guard let issued = grants[SHA256.hash(data: Data(token.utf8))] else { return nil }
        let grant = issued.grant
        let effective = effectiveScopes(for: issued)
        guard effective.contains(scope) else { return nil }
        return Grant(client: grant.client, scopes: effective, saveFormats: grant.saveFormats,
                     verifiedSameAccount: issued.accountScopes?().contains(scope) == true)
    }

    private func effectiveScopes(for issued: IssuedGrant) -> Set<String> {
        let scopes = issued.grant.scopes
        switch policy(issued.grant.client) {
        case .deny: return []
        case .ask:
            guard !issued.requiresTrustedPolicy else { return [] }
            return issued.accountScopes.map { scopes.intersection($0()) } ?? scopes
        case .grant(let current):
            return current.intersection(scopes)
        }
    }

    /// Revokes all grants and exchanges for this signing identity across its apps.
    public func revoke(peerID: String) {
        revoke(peerIDs: [peerID])
    }

    /// Revokes every signing identity the host has associated with a device.
    public func revoke(peerIDs: Set<String>) {
        exchanges = exchanges.filter { !peerIDs.contains($0.value.client.pid) }
        grants = grants.filter { !peerIDs.contains($0.value.grant.client.pid) }
    }

    /// Call on CKAccountChanged and when disabling sharing or replacing the listener.
    public func revokeAll() {
        exchanges.removeAll()
        grants.removeAll()
    }

    private func prune(at time: Date) {
        exchanges = exchanges.filter { $0.value.expiresAt > time }
        grants = grants.filter { $0.value.expiresAt > time }
    }

    private func issue(authId: String, exchange: Exchange, allowed: Set<String>, at time: Date, requiresTrustedPolicy: Bool = false) throws -> Completion {
        let current = requiresTrustedPolicy ? allowed : (exchange.accountScopes.map { allowed.intersection($0()) } ?? allowed)
        let scopes = exchange.requested.intersection(current)
        guard !scopes.isEmpty else {
            if exchange.accountScopes != nil, case .ask = policy(exchange.client),
               case .approved(let signature, _) = exchange.decision {
                var pending = exchange
                pending.accountScopes = nil
                pending.decision = .awaitingApproval(signature)
                exchanges[authId] = pending
                return .needsApproval(Approval(authId: authId, client: exchange.client, scopes: exchange.requested.sorted()))
            }
            exchanges[authId] = nil
            throw Failure.denied
        }
        guard grants.count < 16 else { throw Failure.capacityReached }
        let token = BearerTokenValidator.mintToken()
        let expiresAt = time.addingTimeInterval(Self.tokenLifetime)
        let grant = Grant(client: exchange.client, scopes: scopes, saveFormats: exchange.saveFormats, verifiedSameAccount: exchange.accountScopes != nil)
        grants[SHA256.hash(data: Data(token.utf8))] = IssuedGrant(grant: grant, accountScopes: exchange.accountScopes, requiresTrustedPolicy: requiresTrustedPolicy, expiresAt: expiresAt)
        exchanges[authId] = nil
        return .authorized(Token(token: token, scopes: scopes.sorted(), expiresAt: expiresAt))
    }
}
