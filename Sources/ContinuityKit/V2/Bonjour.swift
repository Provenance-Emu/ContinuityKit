#if canImport(Network) && !os(watchOS)
import Foundation
import Network

extension ContinuityV2DiscoveryRecord {
    /// Keep individual DNS strings intact so a duplicate security-sensitive key
    /// cannot silently replace an earlier value during dictionary conversion.
    init?(bonjourTXT: Data) {
        var items = [Data]()
        var index = bonjourTXT.startIndex
        while index < bonjourTXT.endIndex {
            let length = Int(bonjourTXT[index])
            index += 1
            guard length <= bonjourTXT.endIndex - index else { return nil }
            items.append(bonjourTXT.subdata(in: index..<index + length))
            index += length
        }
        self.init(txtItems: items)
    }

    public func bonjourService(name: String) -> NWListener.Service {
        var data = Data()
        for item in txtItems {
            data.append(UInt8(item.count))
            data.append(item)
        }
        // Generic device names collide on a LAN. Keep custom names intact and
        // distinguish generic ones before Bonjour assigns a transient number.
        let genericNames = ["iPad", "iPhone", "Mac", "Apple TV"]
        let generic = genericNames.contains(name) || genericNames.contains { name == "Provenance on \($0)" }
        let label = generic ? "\(name) · \(peerID.prefix(6))" : name
        return NWListener.Service(name: label, type: Self.serviceType, domain: "local.", txtRecord: data)
    }
}

/// Browsing supplies connection candidates. Host authorization happens after discovery.
public enum ContinuityV2Bonjour {
    public struct Peer: Sendable {
        public let endpoint: NWEndpoint
        public let name: String
        public let advertisement: ContinuityV2DiscoveryRecord
    }

    public static func peers(excluding localPeerID: String?) -> AsyncThrowingStream<[Peer], Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            parameters.prohibitedInterfaceTypes = [.cellular, .other]
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: ContinuityV2DiscoveryRecord.serviceType, domain: "local.")
            let browser = NWBrowser(for: descriptor, using: parameters)
            browser.browseResultsChangedHandler = { results, _ in
                let peers = results.compactMap { result -> Peer? in
                    guard case let .service(name, _, _, _) = result.endpoint,
                          case let .bonjour(txt) = result.metadata,
                          let advertisement = ContinuityV2DiscoveryRecord(bonjourTXT: txt.data),
                          advertisement.peerID != localPeerID else { return nil }
                    return Peer(endpoint: result.endpoint, name: name, advertisement: advertisement)
                }
                let ordered = peers.sorted {
                    ($0.name, $0.advertisement.app.rawValue, $0.advertisement.peerID, $0.endpoint.debugDescription)
                        < ($1.name, $1.advertisement.app.rawValue, $1.advertisement.peerID, $1.endpoint.debugDescription)
                }
                var seen: Set<String> = []
                continuation.yield(ordered.filter { seen.insert($0.advertisement.app.rawValue + ":" + $0.advertisement.peerID).inserted })
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .failed(let error): continuation.finish(throwing: error)
                case .cancelled: continuation.finish()
                default: break
                }
            }
            continuation.onTermination = { @Sendable _ in browser.cancel() }
            browser.start(queue: DispatchQueue(label: "org.provenance-emu.continuity.v2.browse"))
        }
    }
}
#endif
