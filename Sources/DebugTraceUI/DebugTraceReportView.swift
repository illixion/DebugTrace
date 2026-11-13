import DebugTrace
import SwiftUI

/// What an app's "Report a Problem" needs to know: who can read an encrypted
/// report, and where the person files it.
public struct DebugTraceReportConfiguration: Sendable {
    /// The maintainer's public key, built into the app. A report sealed to it
    /// can go on a public issue, because only the maintainer can open it. Nil:
    /// only the plain zip is offered.
    public var recipient: DebugTraceRecipient?
    /// The issue form to open once the file is saved, already filled in by the
    /// app (version, platform, OS). Nil: no button.
    public var issueURL: URL?
    /// Where reports go, for the sheet's own words: "Apparition's issue tracker on GitHub".
    public var destinationName: String

    public init(recipient: DebugTraceRecipient?, issueURL: URL?, destinationName: String) {
        self.recipient = recipient
        self.issueURL = issueURL
        self.destinationName = destinationName
    }
}

/// "Report a Problem" for an app anyone can install: a trace the person reads
/// and trims, then saves or shares themselves.
///
/// It is always captured as a release build would (`DebugTraceCaptureOptions.report`):
/// values the app logs as private were never kept, only endpoints declared
/// free of personal data are in the snapshot, and crash reports stay out
/// unless ticked. The person sees every file (`DebugTraceStageBrowser`), can
/// take any out, and nothing is written until they continue. Then it is
/// sealed and, by default, encrypted to `DebugTraceReportConfiguration.recipient`.
///
/// **Nothing is sent by this view.** It makes a file and hands it to the share
/// sheet; the person saves it and attaches it to the issue form the app links
/// to. tvOS has no share sheet, so there the report is sealed for a computer
/// with debug access to fetch.
public struct DebugTraceReportView: View {
    private enum Format: Hashable {
        case encrypted
        case plain
    }

    /// The file the person is about to share.
    private struct Prepared {
        let traceID: String
        let url: URL
        let bytes: Int
        let encrypted: Bool
    }

    private let configuration: DebugTraceReportConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var draft: DebugTraceDraft
    @State private var format: Format
    @State private var prepared: Prepared?
    @State private var failure: String?
    @State private var confirmingDiscard = false

    public init(configuration: DebugTraceReportConfiguration, surface: DebugSurface = .shared) {
        self.configuration = configuration
        _draft = State(initialValue: DebugTraceDraft(surface: surface, options: .report))
        _format = State(initialValue: configuration.recipient == nil ? .plain : .encrypted)
    }

