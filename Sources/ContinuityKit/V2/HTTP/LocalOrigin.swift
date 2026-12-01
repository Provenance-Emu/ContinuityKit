import Darwin
import Foundation
import dnssd

/// Resolve Bonjour names to a receiver-local, numeric destination. The HTTP
/// client never repeats DNS resolution after we have checked the address.
enum LocalOrigin {
    static func accepts(_ url: URL, scheme: String) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == scheme, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty, let host = parts.host else { return false }
        if isBonjourName(host) { return true }
        let literal = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard let address = IPAddressBytes(string: literal), !address.unmapped.isLoopback else { return false }
        let scope = literal.split(separator: "%", maxSplits: 1).dropFirst().first.map(String.init)
        let interfaces = LANFilter.currentInterfaces()
        if let scope {
            guard !address.isIPv4, address.isLinkLocal else { return false }
            return interfaces.contains { $0.name == scope && $0.contains(address) }
        }
        guard address.isIPv4 || !address.isLinkLocal else { return false }
        return interfaces.contains { $0.contains(address) }
    }

    static func resolve(_ url: URL, scheme: String) async throws -> URL {
        guard accepts(url, scheme: scheme), let host = url.host else { throw URLError(.badURL) }
        guard isBonjourName(host) else { return url }
        let literal = try await BonjourAddressLookup().address(for: host)
        let port = url.port.map { ":\($0)" } ?? ""
        guard let result = URL(string: "\(scheme)://\(literal)\(port)"), accepts(result, scheme: scheme) else { throw URLError(.cannotFindHost) }
        return result
    }

    static func isBonjourName(_ raw: String) -> Bool {
        let host = raw.lowercased()
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.last == "local" && name.utf8.count <= 253 && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }
}

/// The serial queue owns both the DNSServiceRef and its continuation. Results
/// from cellular, loopback, or tunnel interfaces are never used as origins.
private final class BonjourAddressLookup: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.provenance-emu.continuity.local-address")
    private var service: DNSServiceRef?
    private var waiting: CheckedContinuation<String, Error>?
    private var cancelled = false

    func address(for host: String) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.waiting = continuation
                    guard !self.cancelled else { return self.finish(.failure(CancellationError())) }
                    self.start(host)
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func start(_ host: String) {
        let flags = DNSServiceFlags(kDNSServiceFlagsIncludeP2P | kDNSServiceFlagsForceMulticast)
        let status = DNSServiceGetAddrInfo(&service, flags, 0, 0, host, { _, flags, index, status, _, address, _, context in
            guard let context else { return }
            let lookup = Unmanaged<BonjourAddressLookup>.fromOpaque(context).takeUnretainedValue()
            guard status == kDNSServiceErr_NoError else { return lookup.finish(.failure(URLError(.cannotFindHost))) }
            guard flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let address else { return }
            let interfaces = LANFilter.currentInterfaces().filter { if_nametoindex($0.name) == index }
            guard !interfaces.isEmpty else { return }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return }
            let literal = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard let ip = IPAddressBytes(string: literal), !ip.unmapped.isLoopback,
                  let interface = interfaces.first(where: { $0.contains(ip) }) else { return }
            if ip.isIPv4 {
                lookup.finish(.success(literal))
            } else if let text = literal.split(separator: "%").first {
                let zone = ip.isLinkLocal ? "%25" + interface.name : ""
                lookup.finish(.success("[\(text)\(zone)]"))
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        guard status == kDNSServiceErr_NoError, let service, DNSServiceSetDispatchQueue(service, queue) == kDNSServiceErr_NoError else {
            return finish(.failure(URLError(.cannotFindHost)))
        }
        queue.asyncAfter(deadline: .now() + 5) { self.finish(.failure(URLError(.timedOut))) }
    }

    private func finish(_ result: Result<String, Error>) {
        if let service { DNSServiceRefDeallocate(service); self.service = nil }
        waiting?.resume(with: result)
        waiting = nil
    }
}
