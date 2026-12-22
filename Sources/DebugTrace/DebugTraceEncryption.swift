import CryptoKit
import Foundation

/// Whose public key a trace is encrypted to: the maintainer's, built into a
/// public app, so a person can attach the `.trace` file to a public issue and
/// only the maintainer can open it.
public struct DebugTraceRecipient: Sendable {
    public let publicKey: Curve25519.KeyAgreement.PublicKey

    public init(publicKey: Curve25519.KeyAgreement.PublicKey) {
        self.publicKey = publicKey
    }

    /// The base64 of the raw 32-byte X25519 public key, as
    /// `debugtrace-decrypt keygen` prints it.
    public init(publicKey base64: String) throws {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw DebugError(.invalidArgument, "the recipient key is not base64",
                             hint: "use the key `debugtrace-decrypt keygen` printed")
        }
        do {
            self.publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        } catch {
            throw DebugError(.invalidArgument, "the recipient key is not a 32-byte X25519 public key",
                             hint: "use the key `debugtrace-decrypt keygen` printed")
        }
    }

    /// Names the key inside the file, so the maintainer's tool can say which
    /// key a file needs rather than failing to open it.
    public var keyId: String { DebugTraceEncryption.keyId(for: publicKey) }
}

/// The encrypted trace file (`.trace`): a sealed zip, HPKE (RFC 9180) in
/// base mode with DHKEM(X25519, HKDF-SHA256), HKDF-SHA256 and
/// ChaCha20-Poly1305.
///
/// ```
/// "DTRCHPKE"          8 bytes, magic
/// 0x01                format version
/// n, keyId            1 byte, then n bytes UTF-8: the recipient key's id
/// m, encapsulated     2 bytes big-endian, then m bytes: HPKE's encapsulated key
/// ciphertext          the rest: the zip, sealed; everything above is its AAD
/// ```
///
/// The HPKE `info` is `debugtrace/hpke/1`. The zip inside is an ordinary
/// trace, signed or not, so once opened it goes through the store like any other.
public enum DebugTraceEncryption {
    public static let fileExtension = "trace"
    static let magic = Data("DTRCHPKE".utf8)
    static let version: UInt8 = 1
    static let info = Data("debugtrace/hpke/1".utf8)
    @available(iOS 17, tvOS 17, macOS 14, visionOS 1, watchOS 10, *)
    static var ciphersuite: HPKE.Ciphersuite { .Curve25519_SHA256_ChachaPoly }

    /// First 8 bytes of SHA-256 over the raw public key, in hex.
    public static func keyId(for publicKey: Curve25519.KeyAgreement.PublicKey) -> String {
        SHA256.hash(data: publicKey.rawRepresentation).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Needs CryptoKit's HPKE, so iOS 17. Below it there is no encrypted trace,
    /// never a weaker one.
    @available(iOS 17, tvOS 17, macOS 14, visionOS 1, watchOS 10, *)
    public static func encrypt(_ plaintext: Data, to recipient: DebugTraceRecipient) throws -> Data {
        var sender = try HPKE.Sender(recipientKey: recipient.publicKey, ciphersuite: ciphersuite, info: info)
        let keyId = Data(recipient.keyId.utf8)
        let encapsulated = sender.encapsulatedKey
        var header = magic
        header.append(version)
        header.append(UInt8(keyId.count))
        header.append(keyId)
        header.append(UInt8(encapsulated.count >> 8))
        header.append(UInt8(encapsulated.count & 0xff))
        header.append(encapsulated)
        let ciphertext = try sender.seal(plaintext, authenticating: header)
        return header + ciphertext
    }

    /// The parts of an encrypted file, without opening it.
    public struct Envelope: Sendable {
        public let keyId: String
        let encapsulatedKey: Data
        let header: Data
        let ciphertext: Data
    }

    public static func envelope(_ data: Data) throws -> Envelope {
        let bytes = [UInt8](data)
        func fail(_ what: String) -> DebugError {
            DebugError(.invalidArgument, "not an encrypted debug trace: \(what)",
                       hint: "a .trace file starts with DTRCHPKE; a .zip trace is not encrypted")
        }
        guard bytes.count > magic.count + 2, Data(bytes[0..<magic.count]) == magic else { throw fail("no magic") }
        var offset = magic.count
        guard bytes[offset] == version else {
            throw DebugError(.invalidArgument, "encrypted trace format \(bytes[offset]) is newer than this reader",
                             hint: "update DebugTrace")
        }
        offset += 1
        let idLength = Int(bytes[offset]); offset += 1
        guard bytes.count >= offset + idLength + 2 else { throw fail("truncated key id") }
        let keyId = String(decoding: bytes[offset..<offset + idLength], as: UTF8.self); offset += idLength
        let encLength = Int(bytes[offset]) << 8 | Int(bytes[offset + 1]); offset += 2
        guard bytes.count > offset + encLength else { throw fail("truncated key") }
        let encapsulated = Data(bytes[offset..<offset + encLength]); offset += encLength
        return Envelope(keyId: keyId, encapsulatedKey: encapsulated,
                        header: Data(bytes[0..<offset]), ciphertext: Data(bytes[offset...]))
    }

    @available(iOS 17, tvOS 17, macOS 14, visionOS 1, watchOS 10, *)
    public static func decrypt(_ data: Data, with privateKey: Curve25519.KeyAgreement.PrivateKey) throws -> Data {
        let envelope = try envelope(data)
        let ours = keyId(for: privateKey.publicKey)
        guard envelope.keyId == ours else {
            throw DebugError(.invalidArgument, "this trace is encrypted to key \(envelope.keyId), not \(ours)",
                             hint: "open it with the private key whose id is \(envelope.keyId)")
        }
        var recipient = try HPKE.Recipient(privateKey: privateKey, ciphersuite: ciphersuite, info: info,
                                           encapsulatedKey: envelope.encapsulatedKey)
        do {
            return try recipient.open(envelope.ciphertext, authenticating: envelope.header)
        } catch {
            throw DebugError(.invalidArgument, "the trace did not decrypt: it was changed or cut short",
                             hint: "ask for the original file again")
        }
    }
}

extension DebugTrace {
    @available(iOS 17, tvOS 17, macOS 14, visionOS 1, watchOS 10, *)
    /// Encrypts a sealed trace to `recipient` and writes it beside the zip as
    /// `<name>.trace`, the file a person attaches to a public issue.
    public static func encrypt(_ archive: DebugTraceArchive, to recipient: DebugTraceRecipient) throws -> URL {
        let sealed = try DebugTraceEncryption.encrypt(try Data(contentsOf: archive.url), to: recipient)
        let url = archive.url.deletingPathExtension().appendingPathExtension(DebugTraceEncryption.fileExtension)
        try sealed.write(to: url, options: .atomic)
        return url
    }
}
