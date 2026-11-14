import DebugTrace
import SwiftUI

// The debug server's "Allow debug access?" prompt in a window of the app's
// own, for apps that may have no UIKit window to put a system alert over: an
// immersive space renders through RealityKit or Compositor Services, and the
// alert has nothing to attach to, so the request waits out its timeout and is
// refused. Lifted from LambdaVision. visionOS shows the window in front of
// full immersion, like a Console or Performance window.
//
// Two lines adopt it, and the server's default `.ask` picks it up with no
// configuration:
//
//     DebugApprovalWindow()                       // in the App's body
//     ContentView().debugApprovalPrompts()        // on any window that appears
//
// Without them, or on iOS and tvOS (no `Window` scene there; an app on those
// always has a UIKit window), the server falls back to the system alert.
// visionOS 2 to 25 have no `Window` scene: there the prompt opens in a
// value-based `WindowGroup` instead, whose one value keeps it to a single
// window. macOS needs 15 (its launch and restoration behaviours).

#if os(visionOS) || os(macOS)

/// Shows the server's prompts, one at a time, in `DebugApprovalWindow`.
@MainActor
@Observable
public final class DebugApprovalCenter: DebugApprovalPresenting {
    public static let shared = DebugApprovalCenter()
    public static let windowID = "debugtrace-approval"
    /// The `WindowGroup` that stands in for the `Window` before visionOS 26, and
    /// the one value it is ever opened with, so a second prompt reuses the window.
    static let groupWindowID = "debugtrace-approval-group"
    static let groupValue = "prompt"

    enum Prompt {
        case access(DebugApprovalRequest)
        case silence(DebugSilenceOffer)
    }

    /// What the window shows; nil when nothing is waiting.
    private(set) var prompt: Prompt?

    @ObservationIgnored private var answer: ((Answer) -> Void)?
    @ObservationIgnored private var openWindow: OpenWindowAction?
    @ObservationIgnored private var dismissWindow: DismissWindowAction?
    @ObservationIgnored var windowVisible = false
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    /// We asked the window to close and it hasn't gone yet. Its disappearance
    /// is then ours, not the person refusing the prompt.
    @ObservationIgnored private var dismissing = false

    enum Answer {
        case access(DebugApprovalDecision)
        case silence(Bool)
    }

    /// Opening a window needs a SwiftUI action, and the request arrives from
    /// the server, not a view: `debugApprovalPrompts()` hands one over.
    func attach(open: OpenWindowAction, dismiss: DismissWindowAction) {
        openWindow = open
        dismissWindow = dismiss
        DebugApprovalPresenter.current = self
    }

    public func ask(_ request: DebugApprovalRequest) async -> DebugApprovalDecision? {
        guard case .access(let decision)? = await show(.access(request)) else { return nil }
        return decision
    }

    public func offerSilence(_ offer: DebugSilenceOffer) async -> Bool? {
        guard case .silence(let accepted)? = await show(.silence(offer)) else { return nil }
        return accepted
    }

    /// Nil when the window never appeared (the app didn't add
    /// `DebugApprovalWindow`): the server then tries its system alert rather
    /// than wait on a prompt nobody can see.
    private func show(_ prompt: Prompt) async -> Answer? {
        guard let openWindow else { return nil }
        closeTask?.cancel()
        self.prompt = prompt
        if dismissing {
            // A prompt that arrives after the grace period but before the closing
            // window is gone would otherwise sit in a window that disappears under
            // it (seen on the Vision Pro: an Allow, then the next patch's prompt
            // vanished and was refused). Let it go, then open a fresh one.
            let deadline = ContinuousClock.now + .seconds(3)
            while windowVisible, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            dismissing = false
        }
        if !windowVisible {
            open(openWindow)
            let deadline = ContinuousClock.now + .seconds(3)
            while !windowVisible, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard windowVisible else {
                self.prompt = nil
                return nil
            }
        }
        let answer = await withCheckedContinuation { continuation in
            self.answer = { continuation.resume(returning: $0) }
        }
        self.prompt = nil
        // The server shows the next queued prompt straight away; a moment's
        // grace lets it reuse this window instead of closing and reopening it.
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, self.prompt == nil else { return }
            self.dismissing = true
            if let dismiss = self.dismissWindow { self.close(dismiss) }
        }
        return answer
    }

    /// The `Window` where there is one, else the `WindowGroup` with its single value.
    private func open(_ action: OpenWindowAction) {
        #if os(visionOS)
        if #available(visionOS 26.0, *) {
            action(id: Self.windowID)
        } else {
            action(id: Self.groupWindowID, value: Self.groupValue)
        }
        #else
        action(id: Self.windowID)
        #endif
    }

    private func close(_ action: DismissWindowAction) {
        #if os(visionOS)
        if #available(visionOS 26.0, *) {
            action(id: Self.windowID)
        } else {
            action(id: Self.groupWindowID, value: Self.groupValue)
        }
        #else
        action(id: Self.windowID)
        #endif
    }

    func respond(_ answer: Answer) {
        let resume = self.answer
        self.answer = nil
        resume?(answer)
    }

    /// The window was closed with a prompt still up: that's a no.
    func closedUnanswered() {
        // The window we closed ourselves after an answer: a prompt that raced
        // it is shown again in a new window by `show`.
        guard !dismissing else { return }
        switch prompt {
        case .access?: respond(.access(.deny))
        case .silence?: respond(.silence(false))
        case nil: break
        }
    }
}

