import AppKit

/// Returns from a project tool only while its document still owns the handoff.
@MainActor
struct ToolWindowReturn {
    let target: TimelineElementSelection?
    private let trackID: UUID?
    private let navigation: WorkspaceFocusRequest

    init(controller: ProjectController, target: TimelineElementSelection?, trackID: UUID?) {
        self.target = target
        self.trackID = trackID
        navigation = controller.workspaceNavigation
    }

    static func capture(in window: NSWindow, controller: ProjectController) -> Self {
        let target = TimelineKeyboardFocus.selection(in: window, voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
        return Self(controller: controller, target: target, trackID: controller.activeTimelineTrack?.id)
    }

    static func restoreAfterClosing(_ toolWindow: NSWindow?, controller: ProjectController, origin: Self?) {
        guard toolWindow?.isKeyWindow == true, NSApp.isActive,
              let projectWindow = controller.projectSaveCoordinator?.attachedWindow else { return }

        // Let AppKit finish closing the tool and choose its next key window.
        DispatchQueue.main.async { [weak projectWindow, weak controller] in
            guard let projectWindow, let controller, NSApp.isActive,
                  let coordinator = controller.projectSaveCoordinator,
                  coordinator.attachedWindow === projectWindow,
                  !coordinator.isResolvingClose, !coordinator.isApplicationTerminating,
                  projectWindow.isVisible, projectWindow.attachedSheet == nil,
                  NSApp.modalWindow == nil,
                  NSApp.keyWindow == nil || NSApp.keyWindow === projectWindow else { return }
            if !projectWindow.isKeyWindow { projectWindow.makeKeyAndOrderFront(nil) }
            if projectWindow.isKeyWindow { origin?.restoreTimeline(in: controller) }
        }
    }

    func restoreTimeline(in controller: ProjectController) {
        guard controller.workspaceNavigation == navigation, let target else { return }
        var track = trackID.flatMap { controller.project.track(id: $0) }
        let exists: Bool
        switch target {
        case .clip(let id):
            let currentTrack = controller.project.tracks.first { track in track.clips.contains { $0.id == id } }
            exists = currentTrack != nil
            track = currentTrack ?? track
        case .caption(let id): exists = track?.captionCues.contains { $0.id == id } == true
        case .marker(let id): exists = track?.markers.contains { $0.id == id } == true
        case .transition(let id): exists = controller.project.transitions.contains { $0.id == id && $0.trackID == trackID }
        }
        if let track { controller.activeTimelineTrackID = track.id }
        if exists {
            controller.focusTimelineElement(target)
            controller.requestTimelineFocusRestore(to: target)
        } else {
            controller.requestTimelineListFocusRestore()
        }
    }
}