    public var body: some View {
        Form {
            if let prepared {
                handOver(prepared)
            } else {
                editing
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        .frame(minWidth: 520, minHeight: 600)
        #endif
        .navigationTitle("Report a Problem")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if prepared == nil {
                    Button("Cancel", role: .cancel) { cancel() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                if prepared == nil {
                    Button("Continue") { prepare() }
                        .disabled(draft.stage == nil)
                } else {
                    Button("Done") { dismiss() }
                }
            }
        }
        .interactiveDismissDisabled(draft.hasNote && prepared == nil)
        .confirmationDialog("Discard this report?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Your note hasn't been saved anywhere.")
        }
        .task { await draft.capture() }
        .onDisappear { DebugTracePreviewFiles.removeAll() }
    }

    // MARK: Editing

    @ViewBuilder
    private var editing: some View {
        Section {
            TextField("What went wrong, and what were you doing?",
                      text: Binding(get: { draft.note }, set: { draft.setNote($0) }), axis: .vertical)
                .lineLimit(2...6)
        } header: {
            Text("Note")
        } footer: {
            Text("A report for \(configuration.destinationName). It holds this app's log of this run, the features you used, and details of this device such as its model and system version. Personal details the app handles are left out. Nothing is sent from here: you get a file, and you choose where it goes.")
        }

        switch draft.phase {
        case .capturing:
            Section {
                HStack {
                    ProgressView()
                    Text("Collecting the report…")
                }
            }
        case .failed(let message):
            Section { Text(message).foregroundStyle(.red) }
        case .ready:
            EmptyView()
        }
        if let failure {
            Section { Text(failure).foregroundStyle(.red) }
        }

        if let stage = draft.stage {
            Section {
                DebugTraceCategoryToggles(draft: draft)
            } header: {
                Text("Include")
            } footer: {
                Text("Crash reports are what the system recorded about earlier runs. They can hold text the app never chose to log, so they stay out unless you add them.")
            }

            DebugTraceDraftContents(draft: draft, stage: stage) { EmptyView() }

            formatSection
        }
    }

    @ViewBuilder
    private var formatSection: some View {
        #if os(tvOS)
        Section {} footer: {
            Text("Apple TV has no share sheet. Continue seals the report so a computer with debug access to this app can fetch it.")
        }
        #else
        Section {
            if configuration.recipient != nil {
                Picker("Send as", selection: $format) {
                    Text("Encrypted").tag(Format.encrypted)
                    Text("Plain zip").tag(Format.plain)
                }
            }
        } header: {
            Text("File")
        } footer: {
            switch format {
            case .encrypted:
                Text("Encrypted, only the developer can open it, so it can be attached to a public issue. It is a zip, which the issue form accepts, holding the encrypted report; the files above are what is inside that.")
            case .plain:
                Text("Anyone who gets a plain zip can read everything in it. Choose it to look through the report on a computer first, or to send it privately.")
            }
        }
        #endif
    }

    // MARK: Handing the file over

    @ViewBuilder
    private func handOver(_ prepared: Prepared) -> some View {
        #if os(tvOS)
        Section {
            Label("The report is sealed", systemImage: "checkmark.circle").foregroundStyle(.green)
        } footer: {
            Text("Apple TV has no share sheet. Fetch the report from a computer that has debug access to this app: /_traces/\(prepared.traceID).zip (the trace tool does this). It stays available until the app quits.")
        }
        if let issueURL = configuration.issueURL {
            Section {
                Text(issueURL.absoluteString)
                    .font(.footnote.monospaced())
            } header: {
                Text("Then, on the computer")
            } footer: {
                Text("Open this address and attach the file to the issue. Nothing has been sent.")
            }
        }
        #else
        Section {
            ShareLink(item: prepared.url) {
                Label("Save or Share the Report…", systemImage: "square.and.arrow.up")
            }
            LabeledContent(prepared.url.lastPathComponent, value: debugTraceSize(prepared.bytes))
        } header: {
            Text("1. Save the file")
        } footer: {
            if prepared.encrypted {
                Text("Save it to Files, or send it to yourself, then attach the zip to the issue as it is. The report inside is encrypted: only the developer can open it, so it can go on a public issue.")
            } else {
                Text("Save it to Files, or send it to yourself. It is not encrypted: anyone who gets it can read everything in it.")
            }
        }
        if let issueURL = configuration.issueURL {
            Section {
                Link(destination: issueURL) {
                    Label("Open the Issue Form", systemImage: "safari")
                }
            } header: {
                Text("2. File the issue")
            } footer: {
                Text("Attach the file you just saved to the issue, then submit it. Nothing has been sent: the report leaves this device only when you share it.")
            }
        } else {
            Section {} footer: {
                Text("Nothing has been sent: the report leaves this device only when you share it.")
            }
        }
        #endif
        Section {
            Button("Change What's Included") { self.prepared = nil }
        }
    }

    // MARK: Actions

    private func cancel() {
        if draft.hasNote {
            confirmingDiscard = true
        } else {
            dismiss()
        }
    }

    /// The person has seen the set: seal exactly that, and encrypt it if asked.
    private func prepare() {
        failure = nil
        do {
            let archive = try draft.seal()
            #if !os(tvOS)
            if format == .encrypted, let recipient = configuration.recipient {
                // Wrapped in a zip: GitHub won't take a .trace file on an issue.
                let url = try DebugTrace.encryptedAttachment(archive, to: recipient)
                let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? archive.bytes
                prepared = Prepared(traceID: archive.id, url: url, bytes: bytes, encrypted: true)
                return
            }
            #endif
            prepared = Prepared(traceID: archive.id, url: archive.url, bytes: archive.bytes, encrypted: false)
        } catch {
            failure = "Couldn't make the report: \(error.localizedDescription)"
        }
    }
}

/// A button that opens `DebugTraceReportView` in a sheet, for a Settings screen.
public struct DebugTraceReportButton: View {
    private let title: String
    private let configuration: DebugTraceReportConfiguration
    private let surface: DebugSurface
    @State private var presented = false

    public init(_ title: String = "Report a Problem…", configuration: DebugTraceReportConfiguration,
                surface: DebugSurface = .shared) {
        self.title = title
        self.configuration = configuration
        self.surface = surface
    }

    public var body: some View {
        Button {
            presented = true
        } label: {
            Label(title, systemImage: "exclamationmark.bubble")
        }
        .sheet(isPresented: $presented) {
            // The view brings its own Cancel and Continue.
            NavigationStack {
                DebugTraceReportView(configuration: configuration, surface: surface)
            }
        }
    }
}
