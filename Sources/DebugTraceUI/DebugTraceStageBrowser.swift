import DebugTrace
import SwiftUI
#if !os(tvOS)
import QuickLook
#endif

/// The files of a staged trace, for the person to read before it is sealed:
/// one folder per screen, each file with its size and a line saying what it
/// is, tap to open, swipe or long-press to take a file out.
///
/// It is a run of rows, so it goes inside a `Form` or `List` section in a
/// `NavigationStack`:
///
/// ```swift
/// Section("Contents") { DebugTraceStageBrowser(stage: $stage) }
/// ```
///
/// Text files open whole, in a searchable line list; crash reports as a
/// summary with the raw JSON behind it; anything else in Quick Look (tvOS has
/// none and says so). Removing a file calls `DebugTraceStage.remove`, so the
/// manifest written at seal time lists only what is left.
public struct DebugTraceStageBrowser: View {
    @Binding private var stage: DebugTraceStage
    private let folder: String
    private let remove: (String) -> Void

    /// - Parameter folder: `""` for the top level, or a folder path ending in
    ///   a slash, as `DebugTraceStage.entries(in:)` takes it.
    public init(stage: Binding<DebugTraceStage>, folder: String = "") {
        self._stage = stage
        self.folder = folder
        self.remove = { path in stage.wrappedValue.remove(path) }
    }

    /// For a sheet that keeps the removed paths itself, to put them back later.
    init(stage: Binding<DebugTraceStage>, folder: String = "", remove: @escaping (String) -> Void) {
        self._stage = stage
        self.folder = folder
        self.remove = remove
    }

    public var body: some View {
        let entries = stage.entries(in: folder)
        if entries.isEmpty {
            Text("Nothing is left in here.")
                .foregroundStyle(.secondary)
        }
        ForEach(entries) { entry in
            switch entry {
            case .file(let file):
                DebugTraceFileRow(file: file, remove: remove)
            case .folder(let name, let path, let fileCount, let bytes):
                NavigationLink {
                    DebugTraceFolderView(stage: $stage, folder: path, title: name, remove: remove)
                } label: {
                    DebugTraceRowLabel(
                        title: name, symbol: "folder",
                        detail: "\(fileCount) \(fileCount == 1 ? "file" : "files")", size: bytes)
                }
                .contextMenu {
                    Button(role: .destructive) {
                        for file in stage.files where file.path.hasPrefix(path) { remove(file.path) }
                    } label: {
                        Label("Remove Folder", systemImage: "minus.circle")
                    }
                }
            }
        }
    }
}

/// One folder of a staged trace, on a screen of its own.
struct DebugTraceFolderView: View {
    @Binding var stage: DebugTraceStage
    let folder: String
    let title: String
    let remove: (String) -> Void

    var body: some View {
        List {
            Section {
                DebugTraceStageBrowser(stage: $stage, folder: folder, remove: remove)
            } footer: {
                Text(DebugTraceRowLabel.removeHint)
            }
        }
        .navigationTitle(title)
    }
}

struct DebugTraceRowLabel: View {
    let title: String
    let symbol: String
    let detail: String
    let size: Int

    #if os(tvOS)
    static let removeHint = "Select a file to read it. Hold one down to take it out."
    #elseif os(macOS)
    static let removeHint = "Click a file to read it. Right-click one to take it out."
    #else
    static let removeHint = "Tap a file to read it. Swipe one, or touch and hold it, to take it out."
    #endif

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    // Said outright: inside a button the title would take the tint.
                    Text(title)
                        .foregroundStyle(.primary)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: symbol)
            }
            Spacer(minLength: 12)
            Text(debugTraceSize(size))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

/// One file's row: opens the file, and offers to take it out.
struct DebugTraceFileRow: View {
    let file: DebugTraceStagedFile
    let remove: (String) -> Void
    #if !os(tvOS)
    @State private var quickLook: URL?
    #endif

    var body: some View {
        row
            #if !os(tvOS)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) { remove(file.path) } label: {
                    Label("Remove", systemImage: "minus.circle")
                }
            }
            #endif
            .contextMenu {
                Button(role: .destructive) { remove(file.path) } label: {
                    Label("Remove", systemImage: "minus.circle")
                }
            }
    }

    @ViewBuilder
    private var row: some View {
        if file.isText {
            NavigationLink {
                DebugTraceFileView(file: file, remove: remove)
            } label: {
                label
            }
        } else {
            #if os(tvOS)
            // No Quick Look on tvOS: the screen behind this says what the file is.
            NavigationLink {
                DebugTraceFileView(file: file, remove: remove)
            } label: {
                label
            }
            #else
            Button {
                quickLook = DebugTracePreviewFiles.write(file)
            } label: {
                label
            }
            .quickLookPreview($quickLook)
            #endif
        }
    }

    private var label: some View {
        DebugTraceRowLabel(title: file.name, symbol: Self.symbol(file), detail: file.summary, size: file.bytes)
    }

    static func symbol(_ file: DebugTraceStagedFile) -> String {
        if file.isCrashReport { return "exclamationmark.triangle" }
        switch (file.path as NSString).pathExtension.lowercased() {
        case "json", "jsonl": return "curlybraces"
        case "txt", "log", "md", "ips": return "doc.text"
        case "png", "jpg", "jpeg", "heic", "gif", "tiff": return "photo"
        default: return "doc"
        }
    }
}

/// The checkboxes for what a trace carries. Each says how much it would add,
/// and one with nothing behind it can't be ticked.
struct DebugTraceCategoryToggles: View {
    @ObservedObject var draft: DebugTraceDraft

    var body: some View {
        ForEach(DebugTraceCategory.allCases) { category in
            let files = draft.files(in: category)
            Toggle(isOn: Binding(
                get: { draft.included.contains(category) && !files.isEmpty },
                set: { draft.setIncluded(category, $0) })) {
                Text(category.title)
                Text(Self.detail(category, files))
            }
            .disabled(files.isEmpty)
        }
    }

    static func detail(_ category: DebugTraceCategory, _ files: [DebugTraceStagedFile]) -> String {
        guard !files.isEmpty else {
            return category == .crashReports ? "The system has reported none" : "Nothing to include"
        }
        let size = debugTraceSize(files.reduce(0) { $0 + $1.bytes })
        return "\(files.count) \(files.count == 1 ? "file" : "files"), \(size)"
    }
}

/// The contents of a draft: the browser over what would be sealed, the total,
/// and a way to put back files that were taken out.
struct DebugTraceDraftContents<Extra: View>: View {
    @ObservedObject var draft: DebugTraceDraft
    let stage: DebugTraceStage
    @ViewBuilder let extra: () -> Extra

    var body: some View {
        Section {
            DebugTraceStageBrowser(
                stage: Binding(get: { draft.stage ?? stage }, set: { _ in }),
                remove: { draft.remove($0) })
            LabeledContent("Total", value: debugTraceSize(stage.bytes))
            extra()
        } header: {
            Text("Contents")
        } footer: {
            Text(DebugTraceRowLabel.removeHint)
        }
        if !draft.removedPaths.isEmpty {
            Section {
                Button("Put Back Removed Files") { draft.restoreRemoved() }
            } footer: {
                Text("Taken out: \(draft.removedPaths.joined(separator: ", ")).")
            }
        }
    }
}
