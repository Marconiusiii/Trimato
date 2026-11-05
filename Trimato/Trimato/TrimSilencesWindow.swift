import Accessibility
import AppKit
import Combine
import SwiftUI

@MainActor
final class TrimSilencesWindowSession: ObservableObject, Identifiable {
    let id = UUID()
    weak var origin: NSWindow?
    private weak var window: NSWindow?
    private var windowEvents: AnyCancellable?

    func open(using action: () -> Void) {
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        // SwiftUI retains closed window content, so onDisappear is not a close event.
        // Observe the native window created by this presentation without an anchor view.
        windowEvents = NotificationCenter.default.publisher(for: NSWindow.didUpdateNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.attachNewWindow(excluding: existing) }
        action()
        attachNewWindow(excluding: existing)
    }

    private func attachNewWindow(excluding existing: Set<ObjectIdentifier>) {
        guard window == nil else { return }
        let candidates = NSApp.windows.filter { candidate in
            !existing.contains(ObjectIdentifier(candidate)) && candidate.title == "Trim Silences" &&
            !TrimSilencesWindows.shared.sessions.values.contains(where: { $0.window === candidate })
        }
        guard candidates.count == 1, let window = candidates.first else { return }
        self.window = window
        windowEvents = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
            .receive(on: RunLoop.main).sink { [weak self] _ in
                DispatchQueue.main.async { self?.finishClosing() }
            }
    }
    @Published var content = AnyView(EmptyView())
    var completion: TrimPauseCompletion?
    private var closed = false
    var returnToBoard = true
    let announce: @MainActor (NSWindow, AttributedString) -> Void
    let didClose: () -> Void

    init(origin: NSWindow, announce: @escaping @MainActor (NSWindow, AttributedString) -> Void,
         didClose: @escaping () -> Void) {
        self.origin = origin
        self.announce = announce
        self.didClose = didClose
    }

    func finishClosing() {
        guard !closed else { return }
        closed = true
        windowEvents = nil
        content = AnyView(EmptyView())
        TrimSilencesWindows.shared.sessions[id] = nil
        didClose()
        guard returnToBoard, let origin, origin.isVisible else { return }
        origin.makeKeyAndOrderFront(nil)
        guard let completion else { return }
        // The window has closed; let the native window return finish before status speech.
        DispatchQueue.main.async { [weak origin, announce] in
            guard let origin, origin.isVisible else { return }
            var message = AttributedString(completion.message)
            message.accessibilitySpeechAnnouncementPriority = .high
            announce(origin, message)
        }
    }
}

@MainActor
final class TrimSilencesWindows {
    static let shared = TrimSilencesWindows()
    var sessions: [UUID: TrimSilencesWindowSession] = [:]
}

private struct TrimWindowCloseKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}
private struct TrimWindowOpenKey: EnvironmentKey {
    static let defaultValue: (@MainActor (TrimSilencesWindowSession) -> Void)? = nil
}
private struct TrimReviewAnnouncementKey: EnvironmentKey {
    static let defaultValue: @MainActor (AttributedString) -> Void = { message in
        AccessibilityNotification.Announcement(message).post()
    }
}
extension EnvironmentValues {
    var closeTrimWindow: (@MainActor () -> Void)? {
        get { self[TrimWindowCloseKey.self] }
        set { self[TrimWindowCloseKey.self] = newValue }
    }
    var openTrimWindow: (@MainActor (TrimSilencesWindowSession) -> Void)? {
        get { self[TrimWindowOpenKey.self] }
        set { self[TrimWindowOpenKey.self] = newValue }
    }
    var announceTrimReview: @MainActor (AttributedString) -> Void {
        get { self[TrimReviewAnnouncementKey.self] }
        set { self[TrimReviewAnnouncementKey.self] = newValue }
    }
}

struct TrimSilencesWindowView: View {
    @ObservedObject var session: TrimSilencesWindowSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeTrimWindow) private var closeOverride

    var body: some View {
        VStack(spacing: 0) { session.content }
            .environment(\.closeTrimWindow, { close() })
            .editorAppearance()
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                guard let window = note.object as? NSWindow, window === session.origin else { return }
                session.returnToBoard = false
                close()
            }
    }

    private func close() {
        if let closeOverride { closeOverride() } else { dismiss() }
    }
}

struct TrimPauseWindow<Settings: View>: ViewModifier {
    @Binding var presented: Bool
    let boardWindow: () -> NSWindow?
    @ViewBuilder let settings: (@escaping (TrimPauseCompletion) -> Void) -> Settings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openTrimWindow) private var openOverride
    @Environment(\.announceTrimCompletion) private var announce
    @Environment(\.announceTrimReview) private var announceReview
    @State private var sessionID: UUID?

    func body(content: Content) -> some View {
        content.onChange(of: presented) { _, showing in
            guard showing, let origin = boardWindow() else { return }
            let session = TrimSilencesWindowSession(origin: origin, announce: announce) { presented = false }
            session.content = AnyView(settings { [weak session] result in session?.completion = result }
                .environment(\.announceTrimReview, announceReview))
            TrimSilencesWindows.shared.sessions[session.id] = session
            sessionID = session.id
            session.open {
                if let openOverride { openOverride(session) }
                else { openWindow(id: "trim-silences", value: session.id) }
            }
        }
        .onDisappear {
            guard let sessionID, let session = TrimSilencesWindows.shared.sessions[sessionID] else { return }
            session.returnToBoard = false
            dismissWindow(id: "trim-silences", value: sessionID)
        }
    }
}

// A restored window identifier cannot restore a live editing session.
struct UnavailableTrimSilencesWindow: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Color.clear.frame(width: 1, height: 1).task { dismiss() }
    }
}
