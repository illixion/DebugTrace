import DebugTrace
import SwiftUI

/// When a View asks the person after a relaunch whether they want to send a
/// crash report recorded from an earlier run.
public enum DebugCrashPromptPolicy: Sendable, Equatable {
    /// Only in builds with no automatic upload destination (public releases).
    /// Dev builds from build-and-sign upload their diagnostics automatically.
    case publicBuildsOnly
    /// Prompt whenever an unprompted crash arrives, even in dev builds.
    case always
}

public extension View {
    /// Offers to review and share a crash recorded from an earlier run, once per
    /// crash, without forcing the person to act right away: choosing "Later" keeps
    /// the crash archived for 7 days in `DebugTraceReportView`'s Previous Crashes.
    func debugCrashReportPrompt(
        configuration: DebugTraceReportConfiguration,
        surface: DebugSurface = .shared,
        policy: DebugCrashPromptPolicy = .publicBuildsOnly
    ) -> some View {
        modifier(DebugCrashReportPromptModifier(
            configuration: configuration,
            surface: surface,
            policy: policy))
    }
}

private struct DebugCrashSelection: Identifiable {
    let id: String
}

private struct DebugCrashReportPromptModifier: ViewModifier {
    let configuration: DebugTraceReportConfiguration
    let surface: DebugSurface
    let policy: DebugCrashPromptPolicy

    @State private var promptedBatch: [DebugCrashReport] = []
    @State private var showingAlert = false
    @State private var selection: DebugCrashSelection?

    private var appName: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? ProcessInfo.processInfo.processName
    }

    func body(content: Content) -> some View {
        content
            .task { checkForCrashes() }
            .onReceive(NotificationCenter.default.publisher(for: DebugCrashReports.didChangeNotification)) { _ in
                checkForCrashes()
            }
            .alert("\(appName) Closed Unexpectedly", isPresented: $showingAlert) {
                Button("Review & Report…") {
                    let ids = promptedBatch.map(\.id)
                    let newest = promptedBatch.first?.id
                    DebugCrashReports.shared.markPrompted(ids)
                    promptedBatch = []
                    if let newest {
                        selection = DebugCrashSelection(id: newest)
                    }
                }
                Button("Later", role: .cancel) {
                    DebugCrashReports.shared.markPrompted(promptedBatch.map(\.id))
                    promptedBatch = []
                }
            } message: {
                Text("A crash report was recorded from an earlier run. You can review and share it now, or send it anytime within 7 days from Report a Problem.")
            }
            .sheet(item: $selection) { crash in
                NavigationStack {
                    DebugTraceReportView(
                        configuration: configuration,
                        surface: surface,
                        initialCrashID: crash.id)
                }
            }
    }

    private func checkForCrashes() {
        if policy == .publicBuildsOnly && DebugTrace.canUpload { return }
        guard !showingAlert, selection == nil else { return }
        let unprompted = DebugCrashReports.shared.unpromptedCrashes()
        guard !unprompted.isEmpty else { return }
        promptedBatch = unprompted
        showingAlert = true
    }
}
