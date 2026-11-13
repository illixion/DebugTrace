import CryptoKit
import DebugTrace
import Foundation

let usage = """
usage: debugtrace-decrypt <file.trace.zip | file.trace>... [-o <out.zip>]
       debugtrace-decrypt keygen
       debugtrace-decrypt keys
       debugtrace-decrypt encrypt [--wrap] <file.zip> <public key>

Opens encrypted debug traces (what a public app's Report a Problem makes) with
the matching private key, writing the opened trace beside each file as
<name>.zip. A report attached to an issue is <name>.trace.zip, a zip holding
the encrypted <name>.trace, because GitHub takes no .trace file; either form
opens.

  keygen   make a new key pair: the private key is stored under the key
           directory, the public key is printed for the app to embed
           (DebugTraceRecipient(publicKey:))
  keys     list the stored keys and their public halves
  encrypt  seal a zip to a public key, as the app does (for testing);
           --wrap writes <name>.trace.zip, the attachable form

Keys live in $DEBUGTRACE_REPORT_KEYS, else ~/.local/state/debugtrace/report-keys,
one <key id>.key file each (base64 of the raw X25519 private key, mode 600).
A file names the key it needs, so any number of keys can be kept.
"""

struct Failure: Error, CustomStringConvertible {
    let description: String
}

let keyDirectory: URL = {
    if let path = ProcessInfo.processInfo.environment["DEBUGTRACE_REPORT_KEYS"], !path.isEmpty {
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    let state = ProcessInfo.processInfo.environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
    return URL(fileURLWithPath: state, isDirectory: true).appendingPathComponent("debugtrace/report-keys", isDirectory: true)
}()

func loadKey(_ url: URL) throws -> Curve25519.KeyAgreement.PrivateKey {
    let text = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let raw = Data(base64Encoded: text) else { throw Failure(description: "\(url.path) is not base64") }
    return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
}

func storedKeys() throws -> [(id: String, key: Curve25519.KeyAgreement.PrivateKey)] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: keyDirectory.path)) ?? []
    return try names.filter { $0.hasSuffix(".key") }.sorted().map { name in
        let key = try loadKey(keyDirectory.appendingPathComponent(name))
        return (DebugTraceEncryption.keyId(for: key.publicKey), key)
    }
}

func keygen() throws {
    let key = Curve25519.KeyAgreement.PrivateKey()
    let id = DebugTraceEncryption.keyId(for: key.publicKey)
    try FileManager.default.createDirectory(at: keyDirectory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let url = keyDirectory.appendingPathComponent("\(id).key")
    // Created with mode 600 before the key is written, so it is never readable by others.
    guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        throw Failure(description: "could not create \(url.path)")
    }
    let handle = try FileHandle(forWritingTo: url)
    try handle.write(contentsOf: Data((key.rawRepresentation.base64EncodedString() + "\n").utf8))
    try handle.close()
    print("key id      \(id)")
    print("public key  \(key.publicKey.rawRepresentation.base64EncodedString())")
    print("private key \(url.path)  (back it up: traces encrypted to this key open with nothing else)")
}

func listKeys() throws {
    let keys = try storedKeys()
    if keys.isEmpty {
        print("no keys in \(keyDirectory.path); make one with `debugtrace-decrypt keygen`")
    }
    for (id, key) in keys {
        print("\(id)  \(key.publicKey.rawRepresentation.base64EncodedString())")
    }
}

/// `X.trace.zip` and `X.trace` both open to `X.zip`, which is never the input's own name.
func openedName(_ input: URL) -> URL {
    var base = input.lastPathComponent
    for suffix in [DebugTraceAttachment.fileSuffix, ".\(DebugTraceEncryption.fileExtension)", ".zip"] where base.hasSuffix(suffix) {
        base = String(base.dropLast(suffix.count))
        break
    }
    let name = base.isEmpty ? "trace" : base
    let candidate = input.deletingLastPathComponent().appendingPathComponent("\(name).zip")
    return candidate.standardizedFileURL == input.standardizedFileURL
        ? input.deletingLastPathComponent().appendingPathComponent("\(name)-opened.zip") : candidate
}

func decrypt(_ paths: [String], output: String?) throws {
    if output != nil && paths.count != 1 {
        throw Failure(description: "-o takes one input file")
    }
    let keys = try storedKeys()
    for path in paths {
        let input = URL(fileURLWithPath: path)
        let raw = try Data(contentsOf: input)
        // An attached report is wrapped in a zip; a bare .trace is the file itself.
        let data = DebugTraceAttachment.unwrap(raw) ?? raw
        let envelope = try DebugTraceEncryption.envelope(data)
        guard let key = keys.first(where: { $0.id == envelope.keyId })?.key else {
            throw Failure(description: "\(path): encrypted to key \(envelope.keyId), which is not in \(keyDirectory.path)")
        }
        let zip = try DebugTraceEncryption.decrypt(data, with: key)
        let out = output.map { URL(fileURLWithPath: $0) } ?? openedName(input)
        if FileManager.default.fileExists(atPath: out.path) {
            throw Failure(description: "\(out.path) exists; pass -o to choose another name")
        }
        try zip.write(to: out, options: .withoutOverwriting)
        print(out.path)
    }
}

do {
    var arguments = Array(CommandLine.arguments.dropFirst())
    var output: String?
    if let index = arguments.firstIndex(of: "-o") {
        guard index + 1 < arguments.count else { throw Failure(description: "-o needs a file name") }
        output = arguments[index + 1]
        arguments.removeSubrange(index...index + 1)
    }
    switch arguments.first {
    case nil, "-h", "--help", "help":
        print(usage)
    case "keygen":
        try keygen()
    case "keys":
        try listKeys()
    case "encrypt":
        let wrap = arguments.contains("--wrap")
        arguments.removeAll { $0 == "--wrap" }
        guard arguments.count == 3 else { throw Failure(description: "encrypt takes [--wrap] <file.zip> <public key>") }
        let input = URL(fileURLWithPath: arguments[1])
        let sealed = try DebugTraceEncryption.encrypt(try Data(contentsOf: input),
                                                      to: try DebugTraceRecipient(publicKey: arguments[2]))
        let base = input.deletingPathExtension().lastPathComponent
        let suffix = wrap ? DebugTraceAttachment.fileSuffix : ".\(DebugTraceEncryption.fileExtension)"
        let out = output.map { URL(fileURLWithPath: $0) }
            ?? input.deletingLastPathComponent().appendingPathComponent(base + suffix)
        let bytes = wrap ? try DebugTraceAttachment.wrap(sealed, entryName: "\(base).\(DebugTraceEncryption.fileExtension)") : sealed
        try bytes.write(to: out, options: .withoutOverwriting)
        print(out.path)
    default:
        try decrypt(arguments, output: output)
    }
} catch let error as DebugError {
    FileHandle.standardError.write(Data("debugtrace-decrypt: \(error.message)\(error.hint.map { " (\($0))" } ?? "")\n".utf8))
    exit(1)
} catch {
    FileHandle.standardError.write(Data("debugtrace-decrypt: \(error)\n".utf8))
    exit(1)
}
