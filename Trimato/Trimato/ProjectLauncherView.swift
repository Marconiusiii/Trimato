import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct ProjectLauncherView: View {
    @AppStorage(AppPreferenceKey.interfaceTextSize) private var textSize = InterfaceTextSize.standard
    @Environment(\.openWindow) private var openWindow
    @Environment(\.newDocument) private var newDocument
    @Environment(\.dismissWindow) private var dismissWindow

    @ObservedObject private var projectOpening = SingleProjectCoordinator.shared
    @ObservedObject private var navigation = ProjectLauncherNavigation.shared
    @StateObject private var recentProjects = RecentProjectStore()
    @State private var presentedError: ProjectLauncherError?

    var body: some View {
        launcherContent
        .padding(32)
        .frame(width: 560, height: 680)
        .background(EditorTheme.workspace)
        .editorAppearance()
        .background(ProjectCreationSheetPresenter(
            isPresented: navigation.isCreatingProject,
            projectCreated: openCreatedProject,
            presentationEnded: cancelProjectCreation
        ))
        .onAppear { recentProjects.refresh() }
        .onDisappear {
            navigation.showWelcome()
        }
        .onReceive(NotificationCenter.default.publisher(for: .trimatoProjectDidOpen)) { _ in
            closeLauncher()
        }
        .applicationMessage(projectOpening.presentedError ?? presentedError.map {
            ApplicationMessageDescriptor(title: $0.title, message: $0.message)
        }) {
            presentedError = nil
            projectOpening.dismissError()
        }
    }

    private var launcherContent: some View {
        VStack(spacing: 24) {
            welcome
            primaryActions
            recentProjectGroup
            Button {
                openWindow(id: "support-trimato")
            } label: {
                Text("Support Trimato…").editorFont(.body)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
    }

    private var welcome: some View {
        VStack(spacing: EditorTheme.sectionSpacing) {
            Image("TrimatoBrand")
                .resizable()
                .scaledToFit()
                .frame(width: 104, height: 104)
                .accessibilityHidden(true)

            Text("Welcome to Trimato")
                .editorFont(.largeTitle, weight: .semibold)
                .accessibilityAddTraits(.isHeader)

            Text("Create a project or continue editing.")
                .editorFont(.title3)
                .foregroundStyle(EditorTheme.secondaryText)
                .accessibilityHidden(true)
        }
    }

    private var primaryActions: some View {
        ProjectLauncherNativeActions(
            textSize: textSize,
            newProject: beginProjectCreation,
            trimClip: chooseClip,
            openProject: { _ in projectOpening.chooseProject() }
        )
        .frame(height: 34 + 17 * (textSize.scale - 1))
    }

    private func beginProjectCreation() {
        navigation.showProjectCreation()
    }

    private func cancelProjectCreation() {
        navigation.showWelcome()
    }

    private func openCreatedProject(at url: URL) {
        openProject(at: url)
    }

    private var recentProjectGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent Projects")
                .editorFont(.headline)
                .accessibilityAddTraits(.isHeader)

            GroupBox {
                ViewThatFits(in: .vertical) {
                    recentProjectRows
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        recentProjectRows
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var recentProjectRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            if recentProjects.urls.isEmpty {
                Text("No recent projects")
                    .foregroundStyle(EditorTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(recentProjects.urls, id: \.self) { url in
                    Button {
                        openProject(at: url)
                    } label: {
                        Text(ProjectLauncherRecentProjects.displayName(for: url))
                            .editorFont(.body)
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(url.deletingLastPathComponent().path)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    private func chooseClip(from parentWindow: NSWindow) {
        let panel = NSOpenPanel()
        panel.title = "Trim a Clip"
        panel.prompt = "Open"
        ClipOpenFilter.media.configure(panel)
        panel.beginSheetModal(for: parentWindow) { response in
            guard response == .OK, let url = panel.url else { return }
            guard ClipOpenFilter.media.accepts(url) else {
                presentedError = ProjectLauncherError(title: "Clip Could Not Be Opened", message: "Select a supported audio or video file.")
                return
            }
            newDocument { ProjectDocument(clip: ExternalMediaOpenRequest(url: url)) }
        }
    }

    private func openProject(at url: URL) {
        projectOpening.openDocument(at: url) { recentProjects.refresh() }
    }

    private func closeLauncher() {
        dismissWindow(id: "project-launcher")
    }
}

private struct ProjectLauncherNativeActions: NSViewRepresentable {
    @AppStorage(AppPreferenceKey.accentColor) private var accentChoice = EditorAccent.teal
    let textSize: InterfaceTextSize
    let newProject: () -> Void
    let trimClip: (NSWindow) -> Void
    let openProject: (NSWindow) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ActionStack {
        let stack = ActionStack()
        stack.owner = context.coordinator
        context.coordinator.stack = stack
        context.coordinator.configureActions(
            newProject: newProject,
            trimClip: trimClip,
            openProject: openProject
        )
        return stack
    }

    func updateNSView(_ stack: ActionStack, context: Context) {
        stack.newProjectButton.bezelColor = NSColor(named: accentChoice.assetName + "Fill")
        stack.applyTextSize(textSize)
        context.coordinator.configureActions(
            newProject: newProject,
            trimClip: trimClip,
            openProject: openProject
        )
        context.coordinator.configureDefaultButton()
    }

    static func dismantleNSView(_ stack: ActionStack, coordinator: Coordinator) {
        coordinator.stopObservingWindow()
    }

    final class Coordinator: NSObject {
        weak var stack: ActionStack?
        private var newProject: (() -> Void)?
        private var trimClip: ((NSWindow) -> Void)?
        private var openProject: ((NSWindow) -> Void)?
        private var windowObserver: NSObjectProtocol?

        func configureActions(
            newProject: @escaping () -> Void,
            trimClip: @escaping (NSWindow) -> Void,
            openProject: @escaping (NSWindow) -> Void
        ) {
            self.newProject = newProject
            self.trimClip = trimClip
            self.openProject = openProject
        }

        func configureDefaultButton() {
            guard let stack, let window = stack.window else { return }
            ProjectCreationWindowConfiguration.configureDefaultButton(stack.newProjectButton, in: window)
        }

        func observeWindow() {
            stopObservingWindow()
            guard let window = stack?.window else { return }
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.configureDefaultButton() }
            }
            Task { @MainActor [weak self] in self?.configureDefaultButton() }
        }

        func stopObservingWindow() {
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
            windowObserver = nil
        }

        @objc func newProjectPressed() { newProject?() }
        @objc func trimClipPressed() {
            guard let window = stack?.window else { return }
            trimClip?(window)
        }
        @objc func openProjectPressed() {
            guard let window = stack?.window else { return }
            openProject?(window)
        }
    }

    final class ActionStack: NSStackView {
        weak var owner: Coordinator?
        let newProjectButton = NSButton(title: "New Project", target: nil, action: nil)

        init() {
            super.init(frame: .zero)
            orientation = .horizontal
            spacing = 12
            alignment = .centerY
            distribution = .fillProportionally

            let trimClipButton = NSButton(title: "Trim a Clip", target: nil, action: nil)
            let openProjectButton = NSButton(title: "Open Project…", target: nil, action: nil)
            for button in [newProjectButton, trimClipButton, openProjectButton] {
                button.bezelStyle = .rounded
                button.controlSize = .large
                addArrangedSubview(button)
            }
            newProjectButton.keyEquivalent = "\r"
            newProjectButton.keyEquivalentModifierMask = []
            newProjectButton.identifier = NSUserInterfaceItemIdentifier("trimato.launcher.new-project")
            trimClipButton.identifier = NSUserInterfaceItemIdentifier("trimato.launcher.trim-clip")
            openProjectButton.identifier = NSUserInterfaceItemIdentifier("trimato.launcher.open-project")
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func applyTextSize(_ textSize: InterfaceTextSize) {
            let pointSize = NSFont.systemFontSize(for: .large) * textSize.scale
            for case let button as NSButton in arrangedSubviews {
                button.font = .systemFont(ofSize: pointSize)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let owner else { return }
            window?.isRestorable = false
            newProjectButton.target = owner
            newProjectButton.action = #selector(Coordinator.newProjectPressed)
            (arrangedSubviews[1] as? NSButton)?.target = owner
            (arrangedSubviews[1] as? NSButton)?.action = #selector(Coordinator.trimClipPressed)
            (arrangedSubviews[2] as? NSButton)?.target = owner
            (arrangedSubviews[2] as? NSButton)?.action = #selector(Coordinator.openProjectPressed)
            owner.observeWindow()
        }
    }
}

@MainActor
final class ProjectLauncherNavigation: ObservableObject {
    static let shared = ProjectLauncherNavigation()

    @Published private(set) var isCreatingProject = false

    func showProjectCreation(completion: @escaping () -> Void = {}) {
        SingleProjectCoordinator.prepareForReplacement { [weak self] allowed in
            if allowed {
                self?.isCreatingProject = true
                completion()
            }
        }
    }

    func showWelcome() {
        isCreatingProject = false
    }
}

extension Notification.Name {
    static let trimatoProjectDidOpen = Notification.Name("TrimatoProjectDidOpen")
}

@MainActor
final class RecentProjectStore: ObservableObject {
    @Published private(set) var urls: [URL] = []

    func refresh() {
        urls = ProjectLauncherRecentProjects.available(
            from: NSDocumentController.shared.recentDocumentURLs
        )
    }
}

nonisolated enum ProjectLauncherRecentProjects {
    static let maximumCount = 8

    static func available(
        from urls: [URL],
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)
    ) -> [URL] {
        var seen: Set<URL> = []
        var result: [URL] = []
        for url in urls {
            guard url.pathExtension.caseInsensitiveCompare("trimato") == .orderedSame,
                  fileExists(url.path),
                  seen.insert(url.standardizedFileURL).inserted else { continue }
            result.append(url)
            if result.count == maximumCount { break }
        }
        return result
    }

    static func displayName(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }
}

private struct ProjectLauncherError: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}
