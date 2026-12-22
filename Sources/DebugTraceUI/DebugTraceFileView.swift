import DebugTrace
import SwiftUI

/// One file of a staged trace, as it will be sent. Text opens whole in a line
/// list; a crash report as a summary first; anything else can't be drawn
/// here (the row opens it in Quick Look where there is one).
struct DebugTraceFileView: View {
    let file: DebugTraceStagedFile
    let remove: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if file.isCrashReport, let summary = DebugCrashSummary(file.data) {
                DebugTraceCrashReportView(file: file, summary: summary)
            } else if file.isText {
                DebugTraceTextView(file: file)
            } else {
                DebugTraceBinaryNote(file: file)
            }
        }
        .navigationTitle(file.name)
        #if os(iOS) || os(visionOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if !os(tvOS)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    remove(file.path)
                    dismiss()
                } label: {
                    Label("Remove", systemImage: "minus.circle")
                }
                .help("Take this file out")
            }
        }
        #endif
    }
}

/// The whole file, drawn a screenful at a time, with search. Logs and
/// breadcrumbs open at their end, where the newest lines are.
struct DebugTraceTextView: View {
    let file: DebugTraceStagedFile
    @State private var text: DebugTraceFileText?
    @State private var query: String
    #if os(tvOS)
    @FocusState private var searchFocused: Bool
    #endif

    init(file: DebugTraceStagedFile, query: String = "") {
        self.file = file
        _query = State(initialValue: query)
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Group {
            if let text {
                let shown = text.matches(query)
                DebugTraceTextScroll(opensAt: file.opensAtEnd && !searching ? shown.last?.id : nil) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(shown) { line in
                            DebugTraceLineRow(line: line, query: query, widestNumber: text.lines.last?.number ?? 1)
                                .id(line.id)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
                // Search results start at their top, the file itself where it opens.
                .id(searching)
                .safeAreaInset(edge: .top, spacing: 0) { status(text, shown: shown.count) }
            } else {
                ProgressView()
            }
        }
        #if os(tvOS)
        // Focus starts on the search field, not on a line: a focused line is scrolled into the
        // middle of the screen, which would move a log away from its end.
        .defaultFocus($searchFocused, true)
        #else
        .searchable(text: $query, prompt: "Search this file")
        #endif
        .task {
            let file = file
            text = await Task.detached(priority: .userInitiated) { DebugTraceFileText(file) }.value
        }
    }

    /// What the reader should know about what is on screen: how much of the
    /// file a search matched, and when it is laid out differently from the bytes.
    @ViewBuilder
    private func status(_ text: DebugTraceFileText, shown: Int) -> some View {
        let lines: [String] = [
            searching
                ? (shown == 0 ? "No line contains “\(query)”." : "\(shown) of \(text.lines.count) lines contain “\(query)”.")
                : "\(text.lines.last?.number ?? 0) lines, \(debugTraceSize(file.bytes)). \(file.summary).",
            text.reformatted ? "Indented here for reading. The file is sent as it was written." : nil,
        ].compactMap { $0 }
        VStack(alignment: .leading, spacing: 2) {
            #if os(tvOS)
            // `.searchable` on tvOS takes a third of the screen for its field. This one opens
            // the keyboard when selected, and is the first thing focus lands on.
            TextField("Search this file", text: $query)
                .foregroundStyle(.primary)
                .focused($searchFocused)
            #endif
            ForEach(lines, id: \.self) { Text($0) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 6)
        #if os(tvOS)
        .background(.regularMaterial)
        #else
        .background(.bar)
        #endif
    }
}

/// A scroll view that opens at the line `opensAt`, the file's last, else at its
/// top. Below iOS 17 there is no scroll anchor, so it scrolls there once.
private struct DebugTraceTextScroll<ID: Hashable, Content: View>: View {
    let opensAt: ID?
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 17, tvOS 17, macOS 14, visionOS 1, *) {
            ScrollView { content }.defaultScrollAnchor(opensAt == nil ? .top : .bottom)
        } else {
            ScrollViewReader { proxy in
                ScrollView { content }
                    .onAppear {
                        if let opensAt { proxy.scrollTo(opensAt, anchor: .bottom) }
                    }
            }
        }
    }
}

struct DebugTraceLineRow: View {
    let line: DebugTraceFileText.Line
    let query: String
    let widestNumber: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // As wide as the file's last line number, so the text lines up.
            Text(String(widestNumber))
                .hidden()
                .overlay(alignment: .trailing) {
                    Text(line.isContinuation ? "" : String(line.number))
                }
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(Self.highlighted(line.text, query: query))
                .font(.system(.caption, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                #if !os(tvOS)
                .textSelection(.enabled)
                #endif
        }
        #if os(tvOS)
        // tvOS scrolls by moving focus: a line nothing can focus is a line nobody can reach.
        .focusable()
        #endif
    }

