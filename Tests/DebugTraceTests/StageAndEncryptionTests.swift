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

@Suite struct AttachmentTests {
    @Test func aWrappedReportOpensToTheSameBytes() throws {
        let sealed = Data((0..<5_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let wrapped = try DebugTraceAttachment.wrap(sealed, entryName: "App-trace-1.trace")
        #expect(wrapped.prefix(2) == Data("PK".utf8))
        #expect(DebugTraceAttachment.unwrap(wrapped) == sealed)
        // A compressible payload is deflated by the writer and still opens.
        let plain = Data(repeating: 0x41, count: 10_000)
        #expect(DebugTraceAttachment.unwrap(try DebugTraceAttachment.wrap(plain, entryName: "x.trace")) == plain)
    }

    @Test func onlyAZipOfOnePlainTraceEntryIsAReport() throws {
        var two = ZipWriter()
        try two.add(path: "a.trace", data: Data("one".utf8))
        try two.add(path: "b.trace", data: Data("two".utf8))
        #expect(DebugTraceAttachment.unwrap(two.finish()) == nil)
        var trace = ZipWriter()
        try trace.add(path: "manifest.json", data: Data("{}".utf8))
        #expect(DebugTraceAttachment.unwrap(trace.finish()) == nil)
        for name in ["dir/a.trace", "a.trace.txt", ".trace", "../a.trace"] {
            var zip = ZipWriter()
            try zip.add(path: name, data: Data("x".utf8))
            #expect(DebugTraceAttachment.unwrap(zip.finish()) == nil, "\(name)")
        }
        #expect(throws: DebugError.self) { try DebugTraceAttachment.wrap(Data(), entryName: "dir/a.trace") }
        #expect(DebugTraceAttachment.unwrap(Data("DTRCHPKE not a zip".utf8)) == nil)
        // Larger than a reader allows.
        let big = try DebugTraceAttachment.wrap(Data(count: 2_000), entryName: "a.trace")
        #expect(DebugTraceAttachment.unwrap(big, maxBytes: 1_000) == nil)
        // A changed byte fails the CRC.
        var changed = try DebugTraceAttachment.wrap(Data((0..<200).map { UInt8($0) }), entryName: "a.trace")
        changed[60] ^= 0xff
        #expect(DebugTraceAttachment.unwrap(changed) == nil)
    }

    @Test @MainActor func anArchiveEncryptsToAnAttachmentThatDecrypts() async throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let archive = try await DebugTrace.capture(note: "attach", surface: DebugSurface(includeBuiltins: false),
                                                   options: .report)
        let url = try DebugTrace.encryptedAttachment(archive, to: DebugTraceRecipient(publicKey: key.publicKey))
        #expect(url.lastPathComponent.hasSuffix(".trace.zip"))
        let inner = try #require(DebugTraceAttachment.unwrap(try Data(contentsOf: url)))
        #expect(try DebugTraceEncryption.decrypt(inner, with: key) == (try Data(contentsOf: archive.url)))
    }
}

@MainActor
@Suite struct ReleaseAttachmentTests {
    @Test func aReleaseTraceCarriesOnlyReleaseSafeAttachmentsAndNamesTheRest() async throws {
        let surface = DebugSurface(includeBuiltins: false)
        surface.registerAttachment("people") { Data("Ada Lovelace".utf8) }
        surface.registerAttachment("counts", releaseSafe: true) { Data("3".utf8) }
        let report = try await DebugTrace.stage(surface: surface, options: .report)
        #expect(report.file("attachments/counts") != nil)
        #expect(report.file("attachments/people") == nil)
        let snapshot = try JSONValue.parse(try #require(report.file("snapshot.json")).data)
        #expect(snapshot["attachmentsWithheldInRelease"] == ["people"])
        // A development trace carries both, and withholds nothing.
        let development = try await DebugTrace.stage(surface: surface, options: .init(privacy: .development))
        if DebugTrace.privacy == .development {
            #expect(development.file("attachments/people") != nil)
            let json = try JSONValue.parse(try #require(development.file("snapshot.json")).data)
            #expect(json["attachmentsWithheldInRelease"] == nil)
        }
    }
}
