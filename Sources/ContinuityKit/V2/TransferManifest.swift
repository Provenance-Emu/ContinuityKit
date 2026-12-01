import Foundation

/// A system-qualified game identity shared by v2 catalogues, transfers and handoff.
public struct ContinuityV2GameIdentity: Codable, Equatable, Sendable {
    public let system: String
    public let title: String
    public let sizeBytes: UInt64
    public let md5: String?
    public let crc32: String?
    public let serial: String?
    public let gameId: String?
    public let discNumber: UInt?
    public let revision: UInt?

    public init(system: String, title: String, sizeBytes: UInt64, md5: String? = nil,
                crc32: String? = nil, serial: String? = nil, gameId: String? = nil,
                discNumber: UInt? = nil, revision: UInt? = nil) {
        self.system = system
        self.title = title
        self.sizeBytes = sizeBytes
        self.md5 = md5
        self.crc32 = crc32
        self.serial = serial
        self.gameId = gameId
        self.discNumber = discNumber
        self.revision = revision
    }

    func validateDigests() throws {
        for (name, digest, length) in [("md5", md5, 32), ("crc32", crc32, 8)] {
            if let digest, digest.utf8.count != length || !digest.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            }) { throw ContinuityV2TransferManifest.ValidationError.invalidIdentityDigest(name) }
        }
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        system = try fields.decode(String.self, forKey: .system)
        title = try fields.decode(String.self, forKey: .title)
        sizeBytes = try fields.decode(UInt64.self, forKey: .sizeBytes)
        md5 = try fields.decodeIfPresent(String.self, forKey: .md5)
        crc32 = try fields.decodeIfPresent(String.self, forKey: .crc32)
        serial = try fields.decodeIfPresent(String.self, forKey: .serial)
        gameId = try fields.decodeIfPresent(String.self, forKey: .gameId)
        discNumber = try fields.decodeIfPresent(UInt.self, forKey: .discNumber)
        revision = try fields.decodeIfPresent(UInt.self, forKey: .revision)
        try validateDigests()
    }

    public func encode(to encoder: Encoder) throws {
        try validateDigests()
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(system, forKey: .system)
        try fields.encode(title, forKey: .title)
        try fields.encode(sizeBytes, forKey: .sizeBytes)
        try fields.encodeIfPresent(md5, forKey: .md5)
        try fields.encodeIfPresent(crc32, forKey: .crc32)
        try fields.encodeIfPresent(serial, forKey: .serial)
        try fields.encodeIfPresent(gameId, forKey: .gameId)
        try fields.encodeIfPresent(discNumber, forKey: .discNumber)
        try fields.encodeIfPresent(revision, forKey: .revision)
    }

    private enum CodingKeys: String, CodingKey {
        case system, title, sizeBytes, md5, crc32, serial, gameId, discNumber, revision
    }
}

/// The manifest body returned by both the library and session mint routes.
public struct ContinuityV2TransferManifest: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public let path: String
        public let kind: String
        public let sizeBytes: UInt64
        public let sha256: String
        public let required: Bool

        public init(path: String, kind: String, sizeBytes: UInt64, sha256: String, required: Bool) {
            self.path = path
            self.kind = kind
            self.sizeBytes = sizeBytes
            self.sha256 = sha256
            self.required = required
        }
    }

    public enum ValidationError: Error, Equatable {
        case missingPrimaryGame
        case invalidIdentityDigest(String)
        case invalidPath(String)
        case conflictingPath(String)
        case invalidDigest(String)
        case unsupportedRequiredKind(String)
    }

    public let key: String
    public let identity: ContinuityV2GameIdentity
    public let files: [File]

    public init(key: String, identity: ContinuityV2GameIdentity, files: [File]) throws {
        guard let primary = files.first, primary.kind == "game", primary.required else {
            throw ValidationError.missingPrimaryGame
        }
        try identity.validateDigests()
        for file in files {
            let segments = file.path.utf8.split(separator: 47, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard !file.path.isEmpty, !file.path.utf8.contains(92), !file.path.utf8.contains(0),
                  segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw ValidationError.invalidPath(file.path)
            }
            guard file.sha256.utf8.count == 64, file.sha256.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            }) else { throw ValidationError.invalidDigest(file.path) }
        }
        try Self.checkPaths(files, caseSensitive: true)
        self.key = key
        self.identity = identity
        self.files = files
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(key: values.decode(String.self, forKey: .key),
                      identity: values.decode(ContinuityV2GameIdentity.self, forKey: .identity),
                      files: values.decode([File].self, forKey: .files))
    }

    /// Call before staging on a receiver-owned volume. The caller supplies its supported
    /// game, artwork and save formats and the case sensitivity of its destination volume.
    public func filesForTransfer(supportedKinds: Set<String>, caseSensitive: Bool) throws -> [File] {
        var selected: [File] = []
        for file in files {
            if supportedKinds.contains(file.kind) {
                selected.append(file)
            } else if file.required {
                throw ValidationError.unsupportedRequiredKind(file.kind)
            }
        }
        try Self.checkPaths(selected, caseSensitive: caseSensitive)
        return selected
    }

    private static func checkPaths(_ files: [File], caseSensitive: Bool) throws {
        var leaves = Set<String>()
        var directories = Set<String>()
        for file in files {
            let path = caseSensitive ? file.path : file.path.folding(options: .caseInsensitive,
                                                                     locale: Locale(identifier: "en_US_POSIX"))
            guard !directories.contains(path), leaves.insert(path).inserted else {
                throw ValidationError.conflictingPath(file.path)
            }
            var parent = ""
            for component in path.utf8.split(separator: 47).dropLast() {
                if !parent.isEmpty { parent.append("/") }
                parent.append(String(decoding: component, as: UTF8.self))
                guard !leaves.contains(parent) else { throw ValidationError.conflictingPath(file.path) }
                directories.insert(parent)
            }
        }
    }
}
