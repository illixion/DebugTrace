import CryptoKit
import Foundation
import Testing
@testable import DebugTrace

@MainActor
@Suite(.serialized) struct DebugTraceStageTests {
    func surface() -> DebugSurface {
        let surface = DebugSurface(includeBuiltins: false)
        surface.register(.query("account", "who is signed in") { _ in ["appleId": "someone@example.com"] as JSONValue })
        surface.register(.query("counts", "how many", releaseSafe: true) { _ in ["apps": 3] as JSONValue })
        surface.registerAttachment("extra.bin") { Data([1, 2, 3]) }
        return surface
    }

    @Test func categoriesDecideWhatIsGathered() async throws {
        let stage = try await DebugTrace.stage(
            note: "it broke", surface: surface(),
            options: .init(categories: [.logs]), diagnostics: [])
        let paths = Set(stage.files.map(\.path))
        #expect(paths.isSuperset(of: ["README.md", "info.json", "logs.txt", "note.txt"]))
        #expect(!paths.contains("snapshot.json"))
        #expect(!paths.contains("attachments/extra.bin"))
        #expect(!paths.contains { $0.hasPrefix("breadcrumbs") })
        #expect(stage.files.allSatisfy { !$0.summary.isEmpty })
        #expect(stage.file("logs.txt")?.category == .logs)
        #expect(stage.file("note.txt")?.category == nil)
    }

    @Test func reportOptionsCaptureAsARelease() async throws {
        let stage = try await DebugTrace.stage(surface: surface(), options: .report, diagnostics: [])
        #expect(stage.privacy == .release)
        #expect(!stage.categories.contains(.crashReports))
        #expect(stage.file("system-log.txt") == nil)
        let snapshot = try JSONValue.parse(try #require(stage.file("snapshot.json")).data)
        #expect(snapshot["providers"]?["counts"] != nil)
        #expect(snapshot["providers"]?["account"] == nil, "a release trace keeps only release-safe endpoints")
        let info = try JSONValue.parse(try #require(stage.file("info.json")).data)
        #expect(info["trace"]?["privacy"] == "release")
    }

    @Test func developmentOverrideCannotLoosenARelease() {
        let options = DebugTraceCaptureOptions(privacy: .development)
        #expect(options.effectivePrivacy(.release) == .release)
        #expect(options.effectivePrivacy(.development) == .development)
        #expect(DebugTraceCaptureOptions.report.effectivePrivacy(.development) == .release)
    }

    @Test func removedFilesAreLeftOutOfTheManifestAndZip() async throws {
        var stage = try await DebugTrace.stage(note: "n", surface: surface(), diagnostics: [])
        let first = stage.remove("attachments/extra.bin")
        let second = stage.remove("attachments/extra.bin")
        #expect(first)
        #expect(!second)
        stage.remove(category: .logs)
        #expect(stage.removed.first == "attachments/extra.bin")
        let archive = try DebugTrace.seal(stage)
        #expect(archive.id == stage.id)
        #expect(DebugTrace.archive(id: archive.id)?.url == archive.url)
        let names = try run("/usr/bin/unzip", ["-Z1", archive.url.path]).text.split(separator: "\n").map(String.init)
        #expect(!names.contains("attachments/extra.bin"))
        #expect(!names.contains("logs.txt"))
        #expect(names.contains("snapshot.json"))
        #expect(Set(archive.manifest.files.map(\.path)) == Set(names).subtracting(["manifest.json", "manifest.sig"]))
    }

    @Test func removingTheNoteDropsItFromTheManifest() async throws {
        var stage = try await DebugTrace.stage(note: "my secret plan", surface: surface(),
                                               options: .init(categories: []), diagnostics: [])
        stage.remove("note.txt")
        let archive = try DebugTrace.seal(stage)
        #expect(archive.manifest.note == nil)
    }
}

@MainActor
@Suite(.serialized) struct DebugTraceEncryptionTests {
    @Test func roundTrips() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let recipient = try DebugTraceRecipient(publicKey: key.publicKey.rawRepresentation.base64EncodedString())
        let plaintext = Data((0..<10_000).map { UInt8($0 & 0xff) })
        let sealed = try DebugTraceEncryption.encrypt(plaintext, to: recipient)
        #expect(sealed.prefix(8) == Data("DTRCHPKE".utf8))
        #expect(try DebugTraceEncryption.envelope(sealed).keyId == recipient.keyId)
        #expect(try DebugTraceEncryption.decrypt(sealed, with: key) == plaintext)
        // Fresh ephemeral key each time.
        #expect(try DebugTraceEncryption.encrypt(plaintext, to: recipient) != sealed)
    }

    @Test func wrongKeyNamesTheRightOne() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let sealed = try DebugTraceEncryption.encrypt(Data("x".utf8), to: .init(publicKey: key.publicKey))
        let error = #expect(throws: DebugError.self) {
            try DebugTraceEncryption.decrypt(sealed, with: Curve25519.KeyAgreement.PrivateKey())
        }
        #expect(error?.message.contains(DebugTraceEncryption.keyId(for: key.publicKey)) == true)
    }

    @Test func tamperingIsDetected() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        var sealed = try DebugTraceEncryption.encrypt(Data(repeating: 7, count: 100), to: .init(publicKey: key.publicKey))
        sealed[sealed.count - 20] ^= 0x01
        #expect(throws: DebugError.self) { try DebugTraceEncryption.decrypt(sealed, with: key) }
        // The header is authenticated too.
        var header = try DebugTraceEncryption.encrypt(Data(repeating: 7, count: 100), to: .init(publicKey: key.publicKey))
        header[8] = 2
        #expect(throws: DebugError.self) { try DebugTraceEncryption.decrypt(header, with: key) }
        #expect(throws: DebugError.self) { try DebugTraceEncryption.envelope(Data("PK\u{3}\u{4}not a trace".utf8)) }
    }

    @Test func encryptsASealedArchive() async throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let archive = try await DebugTrace.capture(surface: DebugSurface(includeBuiltins: false), options: .report)
        let url = try DebugTrace.encrypt(archive, to: .init(publicKey: key.publicKey))
        #expect(url.pathExtension == "trace")
        let opened = try DebugTraceEncryption.decrypt(try Data(contentsOf: url), with: key)
        #expect(opened == (try Data(contentsOf: archive.url)))
    }
}
