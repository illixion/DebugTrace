import Foundation

/// The file a person attaches to a public issue: an encrypted trace (`.trace`) inside a zip.
///
/// GitHub takes only some file types on an issue, `.zip` among them and `.trace` not, so the
/// encrypted file travels wrapped: `<name>.trace.zip`, a standard zip holding exactly one
/// entry, `<name>.trace`, whose bytes are the encrypted file unchanged. The zip adds nothing
/// to its secrecy; it only gets the file through the upload form.
///
/// A reader treats a zip whose only entry has a name ending `.trace` (no directory part) as a
/// wrapped report. Anything else, a trace zip with its `manifest.json` included, is not one.
public enum DebugTraceAttachment {
    /// The wrapper's suffix: `<name>.trace.zip`.
    public static let fileSuffix = ".\(DebugTraceEncryption.fileExtension).zip"

    /// The largest wrapped file a reader opens.
    public static let maxBytes = 256 << 20

    /// `sealed` (a `.trace` file's bytes) in a zip, as one entry named `entryName`.
    public static func wrap(_ sealed: Data, entryName: String, modified: Date = Date()) throws -> Data {
        guard isEntryName(entryName) else {
            throw DebugError(.invalidArgument, "a wrapped report's entry must be a plain name ending .trace",
                             hint: "pass the encrypted file's own name, such as App-trace-20261113-101500-1a2b3c4d.trace")
        }
        var zip = ZipWriter()
        try zip.add(path: entryName, data: sealed, modified: modified)
        return zip.finish()
    }

    /// The `.trace` file inside a wrapper, or nil when `data` is not one: not a zip, more than
    /// one entry, an entry that is not a plain `.trace` name, or larger than `maxBytes`.
    public static func unwrap(_ data: Data, maxBytes: Int = DebugTraceAttachment.maxBytes) -> Data? {
        guard let entry = SingleEntryZip(data), isEntryName(entry.name),
              entry.uncompressedSize <= maxBytes, entry.compressedSize <= maxBytes else { return nil }
        return entry.contents()
    }

    static func isEntryName(_ name: String) -> Bool {
        name.hasSuffix(".\(DebugTraceEncryption.fileExtension)") && name.count > DebugTraceEncryption.fileExtension.count + 1
            && !name.contains("/") && !name.contains("\\") && !name.hasPrefix(".")
    }
}

extension DebugTrace {
    /// Encrypts a sealed trace to `recipient` and writes it beside the zip as
    /// `<name>.trace.zip` (`DebugTraceAttachment`): the file a person attaches to a public issue.
    @available(iOS 17, tvOS 17, macOS 14, visionOS 1, watchOS 10, *)
    public static func encryptedAttachment(_ archive: DebugTraceArchive, to recipient: DebugTraceRecipient) throws -> URL {
        let sealed = try DebugTraceEncryption.encrypt(try Data(contentsOf: archive.url), to: recipient)
        let base = archive.url.deletingPathExtension().lastPathComponent
        let wrapped = try DebugTraceAttachment.wrap(sealed, entryName: "\(base).\(DebugTraceEncryption.fileExtension)")
        let url = archive.url.deletingLastPathComponent().appendingPathComponent(base + DebugTraceAttachment.fileSuffix)
        try wrapped.write(to: url, options: .atomic)
        return url
    }
}

/// Reads a zip that holds exactly one entry, from its central directory. Only what a
/// wrapper needs: stored or DEFLATE, no zip64, no encryption.
struct SingleEntryZip {
    let name: String
    let method: UInt16
    let compressedSize: Int
    let uncompressedSize: Int
    let crc: UInt32
    private let payload: Data

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int? { at + 2 <= bytes.count ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : nil }
        func u32(_ at: Int) -> Int? {
            guard at + 4 <= bytes.count else { return nil }
            return Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        guard bytes.count >= 22, bytes[0] == 0x50, bytes[1] == 0x4b else { return nil }
        // The end record is the last 22 bytes plus a comment of up to 64 KB.
        var end: Int?
        var at = bytes.count - 22
        while at >= max(0, bytes.count - 22 - 0xffff) {
            if u32(at) == 0x0605_4b50 { end = at; break }
            at -= 1
        }
        guard let end, u16(end + 8) == 1, u16(end + 10) == 1,
              let directory = u32(end + 16), u32(directory) == 0x0201_4b50,
              let flags = u16(directory + 8), flags & 0x1 == 0,
              let method = u16(directory + 10), method == 0 || method == 8,
              let crc = u32(directory + 16), let compressed = u32(directory + 20), let uncompressed = u32(directory + 24),
              let nameLength = u16(directory + 28), let local = u32(directory + 42),
              directory + 46 + nameLength <= bytes.count,
              u32(local) == 0x0403_4b50, let localName = u16(local + 26), let localExtra = u16(local + 28) else { return nil }
        let start = local + 30 + localName + localExtra
        guard start + compressed <= directory else { return nil }
        guard let name = String(bytes: bytes[(directory + 46)..<(directory + 46 + nameLength)], encoding: .utf8) else { return nil }
        self.name = name
        self.method = UInt16(method)
        self.crc = UInt32(crc)
        compressedSize = compressed
        uncompressedSize = uncompressed
        payload = Data(bytes[start..<(start + compressed)])
    }

    /// The entry's bytes, checked against its size and CRC.
    func contents() -> Data? {
        let data: Data
        switch method {
        case 0: data = payload
        case 8:
            guard let inflated = try? (payload as NSData).decompressed(using: .zlib) as Data else { return nil }
            data = inflated
        default: return nil
        }
        guard data.count == uncompressedSize, CRC32.checksum(data) == crc else { return nil }
        return data
    }
}