    static func highlighted(_ text: String, query: String) -> AttributedString {
        var attributed = AttributedString(text)
        let ranges = DebugTraceFileText.occurrences(of: query, in: text)
        guard !ranges.isEmpty else { return attributed }
        let characters = attributed.characters
        for range in ranges {
            let lower = characters.index(characters.startIndex, offsetBy: range.lowerBound)
            let upper = characters.index(lower, offsetBy: range.count)
            attributed[lower..<upper].backgroundColor = .yellow.opacity(0.55)
            attributed[lower..<upper].foregroundColor = .black
        }
        return attributed
    }
}

/// A crash report as a person can read it: what happened, when, in which
/// build, and where, with the raw JSON one tap away.
struct DebugTraceCrashReportView<Header: View>: View {
    let file: DebugTraceStagedFile
    let summary: DebugCrashSummary
    @ViewBuilder let header: () -> Header

    init(file: DebugTraceStagedFile, summary: DebugCrashSummary, @ViewBuilder header: @escaping () -> Header) {
        self.file = file
        self.summary = summary
        self.header = header
    }

    init(file: DebugTraceStagedFile, summary: DebugCrashSummary) where Header == EmptyView {
        self.file = file
        self.summary = summary
        self.header = { EmptyView() }
    }

    var body: some View {
        List {
            header()
            ForEach(summary.diagnostics) { diagnostic in
                Section {
                    ForEach(diagnostic.facts, id: \.self) { Text($0).debugTraceReadableRow() }
                    if let build = diagnostic.build {
                        LabeledContent("Build", value: diagnostic.version.map { "\($0) (\(build))" } ?? build)
                            .debugTraceReadableRow()
                    }
                    if let os = diagnostic.os {
                        LabeledContent("System", value: os)
                            .debugTraceReadableRow()
                    }
                    if !diagnostic.frames.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(diagnostic.blamed ? "Where it happened" : "First thread")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(Array(diagnostic.frames.enumerated()), id: \.offset) { index, frame in
                                Text("\(index < 10 ? " " : "")\(index)  \(frame.text)")
                                    .font(.system(.caption, design: .monospaced))
                            }
                            if diagnostic.frameCount > diagnostic.frames.count {
                                Text("and \(diagnostic.frameCount - diagnostic.frames.count) more")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .debugTraceReadableRow()
                    }
                } header: {
                    Text(diagnostic.kind)
                } footer: {
                    if !diagnostic.frames.isEmpty {
                        Text("These are code locations (a library and an offset), not your data. \(diagnostic.threadCount == 1 ? "One thread was" : "\(diagnostic.threadCount) threads were") recorded.")
                    }
                }
            }
            Section {
                if summary.diagnostics.isEmpty {
                    Text("This report carries no crash, hang or resource diagnostic this app can summarise.")
                        .foregroundStyle(.secondary)
                }
                if let begin = summary.begin {
                    LabeledContent("Covers", value: summary.end.map { "\(Self.time(begin)) to \(Self.time($0))" } ?? Self.time(begin))
                        .debugTraceReadableRow()
                }
                if let received = summary.receivedAt {
                    LabeledContent("Received", value: Self.time(received))
                        .debugTraceReadableRow()
                }
                NavigationLink {
                    DebugTraceTextView(file: file)
                        .navigationTitle(file.name)
                } label: {
                    Label("Raw Report", systemImage: "curlybraces")
                }
            } header: {
                Text("Report")
            } footer: {
                Text("What the system recorded about an earlier run of this app. The raw report is what is sent; this page is a summary of it.")
            }
        }
    }

    /// ISO 8601 as a local date and time; anything else as it is written.
    static func time(_ text: String) -> String {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        return text
    }
}

/// For a file that is not text, on a screen that can't hand it to Quick Look.
struct DebugTraceBinaryNote: View {
    let file: DebugTraceStagedFile

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(file.path)
                .font(.headline)
            Text("\(debugTraceSize(file.bytes)). \(file.summary).")
            #if os(tvOS)
            Text("This is not a text file, and Apple TV has no viewer for it. Hold it down in the list to take it out.")
                .foregroundStyle(.secondary)
            #else
            Text("This is not a text file. Open it from the list to see it.")
                .foregroundStyle(.secondary)
            #endif
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension View {
    /// A row that is only read. tvOS scrolls by moving focus, so there it has to be able to
    /// take it, or the rows below the screen can't be reached; elsewhere this does nothing.
    @ViewBuilder
    func debugTraceReadableRow() -> some View {
        #if os(tvOS)
        frame(maxWidth: .infinity, alignment: .leading).focusable()
        #else
        self
        #endif
    }
}