/// The scene the prompts appear in. Add it to the App's body once. A single
/// `Window`, not a `WindowGroup`, so a prompt can never open a second copy.
/// Before visionOS 26, which has no `Window`, a `WindowGroup` opened with one
/// value does the same job (declared on every visionOS, opened only below 26).
@available(visionOS 2.0, macOS 15.0, *)
public struct DebugApprovalWindow: Scene {
    public init() {}

    public var body: some Scene {
        #if os(visionOS)
        if #available(visionOS 26.0, *) {
            Self.window
        }
        Self.group
        #else
        Self.window
        #endif
    }

    @available(visionOS 26.0, macOS 15.0, *)
    private static var window: some Scene {
        Window("Debug Access", id: DebugApprovalCenter.windowID) {
            DebugApprovalView()
        }
        .windowResizability(.contentSize)
        #if os(visionOS)
        // A utility panel opens close to the person and in front of the app's
        // other windows. Placed by default, it could land behind a window whose
        // 3D content (a stereo video, a volume) stands out toward the viewer,
        // and be hidden by it (seen in Hypnos's 3D player).
        .defaultWindowPlacement { _, _ in WindowPlacement(.utilityPanel) }
        #endif
        // Only ever opened for a prompt: never at launch, and never restored
        // as an empty "No request is waiting" window.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }

    #if os(visionOS)
    /// visionOS 2 to 25. Not the app's first scene, so it never opens at launch.
    /// Turning restoration off needs visionOS 26, so a window the system brings
    /// back with no prompt waiting closes itself instead.
    private static var group: some Scene {
        WindowGroup("Debug Access", id: DebugApprovalCenter.groupWindowID, for: String.self) { _ in
            ClosesWhenRestoredEmpty { DebugApprovalView() }
        }
        .windowResizability(.contentSize)
        .defaultWindowPlacement { _, _ in WindowPlacement(.utilityPanel) }
    }
    #endif
}

#if os(visionOS)
/// The center sets its prompt before it opens the window, so a window that
/// appears with none is a restored one from an earlier launch.
private struct ClosesWhenRestoredEmpty<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        content.onAppear {
            if DebugApprovalCenter.shared.prompt == nil { dismiss() }
        }
    }
}
#endif

struct DebugApprovalView: View {
    private var center = DebugApprovalCenter.shared

    private static func symbol(for purpose: DebugApprovalRequest.Purpose) -> String {
        switch purpose {
        case .access: "ladybug"
        case .codePatching: "curlybraces"
        case .screenCapture: "camera.viewfinder"
        }
    }

    private static func allowLabel(for purpose: DebugApprovalRequest.Purpose) -> String {
        switch purpose {
        case .access: "Allow"
        case .codePatching: "Allow This Patch"
        case .screenCapture: "Allow This Capture"
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            switch center.prompt {
            case .access(let request)?:
                Image(systemName: Self.symbol(for: request.purpose))
                    .font(.system(size: 40))
                Text(request.title)
                    .font(.title2.bold())
                Text(request.message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                VStack(spacing: 10) {
                    Button(Self.allowLabel(for: request.purpose)) { center.respond(.access(.allowOnce)) }
                        .buttonStyle(.borderedProminent)
                    if request.purpose == .access {
                        Button("Always for This Build") { center.respond(.access(.allowForBuild)) }
                    }
                    if request.purpose == .screenCapture || request.purpose == .codePatching {
                        Button("Allow for 15 Minutes") { center.respond(.access(.allowForAWhile)) }
                    }
                    Button("Don't Allow", role: .cancel) { center.respond(.access(.deny)) }
                }
            case .silence(let offer)?:
                Image(systemName: "bell.slash")
                    .font(.system(size: 40))
                Text(DebugSilenceOffer.title)
                    .font(.title2.bold())
                Text(offer.message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                VStack(spacing: 10) {
                    Button(offer.acceptLabel) { center.respond(.silence(true)) }
                        .buttonStyle(.borderedProminent)
                    Button("Keep Asking", role: .cancel) { center.respond(.silence(false)) }
                }
            case nil:
                Text("No request is waiting.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(32)
        .frame(width: 460)
        .debugApprovalPrompts()
        .onAppear { center.windowVisible = true }
        .onDisappear {
            center.windowVisible = false
            center.closedUnanswered()
        }
    }
}

extension View {
    /// Lets `DebugApprovalCenter` open its window from this view's scene, and
    /// makes it the server's prompt. Put it on every window that can be the
    /// first to appear.
    public func debugApprovalPrompts() -> some View {
        modifier(CaptureWindowActions())
    }
}

private struct CaptureWindowActions: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    func body(content: Content) -> some View {
        content.onAppear {
            // `DebugApprovalWindow` needs visionOS 2 (macOS 15), so an app on an older
            // OS can't declare it: leave the server's system alert to ask instead.
            guard #available(visionOS 2.0, macOS 15.0, *) else { return }
            DebugApprovalCenter.shared.attach(open: openWindow, dismiss: dismissWindow)
        }
    }
}

#else

extension View {
    /// No-op where there is no `Window` scene: the server's system alert has
    /// a UIKit window to sit on.
    public func debugApprovalPrompts() -> some View { self }
}

#endif
