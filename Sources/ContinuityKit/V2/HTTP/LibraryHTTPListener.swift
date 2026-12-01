//
//  ContinuityV2LANListener.swift
//  Adapted from Provenance/PVLibrarySharing
//
//  One HTTP/1.1 listener per advertised dialect (spec §4).
//

import Foundation

#if canImport(Network) && !os(watchOS)
import Network
import OSLog
import os
import Security

/// LAN-only HTTP/1.1 transport for the v2 service. The host handler enforces
/// sharing settings, route scopes and the visibility of catalogue entries.
public final class ContinuityV2LANListener: @unchecked Sendable {
    /// The first port tried; the next free one is taken when it is busy.
    public static let defaultFirstPort: UInt16 = 8484
    static let portAttempts: UInt16 = 32
    /// File bodies go out in chunks of this size, each send awaited.
    static let fileChunkBytes = 256 * 1024
    /// An idle keep-alive connection is closed after this long.
    static let idleTimeout: TimeInterval = 30

    public let name: String
    private let allowsAnonymousBrowse: @Sendable () -> Bool
    private let tlsIdentity: sec_identity_t?
    private let identityProvider: (@Sendable () throws -> sec_identity_t)?
    private var advertisement: NWListener.Service?
    private var renewal: DispatchWorkItem?
    private let handler: ContinuityV2RequestHandler
    private let interfaces: @Sendable () -> [LocalInterfaceAddress]
    private let queue: DispatchQueue
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// The bound port, or `nil` before `start`, after `stop` and after the socket died.
    private let boundPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
    public private(set) var port: UInt16? {
        get { boundPort.withLock { $0 } }
        set { boundPort.withLock { $0 = newValue } }
    }
    private var generation = UUID()
    private struct PendingHandler {
        let source: IPAddressBytes
        let task: Task<Void, Never>
    }
    private var handlerTasks: [ObjectIdentifier: PendingHandler] = [:]
    /// Called once, off the caller's thread, when a listener that was `.ready` fails on its
    /// own (iOS defuncts suspended apps' sockets). `port` is already `nil` by then.
    private let onUnexpectedStop: (@Sendable () -> Void)?

    /// - Parameters:
    ///   - name: For logs ("iFly dialect").
    ///   - interfaces: The LAN filter's interface list, read per connection so
    ///     a network change applies at once. Tests pass a fixed list.
    /// Supply a provider for long-running TLS listeners. It should mint a fresh
    /// seven-day peer certificate on each call using the same signing identity.
    public init(
        name: String,
        tlsIdentity: sec_identity_t? = nil,
        identityProvider: (@Sendable () throws -> sec_identity_t)? = nil,
        allowsAnonymousBrowse: @escaping @Sendable () -> Bool = { false },
        interfaces: @escaping @Sendable () -> [LocalInterfaceAddress] = { LANFilter.currentInterfaces() },
        onUnexpectedStop: (@Sendable () -> Void)? = nil,
        handler: @escaping ContinuityV2RequestHandler
    ) {
        self.allowsAnonymousBrowse = allowsAnonymousBrowse
        self.tlsIdentity = tlsIdentity
        self.identityProvider = identityProvider
        self.name = name
        self.handler = handler
        self.interfaces = interfaces
        self.onUnexpectedStop = onUnexpectedStop
        self.queue = DispatchQueue(label: "org.provenance-emu.library-sharing.listener.\(name)")
    }

    deinit {
        listener?.cancel()
        connections.values.forEach { $0.cancel() }
    }

    /// Binds the first free port at or after `firstPort` and starts serving.
    @discardableResult
    public func start(firstPort: UInt16 = ContinuityV2LANListener.defaultFirstPort) async throws -> UInt16 {
        let generation = queue.sync { self.generation }
        var lastError: Error?
        for offset in 0..<Self.portAttempts {
            guard firstPort > 0, UInt32(firstPort) + UInt32(offset) <= UInt32(UInt16.max) else { break }
            let candidate = firstPort + offset
            guard let port = NWEndpoint.Port(rawValue: candidate) else { continue }
            do {
                try Task.checkCancellation()
                try await bind(port, generation: generation)
                return candidate
            } catch is CancellationError { throw CancellationError() } catch NWError.posix(.EALREADY) { throw NWError.posix(.EALREADY) } catch {
                lastError = error
            }
        }
        throw lastError ?? NWError.posix(.EADDRNOTAVAIL)
    }

