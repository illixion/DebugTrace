import DebugTrace
import SwiftUI

/// A trace, captured the moment this opens, laid out like a Mail draft:
/// Cancel at the top left, an arrow that sends it at the top right, a note
/// to write and the files to read in between.
///
/// There is no capture step. It used to be one (type a note, Capture, then
/// Upload further down), and the note box next to a Done button read as a
/// finished form: a note was typed, Done was pressed, and nothing was ever
/// captured or sent, with nothing on screen to say so. So the files are ready
/// as soon as the sheet is, sending re-captures first only if the note changed
/// since, and dismissing a written note asks first.
///
/// Review still comes before sending: the list shows every file and its
/// size, so the person sending it sees what leaves the device. That matters
/// most for apps like RegentChat, whose logs sit next to private messages.
///
/// Sending closes the sheet once the server has accepted the trace. Any
/// failure keeps it open with the reason and the arrow ready to retry, and
/// `DebugTrace.upload` writes the outcome to the app's log either way.
public struct DebugTraceView: View {
    private enum Phase {
        case capturing
        case captured(DebugTraceArchive)
        case failed(String)
    }

    private enum SendState {
        case none
        case sending
        case sent
        case refused(DebugTraceUploadResult)
        case failed(String)
    }

    private let surface: DebugSurface
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var phase: Phase = .capturing
    /// The note inside the archive on screen, so sending knows whether the
    /// archive is still the one the person is about to send.
    @State private var capturedNote = ""
    @State private var send: SendState = .none
    @State private var confirmingDiscard = false

    public init(surface: DebugSurface = .shared) {
        self.surface = surface
    }

