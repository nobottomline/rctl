import CryptoKit
import Foundation

public enum ControllerSigningKey: Sendable {
    case software(P256.Signing.PrivateKey)
    case secureEnclave(SecureEnclave.P256.Signing.PrivateKey)

    public static func generate(preferSecureEnclave: Bool = true) throws -> Self {
        if preferSecureEnclave, SecureEnclave.isAvailable {
            return .secureEnclave(try SecureEnclave.P256.Signing.PrivateKey())
        }
        return .software(P256.Signing.PrivateKey())
    }

    public init(softwareRawRepresentation: Data) throws {
        self = .software(try P256.Signing.PrivateKey(rawRepresentation: softwareRawRepresentation))
    }

    // RFC 5480 SubjectPublicKeyInfo for id-ecPublicKey + prime256v1,
    // followed by the uncompressed SEC1 point used by CryptoKit.
    private static let spkiPrefix: [UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
        0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ]

    public var publicKeySPKIDER: Data {
        let point = publicKeyX963Representation
        var data = Data()
        data.reserveCapacity(Self.spkiPrefix.count + point.count)
        data.append(contentsOf: Self.spkiPrefix)
        data.append(point)
        return data
    }

    public var publicKeyFingerprint: String {
        var hasher = SHA256()
        hasher.update(data: Self.spkiPrefix)
        hasher.update(data: publicKeyX963Representation)
        return Base64URL.encode(hasher.finalize())
    }

    public func signature(for message: Data) throws -> Data {
        try signature(for: SHA256.hash(data: message))
    }

    func signature(for digest: SHA256.Digest) throws -> Data {
        switch self {
        case let .software(key):
            return try key.signature(for: digest).derRepresentation
        case let .secureEnclave(key):
            return try key.signature(for: digest).derRepresentation
        }
    }

    var persistedRepresentation: Data {
        switch self {
        case let .software(key):
            let raw = key.rawRepresentation
            var data = Data()
            data.reserveCapacity(1 + raw.count)
            data.append(0)
            data.append(raw)
            return data
        case let .secureEnclave(key):
            let raw = key.dataRepresentation
            var data = Data()
            data.reserveCapacity(1 + raw.count)
            data.append(1)
            data.append(raw)
            return data
        }
    }

    init(persistedRepresentation: Data) throws {
        guard let kind = persistedRepresentation.first, persistedRepresentation.count > 1 else {
            throw ControllerClientError.keyUnavailable
        }
        let value = persistedRepresentation.dropFirst()
        switch kind {
        case 0:
            self = .software(try P256.Signing.PrivateKey(rawRepresentation: value))
        case 1:
            self = .secureEnclave(try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: value))
        default:
            throw ControllerClientError.keyUnavailable
        }
    }

    private var publicKeyX963Representation: Data {
        switch self {
        case let .software(key): return key.publicKey.x963Representation
        case let .secureEnclave(key): return key.publicKey.x963Representation
        }
    }
}