    /// Publish or withdraw the record on the bound listener. A restarted listener
    /// must receive a fresh record, whose origins can then include its new port.
    public func advertise(_ record: ContinuityV2DiscoveryRecord?, serviceName: String) throws {
        try queue.sync {
            guard listener != nil || port != nil else { throw NWError.posix(.ENOTCONN) }
            advertisement = record?.bonjourService(name: serviceName)
            listener?.service = advertisement
        }
    }

    public func stop() {
        queue.sync {
            generation = UUID()
            renewal?.cancel()
            renewal = nil
            advertisement = nil
            handlerTasks.values.forEach { $0.task.cancel() }
            handlerTasks.removeAll()
            listener?.cancel()
            listener = nil
            port = nil
            connections.values.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    // MARK: - Listener

    private func bind(_ port: NWEndpoint.Port, generation: UUID) async throws {
        let parameters: NWParameters
        if let tlsIdentity = try identityProvider?() ?? tlsIdentity {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, tlsIdentity)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
            parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        } else {
            parameters = .tcp
        }
        parameters.includePeerToPeer = true
        parameters.prohibitedInterfaceTypes = [.cellular, .other]
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: port)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // Every touch of `resumed` happens on `queue`, where the handler runs.
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    guard !resumed else { return }
                    resumed = true
                    guard let self, self.generation == generation, self.listener === listener else {
                        listener?.cancel()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.port = port.rawValue
                    if self.identityProvider != nil { self.scheduleRenewal(port, generation: generation) }
                    continuation.resume()
                case .failed(let error), .waiting(let error):
                    guard !resumed else {
                        if case .failed = state, let listener {
                            Logger(subsystem: "org.provenance-emu.ContinuityKit", category: "listener").warning("Library sharing: \(self?.name ?? "") listener failed on :\(port.rawValue): \(error)")
                            self?.listenerDied(listener)
                        }
                        return
                    }
                    resumed = true
                    listener?.cancel()
                    if self?.listener === listener { self?.listener = nil }
                    continuation.resume(throwing: error)
                case .cancelled:
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(throwing: CancellationError())
                default:
                    return
                }
            }
            queue.async { [self] in
                guard self.generation == generation else { continuation.resume(throwing: CancellationError()); return }
                guard self.listener == nil else { continuation.resume(throwing: NWError.posix(.EALREADY)); return }
                self.listener = listener
                listener.service = self.advertisement
                listener.start(queue: queue)
            }
        }
    }

    // The Network framework snapshots TLS options on bind. Renew only the
    // listening socket, leaving accepted connections and their transfers alive.
    private func scheduleRenewal(_ port: NWEndpoint.Port, generation: UUID) {
        renewal?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, let previous = self.listener else { return }
            previous.cancel()
            self.listener = nil
            Task {
                do {
                    try await self.bind(port, generation: generation)
                } catch {
                    self.queue.async {
                        guard self.generation == generation else { return }
                        self.generation = UUID()
                        self.port = nil
                        self.advertisement = nil
                        if let notify = self.onUnexpectedStop { DispatchQueue.global().async(execute: notify) }
                    }
                }
            }
        }
        renewal = item
        queue.asyncAfter(wallDeadline: .now() + .seconds(6 * 86400), execute: item)
    }

    /// On `queue`. Drops the dead socket so `port` stops naming a port another app may take.
    private func listenerDied(_ dead: NWListener) {
        guard listener === dead else { return }
        generation = UUID()
        handlerTasks.values.forEach { $0.task.cancel() }
        handlerTasks.removeAll()
        dead.cancel()
        listener = nil
        port = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        if let onUnexpectedStop {
            DispatchQueue.global().async(execute: onUnexpectedStop)
        }
    }

    #if DEBUG
    /// Tests: what a post-`.ready` `.failed` does, without a way to kill the socket.
    func simulateUnexpectedFailure() {
        queue.sync {
            guard let listener else { return }
            listenerDied(listener)
        }
    }
    #endif

    // MARK: - Connections (queue-confined)

    private func accept(_ connection: NWConnection) {
        guard connections.count < 32, handlerTasks.count < 32, let remote = Self.remoteAddress(of: connection), LANFilter.isAllowed(remote, interfaces: interfaces()),
              connections.values.filter({ Self.remoteAddress(of: $0)?.unmapped == remote.unmapped }).count < 8,
              handlerTasks.values.filter({ $0.source == remote.unmapped }).count < 8 else {
            Logger(subsystem: "org.provenance-emu.ContinuityKit", category: "listener").debug("Library sharing: \(self.name) refused \(String(describing: connection.endpoint))")
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.handlerTasks[id]?.task.cancel()
                self?.connections[id] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
        readRequest(on: connection, buffer: Data())
    }

    private static func remoteAddress(of connection: NWConnection) -> IPAddressBytes? {
        guard case let .hostPort(host, _) = connection.endpoint else { return nil }
        switch host {
        case .ipv4(let address): return IPAddressBytes(Array(address.rawValue))
        case .ipv6(let address): return IPAddressBytes(Array(address.rawValue))
        case .name(let name, _): return IPAddressBytes(string: name)
        @unknown default: return nil
        }
    }

    /// Reads until a full head (and its body) is buffered, then serves it.
    private func readRequest(on connection: NWConnection, buffer: Data, deadline: DispatchTime = .now() + idleTimeout) {
        if let range = buffer.range(of: HTTP1.headTerminator) {
            let headData = buffer[buffer.startIndex..<range.lowerBound]
            let rest = buffer[range.upperBound...]
            do {
                let head = try HTTP1.parseHead(Data(headData))
                readBody(on: connection, head: head, buffer: Data(rest), deadline: deadline)
            } catch let error as HTTP1.ParseError {
                let status: Int
                switch error {
                case .headTooLarge: status = 431
                case .bodyTooLarge: status = 413
                case .malformed, .unsupportedTransferEncoding: status = 400
                }
                send(.error(status, "bad request"), on: connection, keepAlive: false)
            } catch {
                connection.cancel()
            }
            return
        }
        guard buffer.count <= HTTP1.maxHeadBytes else {
            send(.error(431, "request head too large"), on: connection, keepAlive: false)
            return
        }
        receive(on: connection, deadline: deadline) { [weak self] data in
            self?.readRequest(on: connection, buffer: buffer + data, deadline: deadline)
        }
    }

    private func readBody(on connection: NWConnection, head: HTTP1.Head, buffer: Data, deadline: DispatchTime) {
        let needed = head.contentLength
        if buffer.count >= needed {
            let body = needed > 0 ? Data(buffer.prefix(needed)) : nil
            let leftover = Data(buffer.dropFirst(needed))
            let request = HTTP1.request(head: head, body: body, remoteAddress: Self.remoteAddress(of: connection)?.unmapped.text)
            let browse = request.method == "GET" && [
                "/continuity/v2/catalog", "/continuity/v2/art"
            ].contains(request.path)
            if browse, request.header("Authorization") == nil, !allowsAnonymousBrowse() {
                send(.error(401, "pairing required"), on: connection, keepAlive: false)
                return
            }
            // The cleartext listener serves discovery, public browsing and the PIN
            // exchange. Protect bearer credentials and private operations with TLS.
            if tlsIdentity == nil && identityProvider == nil {
                let publicRead = request.method == "GET" && [
                    "/continuity/v2/hello", "/continuity/v2/catalog", "/continuity/v2/art"
                ].contains(request.path)
                let pairing = request.method == "POST" && [
                    "/continuity/v2/pair/start", "/continuity/v2/pair/complete"
                ].contains(request.path)
                guard request.header("Authorization") == nil, publicRead || pairing else {
                    send(.error(403, "authenticated transport required"), on: connection, keepAlive: false, headOnly: request.method == "HEAD")
                    return
                }
            }
            let handler = handler
            let id = ObjectIdentifier(connection)
            guard let source = Self.remoteAddress(of: connection)?.unmapped, handlerTasks.count < 32,
                  handlerTasks.values.filter({ $0.source == source }).count < 8 else { connection.cancel(); return }
            let task = Task { [weak self] in
                let response = await handler(request)
                guard let self else { return }
                self.queue.async {
                    self.handlerTasks[id] = nil
                    guard self.connections[id] === connection else { return }
                    self.send(response, on: connection, keepAlive: head.keepAlive, headOnly: request.method == "HEAD") { [weak self] in
                        self?.readRequest(on: connection, buffer: leftover)
                    }
                }
            }
            handlerTasks[id] = PendingHandler(source: source, task: task)
            return
        }
        receive(on: connection, deadline: deadline) { [weak self] data in
            self?.readBody(on: connection, head: head, buffer: buffer + data, deadline: deadline)
        }
    }

    private func receive(on connection: NWConnection, deadline: DispatchTime, then: @escaping (Data) -> Void) {
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: deadline, execute: timeout)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
            timeout.cancel()
            if let data, !data.isEmpty {
                then(data)
            } else if isComplete || error != nil {
                connection.cancel()
            }
        }
    }

    // MARK: - Responses

    private func send(_ response: ContinuityV2Response, on connection: NWConnection, keepAlive: Bool, headOnly: Bool = false, next: (() -> Void)? = nil) {
        let finish: (NWError?) -> Void = { error in
            if error != nil || !keepAlive {
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else {
                next?()
            }
        }
        guard HTTP1.permitsResponseBody(status: response.status) else {
            write(HTTP1.responseHead(response, contentLength: 0, keepAlive: keepAlive), on: connection, completion: finish)
            return
        }
        switch response.body {
        case .data(let data):
            let head = HTTP1.responseHead(response, contentLength: Int64(data.count), keepAlive: keepAlive)
            write(headOnly ? head : head + data, on: connection, completion: finish)
        case let .file(url, offset, length):
            guard let handle = withExtendedLifetime(response.retainedTransfer, { try? FileHandle(forReadingFrom: url) }) else {
                send(.error(404, "file unavailable"), on: connection, keepAlive: keepAlive, headOnly: headOnly, next: next)
                return
            }
            guard let end = try? handle.seekToEnd(), let size = Int64(exactly: end) else {
                try? handle.close()
                send(.error(404, "file unavailable"), on: connection, keepAlive: false, headOnly: headOnly)
                return
            }
            var invalidRange = ContinuityV2Response.error(416, "range not satisfiable")
            invalidRange.headers["Content-Range"] = "bytes */\(size)"
            guard offset >= 0, offset <= size, length.map({ $0 >= 0 && $0 <= size - offset }) ?? true else {
                try? handle.close()
                send(invalidRange, on: connection, keepAlive: false, headOnly: headOnly)
                return
            }
            let total = length ?? (size - offset)
            do {
                try handle.seek(toOffset: UInt64(offset))
            } catch {
                try? handle.close()
                send(invalidRange, on: connection, keepAlive: keepAlive, headOnly: headOnly, next: next)
                return
            }
            let head = HTTP1.responseHead(response, contentLength: total, keepAlive: keepAlive)
            if headOnly {
                try? handle.close()
                write(head, on: connection, completion: finish)
                return
            }
            write(head, on: connection) { [weak self] error in
                guard error == nil else {
                    try? handle.close()
                    finish(error)
                    return
                }
                self?.streamFile(handle, remaining: total, on: connection) { error in
                    try? handle.close()
                    finish(error)
                }
            }
        }
    }

    /// Sends `remaining` bytes from `handle`, one chunk per completed send.
    private func streamFile(_ handle: FileHandle, remaining: Int64, on connection: NWConnection, done: @escaping (NWError?) -> Void) {
        guard remaining > 0 else {
            done(nil)
            return
        }
        let count = Int(min(Int64(Self.fileChunkBytes), remaining))
        guard let chunk = try? handle.read(upToCount: count), !chunk.isEmpty else {
            // The file shrank under us; the Content-Length promise can't be kept.
            done(.posix(.EIO))
            return
        }
        write(chunk, on: connection) { [weak self] error in
            guard error == nil else {
                done(error)
                return
            }
            self?.streamFile(handle, remaining: remaining - Int64(chunk.count), on: connection, done: done)
        }
    }

    private func write(_ data: Data, on connection: NWConnection, completion: @escaping (NWError?) -> Void) {
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + Self.idleTimeout, execute: timeout)
        connection.send(content: data, completion: .contentProcessed { error in
            timeout.cancel()
            completion(error)
        })
    }
}
#endif