    public var body: some View {
        Form {
            Section {
                TextField("What were you doing when it went wrong?", text: $note, axis: .vertical)
                    .lineLimit(2...5)
            } header: {
                Text("Note")
            } footer: {
                if DebugTrace.privacy == .release {
                    Text("A report for the developer: this app's recent activity log, the features you used, and device details such as model and OS version. Personal details the app handles are left out. You can read every file before sending.")
                } else {
                    Text("Includes recent logs, feature history, app state and device info. Values logged as private are withheld and values that look like secrets are redacted.")
                }
            }

            statusSection

            if case .captured(let archive) = phase {
                contents(archive)
                actions(archive)
            }
        }
        .navigationTitle("Debug Trace")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { cancel() }
            }
            ToolbarItem(placement: .confirmationAction) {
                sendButton
            }
        }
        .interactiveDismissDisabled(hasUnsentNote)
        .confirmationDialog("Discard this report?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Your note hasn't been sent.")
        }
        .task { await capture() }
        .task(id: note) { await keepShareableArchiveCurrent() }
    }

    // MARK: Toolbar

    @ViewBuilder
    private var sendButton: some View {
        if DebugTrace.canUpload {
            Button {
                Task { await sendTrace() }
            } label: {
                Label(DebugTrace.privacy == .release ? "Send to Developer" : "Upload to App Store Server",
                      systemImage: "arrow.up")
                    .labelStyle(.iconOnly)
            }
            .disabled(isCapturing || isSending || isSent)
        } else {
            #if !os(tvOS)
            // Nowhere to upload to, so the arrow hands the file to the share
            // sheet instead, which is what this button did by other means.
            if case .captured(let archive) = phase, capturedNote == note {
                ShareLink(item: archive.url) {
                    Label("Send", systemImage: "arrow.up").labelStyle(.iconOnly)
                }
            } else {
                Button {} label: { Label("Send", systemImage: "arrow.up").labelStyle(.iconOnly) }
                    .disabled(true)
            }
            #endif
        }
    }

    private var hasUnsentNote: Bool {
        !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSent
    }

    private func cancel() {
        if hasUnsentNote {
            confirmingDiscard = true
        } else {
            dismiss()
        }
    }

    // MARK: Status

    @ViewBuilder
    private var statusSection: some View {
        switch (phase, send) {
        case (_, .sending):
            Section {
                HStack {
                    ProgressView()
                    Text("Sending…")
                }
            }
        case (_, .sent):
            Section {
                Label("Sent", systemImage: "checkmark.circle").foregroundStyle(.green)
            }
        case (_, .refused(let result)):
            Section {
                Text("Not sent. The server refused it (HTTP \(result.statusCode))\(result.reason.map { ": \($0)" } ?? "").")
                    .foregroundStyle(.red)
            }
        case (_, .failed(let message)):
            Section { Text(message).foregroundStyle(.red) }
        case (.capturing, .none):
            Section {
                HStack {
                    ProgressView()
                    Text("Collecting logs…")
                }
            }
        case (.failed(let message), .none):
            Section { Text(message).foregroundStyle(.red) }
        case (.captured, .none):
            EmptyView()
        }
    }

    @ViewBuilder
    private func contents(_ archive: DebugTraceArchive) -> some View {
        Section {
            ForEach(archive.manifest.files, id: \.path) { file in
                if let text = archive.textFiles[file.path] {
                    NavigationLink {
                        DebugTraceFilePreview(path: file.path, text: text)
                    } label: {
                        LabeledContent(file.path, value: Self.size(file.bytes))
                    }
                } else {
                    LabeledContent(file.path, value: Self.size(file.bytes))
                }
            }
            LabeledContent("Total", value: Self.size(archive.bytes))
            LabeledContent("Signed", value: archive.manifest.signature?.keyId ?? "No — not a store build")
        } header: {
            Text("Contents")
        } footer: {
            Text("Tap a file to read it.")
        }
    }

    /// Sharing stays as the second way out, for a trace that should go
    /// somewhere other than the upload destination (AirDrop to the Mac, say).
    @ViewBuilder
    private func actions(_ archive: DebugTraceArchive) -> some View {
        #if os(tvOS)
        if !DebugTrace.canUpload {
            Section {} footer: {
                Text("This build has no upload destination, and tvOS has no share sheet. Fetch it over the debug server instead: /_traces/\(archive.id).zip")
            }
        }
        #else
        if DebugTrace.canUpload, capturedNote == note {
            Section {
                ShareLink(item: archive.url) {
                    Label("Share Instead…", systemImage: "square.and.arrow.up")
                }
            }
        }
        #endif
    }

    private var isCapturing: Bool {
        if case .capturing = phase { return true }
        return false
    }

    private var isSending: Bool {
        if case .sending = send { return true }
        return false
    }

    private var isSent: Bool {
        if case .sent = send { return true }
        return false
    }

    private var currentArchive: DebugTraceArchive? {
        if case .captured(let archive) = phase { return archive }
        return nil
    }

    // MARK: Capture and send

    /// Builds an archive holding the note as it is now.
    @discardableResult
    private func capture() async -> DebugTraceArchive? {
        let noteNow = note
        phase = .capturing
        do {
            let archive = try await DebugTrace.capture(note: noteNow, surface: surface)
            phase = .captured(archive)
            capturedNote = noteNow
            return archive
        } catch {
            phase = .failed("Couldn't collect the logs: \(error.localizedDescription)")
            return nil
        }
    }

    /// Without an upload destination the arrow is a `ShareLink`, which hands
    /// over whatever file exists when it is tapped, so the archive has to hold
    /// the note before then. A pause in typing re-captures. With a destination
    /// sending re-captures itself, and this does nothing.
    private func keepShareableArchiveCurrent() async {
        guard !DebugTrace.canUpload, currentArchive != nil, note != capturedNote else { return }
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, !isCapturing else { return }
        await capture()
    }

    private func sendTrace() async {
        send = .sending
        var archive = currentArchive
        if archive == nil || capturedNote != note {
            archive = await capture()
        }
        guard let archive else {
            send = .failed("Not sent: the logs couldn't be collected.")
            return
        }
        do {
            let result = try await DebugTrace.upload(archive)
            guard result.accepted else {
                send = .refused(result)
                return
            }
            send = .sent
            // Long enough to read the tick, then out of the way, as a sent
            // mail is.
            try? await Task.sleep(for: .seconds(1))
            dismiss()
        } catch {
            send = .failed("Not sent: \(error.localizedDescription)")
        }
    }

    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// A button that opens `DebugTraceView` in a sheet — for a Settings
/// developer section or a console toolbar.
public struct DebugTraceButton: View {
    private let surface: DebugSurface
    private let title: String
    @State private var presented = false

    public init(_ title: String = "Debug Trace…", surface: DebugSurface = .shared) {
        self.title = title
        self.surface = surface
    }

    public var body: some View {
        Button {
            presented = true
        } label: {
            Label(title, systemImage: "ladybug")
        }
        .sheet(isPresented: $presented) {
            // The view brings its own Cancel and send arrow.
            NavigationStack {
                DebugTraceView(surface: surface)
            }
        }
    }
}

/// One file of a trace, read-only. Long files show their end, where the
/// newest log lines are.
struct DebugTraceFilePreview: View {
    let path: String
    let text: String

    private static let limit = 200_000

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if text.utf8.count > Self.limit {
                    Text("Showing the last \(Self.limit / 1000) KB of \(text.utf8.count / 1000) KB.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(shown)
                    .font(.system(.caption, design: .monospaced))
                    #if !os(tvOS)
                    .textSelection(.enabled)
                    #endif
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding()
        }
        .navigationTitle(path)
    }

    private var shown: String {
        guard text.utf8.count > Self.limit else { return text }
        return String(decoding: text.utf8.suffix(Self.limit), as: UTF8.self)
    }
}
