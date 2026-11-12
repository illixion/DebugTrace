import DebugTrace
import Foundation
import Observation

/// A trace being put together in a sheet: gathered once when the sheet opens,
/// then narrowed by the person (categories unticked, files removed, a note
/// typed) until they send it.
///
/// Every category is gathered up front, also those that start unticked, so
/// ticking one shows its files at once and nothing the person has already read
/// changes under them. What is unticked or removed is simply not in `stage`,
/// which is the only thing `seal()` writes: gathering reads files that are on
/// the device anyway, and nothing leaves it before the person sends the trace.
@MainActor
@Observable
final class DebugTraceDraft {
    enum Phase: Equatable {
        case capturing
        case ready
        case failed(String)
    }

    private(set) var phase: Phase = .capturing
    /// What would be sealed right now. Nil until the first capture finishes.
    private(set) var stage: DebugTraceStage?
    /// The sealed archive of `stage`, until anything about it changes.
    private(set) var sealed: DebugTraceArchive?
    private(set) var included: Set<DebugTraceCategory>
    /// Files the person took out one by one, in that order.
    private(set) var removedPaths: [String] = []
    /// The reporter's note, as typed. `stage` carries it from the next keystroke.
    private(set) var note = ""

    let surface: DebugSurface
    @ObservationIgnored private let options: DebugTraceCaptureOptions
    @ObservationIgnored private var gathered: DebugTraceStage?

    init(surface: DebugSurface, options: DebugTraceCaptureOptions) {
        self.surface = surface
        self.options = options
        self.included = options.categories
    }

    var hasNote: Bool { !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Gathers the files. Called once, when the sheet opens.
    func capture() async {
        phase = .capturing
        var everything = options
        everything.categories = Set(DebugTraceCategory.allCases)
        do {
            gathered = try await DebugTrace.stage(note: nil, surface: surface, options: everything)
            rebuild()
            phase = .ready
        } catch {
            phase = .failed("Couldn't collect the logs: \(error.localizedDescription)")
        }
    }

    // MARK: Narrowing

    func files(in category: DebugTraceCategory) -> [DebugTraceStagedFile] {
        gathered?.files.filter { $0.category == category } ?? []
    }

    func setIncluded(_ category: DebugTraceCategory, _ on: Bool) {
        if on { included.insert(category) } else { included.remove(category) }
        rebuild()
    }

    func setNote(_ text: String) {
        guard text != note else { return }
        note = text
        rebuild()
    }

    func remove(_ path: String) {
        guard !removedPaths.contains(path) else { return }
        if path == "note.txt" {
            // The note is the text field's: taking the file out clears it.
            setNote("")
            return
        }
        removedPaths.append(path)
        rebuild()
    }

    func restoreRemoved() {
        removedPaths = []
        rebuild()
    }

    /// The gathered files, minus what is unticked or removed, with the note as typed.
    private func rebuild() {
        sealed = nil
        guard var next = gathered else { return }
        for category in DebugTraceCategory.allCases where !included.contains(category) {
            next.remove(category: category)
        }
        for path in removedPaths { next.remove(path) }
        next.setNote(note)
        stage = next
    }

    // MARK: Sealing

    /// Writes the manifest over exactly what `stage` holds, signs it when the
    /// build has a credential, and zips it. Sealing again without a change
    /// returns the same archive.
    @discardableResult
    func seal() throws -> DebugTraceArchive {
        if let sealed { return sealed }
        guard let stage else {
            throw DebugError.unavailable("the trace is still being collected", hint: "wait for the file list to appear")
        }
        let archive = try DebugTrace.seal(stage)
        sealed = archive
        return archive
    }
}

/// Files written out of a staged trace so Quick Look can open them. Kept apart
/// from the sealed archives, and removed when the sheet closes.
enum DebugTracePreviewFiles {
    private static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("DebugTrace-Preview", isDirectory: true)
    }

    /// Writes `file` under its own name, in a folder of its own so two files
    /// with one name in different folders don't collide.
    static func write(_ file: DebugTraceStagedFile) -> URL? {
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(file.name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try file.data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

func debugTraceSize(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}
