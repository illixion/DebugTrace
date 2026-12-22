import DebugTrace
import SwiftUI

/// A trace, gathered the moment this opens, laid out like a Mail draft:
/// Cancel at the top left, an arrow that sends it at the top right, a note
/// to write and the files to read in between.
///
/// There is no capture step. It used to be one (type a note, Capture, then
/// Upload further down), and the note box next to a Done button read as a
/// finished form: a note was typed, Done was pressed, and nothing was ever
/// captured or sent, with nothing on screen to say so. So the files are ready
/// as soon as the sheet is, and dismissing a written note asks first.
///
/// Review comes before sending, and what is reviewed is what is sent. The
/// trace is staged, not sealed: the list shows every file with its size and
/// what it is, each opens whole (`DebugTraceStageBrowser`), and the person can
/// untick a category or take a single file out. The manifest is written, and
/// signed, only when they send it, over exactly the files left. The note goes
/// into the staged trace as it is typed, so nothing is gathered again and the
/// files stay the ones already read. That matters most for apps like
/// RegentChat, whose logs sit next to private messages.
///
/// Sending closes the sheet once the server has accepted the trace. Any
/// failure keeps it open with the reason and the arrow ready to retry, and
/// `DebugTrace.upload` writes the outcome to the app's log either way.
public struct DebugTraceView: View {
    private enum SendState {
        case none
        case sending
        case sent
        case refused(DebugTraceUploadResult)
        case failed(String)
    }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft: DebugTraceDraft
    @State private var send: SendState = .none
    @State private var confirmingDiscard = false
    @State private var diagnosticUploading = false
    @State private var failedDiagnosticError: String?

    public init(surface: DebugSurface = .shared) {
        _draft = StateObject(wrappedValue: DebugTraceDraft(surface: surface, options: .standard))
    }

    public var body: some View {
        Form {
            Section {
                TextField("What were you doing when it went wrong?",
                          text: Binding(get: { draft.note }, set: { draft.setNote($0) }), axis: .vertical)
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
            diagnosticsUploadSection

            if let stage = draft.stage {
                Section {
                    DebugTraceCategoryToggles(draft: draft)
                } header: {
                    Text("Include")
                }
                DebugTraceDraftContents(draft: draft, stage: stage) {
                    LabeledContent("Signed", value: DebugTrace.credential?.keyId ?? "No — not a store build")
                }
                actions()
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        .frame(minWidth: 520, minHeight: 560)
        #endif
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
        .task {
            refreshDiagnosticsStatus()
            await draft.capture()
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugCrashReports.didChangeNotification)) { _ in
            refreshDiagnosticsStatus()
        }
        .onDisappear { DebugTracePreviewFiles.removeAll() }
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
            .disabled(draft.stage == nil || isSending || isSent)
        } else {
            #if !os(tvOS)
            // Nowhere to upload to, so the arrow hands the file to the share
            // sheet instead. It seals first: the files the person has just
            // read, and nothing they took out.
            if let sealed = draft.sealed {
                ShareLink(item: sealed.url) {
                    Label("Share", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                }
            } else {
                Button { seal() } label: {
                    Label("Seal and Share", systemImage: "arrow.up").labelStyle(.iconOnly)
                }
                .disabled(draft.stage == nil)
            }
            #endif
        }
    }

    private var hasUnsentNote: Bool {
        draft.hasNote && !isSent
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
        switch (draft.phase, send) {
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
        case (.ready, .none):
            EmptyView()
        }
    }

    @ViewBuilder
    private var diagnosticsUploadSection: some View {
        if diagnosticUploading {
            Section {
                HStack {
                    ProgressView()
                    Text("Uploading crash report from an earlier run…")
                }
            } header: {
                Text("Crash Report Upload")
            }
        } else if let failedDiagnosticError {
            Section {
                Text("Automatic crash report upload failed: \(failedDiagnosticError)")
                    .foregroundStyle(.red)
                if DebugTrace.canUpload {
                    Button("Retry Upload") {
                        Task { await DebugTrace.retryPendingDiagnostics() }
                    }
                }
            } header: {
                Text("Crash Report Upload")
            }
        }
    }

    private func refreshDiagnosticsStatus() {
        let statuses = DebugCrashReports.shared.statuses()
        diagnosticUploading = DebugTrace.isUploadingDiagnostics || statuses.values.contains { $0.state == .uploading }
        let failed = statuses.values.filter { $0.state == .failed }
            .sorted { $0.updatedAt > $1.updatedAt }
            .first
        failedDiagnosticError = failed?.error
    }

    /// Sharing stays as the second way out, for a trace that should go
    /// somewhere other than the upload destination (AirDrop to the Mac, say).
    /// It is two steps, because the file exists only once the person has
    /// settled what is in it: seal, then share. Changing anything unseals it.
    @ViewBuilder
    private func actions() -> some View {
        #if os(tvOS)
        if !DebugTrace.canUpload {
            Section {
                if draft.sealed == nil {
                    Button("Seal for the Debug Server") { seal() }
                }
            } footer: {
                if let sealed = draft.sealed {
                    Text("Sealed. This build has no upload destination, and tvOS has no share sheet. Fetch it over the debug server instead: /_traces/\(sealed.id).zip")
                } else {
                    Text("This build has no upload destination, and tvOS has no share sheet. Sealing makes the trace available to a computer over the debug server.")
                }
            }
        }
        #else
        if let sealed = draft.sealed {
            Section {
                ShareLink(item: sealed.url) {
                    Label("Share \(sealed.filename)", systemImage: "square.and.arrow.up")
                }
            } footer: {
                Text("Sealed: \(debugTraceSize(sealed.bytes)), holding the files listed above. Changing the note or the files unseals it.")
            }
        } else if DebugTrace.canUpload {
            Section {
                Button { seal() } label: {
                    Label("Share Instead…", systemImage: "square.and.arrow.up")
                }
            }
        }
        #endif
    }

    private var isSending: Bool {
        if case .sending = send { return true }
        return false
    }

    private var isSent: Bool {
        if case .sent = send { return true }
        return false
    }

    // MARK: Seal and send

    /// Writes the manifest over the files on screen. From here the file exists.
    private func seal() {
        do {
            try draft.seal()
            send = .none
        } catch {
            send = .failed("Couldn't seal the trace: \(error.localizedDescription)")
        }
    }

    private func sendTrace() async {
        send = .sending
        do {
            let archive = try draft.seal()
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
