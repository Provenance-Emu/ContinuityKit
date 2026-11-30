#if canImport(Network) && !os(watchOS)
import CryptoKit
import Foundation
import Network
import Security
internal import X509

/// Ephemeral TLS leaf signed by the device's long-lived continuity key.
/// The private TLS key lives only as long as the listener identity.
public enum ContinuityV2PeerTLS {
    public enum Failure: Error { case identityCreation }

    public static func listenerIdentity(for identity: ContinuityPeerIdentity, app: ContinuityV2DiscoveryRecord.App) throws -> sec_identity_t {
        let tlsKey = P256.Signing.PrivateKey()
        let now = Date()
        let peerID = ContinuityV2AuthPeer.peerID(for: identity.publicKeyData)
        let name = try subject(peerID: peerID, app: app.rawValue)
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: .init(tlsKey.publicKey),
            notValidBefore: now.addingTimeInterval(-300), notValidAfter: now.addingTimeInterval(7 * 86400),
            issuer: name, subject: name, extensions: Certificate.Extensions {},
            issuerPrivateKey: .init(identity.signingKey)
        )
        let keyAttributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256
        ]
        let secCertificate = try SecCertificate.makeWithCertificate(certificate)
        guard let privateKey = SecKeyCreateWithData(tlsKey.x963Representation as CFData, keyAttributes as CFDictionary, nil),
              let identity = SecIdentityCreate(nil, secCertificate, privateKey),
              let tlsIdentity = sec_identity_create(identity) else { throw Failure.identityCreation }
        return tlsIdentity
    }

    /// The TLS stack proves possession of the leaf private key. Verify who issued that
    /// leaf before sending a bearer credential or publishing an account proof.
    public static func verifies(_ leaf: SecCertificate, for peer: ContinuityV2AuthPeer, now: Date = Date()) -> Bool {
        guard ContinuityV2DiscoveryRecord.App(rawValue: peer.app) != nil,
              peer.pid == ContinuityV2AuthPeer.peerID(for: peer.publicKey),
              let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: peer.publicKey),
              let certificate = try? Certificate(leaf),
              let expected = try? subject(peerID: peer.pid, app: peer.app),
              certificate.subject == expected, certificate.issuer == expected,
              certificate.notValidBefore <= now, now <= certificate.notValidAfter else { return false }
        return Certificate.PublicKey(signer).isValidSignature(certificate.signature, for: certificate)
    }

    private static func subject(peerID: String, app: String) throws -> DistinguishedName {
        try DistinguishedName { OrganizationName("Continuity v2"); OrganizationalUnitName(app); CommonName(peerID) }
    }
}
#endif
