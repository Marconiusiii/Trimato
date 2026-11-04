import AppKit
import AVFoundation
import Foundation
import SwiftUI
import Testing
@testable import Trimato

@Suite("Create project from clip", .serialized)
struct StandaloneClipProjectTests {
    @MainActor
    @Test func cancellingFirstSavePreservesEditsForTheNextSave() async throws {
        let source = try AudioEditorRevisionTests().fixture(duration: 2) { _ in 0.2 }
        defer { try? FileManager.default.removeItem(at: source) }
        let seed = ProjectDocument(clip: ExternalMediaOpenRequest(url: source))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).trimato")
        defer { try? FileManager.default.removeItem(at: url) }
        try ProjectDocument.packageWrapper(for: seed.project).write(to: url, options: .atomic, originalContentsURL: nil)
        let native = try NSDocumentController.shared.duplicateDocument(withContentsOf: url, copying: true, displayName: "Clip")
        defer { native.close() }
        if native.windowControllers.isEmpty { native.makeWindowControllers() }
        native.showWindows()
        let window = try #require(native.windowControllers.first?.window)
        for _ in 0..<500 where StandaloneClipCommandContext.active(for: window)?.viewModel?.hasMedia != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        let context = try #require(StandaloneClipCommandContext.active(for: window))
        let model = try #require(context.viewModel)
        let saves = try #require(context.saveCoordinator)
        try #require(native.fileURL == nil)
        model.setInMarker(at: ProjectTime(seconds: 0.5).cmTime)
        context.close()
        for _ in 0..<200 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(saves.isConfirmingClose)
        saves.chooseCloseDecision(.save)
        for _ in 0..<500 where !(window.attachedSheet is NSSavePanel) { try await Task.sleep(for: .milliseconds(10)) }
        let panel = try #require(window.attachedSheet as? NSSavePanel)
        panel.cancel(nil)
        for _ in 0..<500 where saves.isResolvingClose || window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(window.isVisible && saves.hasUnsavedChanges)
        #expect(saves.presentedError == nil)
        #expect(model.inMarker == ProjectTime(seconds: 0.5).cmTime)
        // AppKit owns the Save panel's destination picker in a separate process.
        // Exercise the native document write at a known temporary destination.
        let destination = url.deletingLastPathComponent().appendingPathComponent("\(UUID()).trimato")
        defer { try? FileManager.default.removeItem(at: destination) }
        try await native.save(to: destination, ofType: try #require(native.fileType), for: .saveAsOperation)
        #expect(native.fileURL?.standardizedFileURL.path == destination.standardizedFileURL.path)
        let stored = try ProjectDocument.decodeProject(from: FileWrapper(url: destination))
        #expect(stored.cuttingBoard?.inPoint == ProjectTime(seconds: 0.5))
    }

    @MainActor
    @Test(arguments: [false, true])
    func savedEditReopensInCuttingBoard(video: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = folder.appendingPathComponent(video ? "Take.mov" : "Take.wav")
        var args = ["-hide_banner", "-nostdin", "-y", "-f", "lavfi", "-i",
            "aevalsrc=if(between(t\\,1\\,3)\\,0\\,0.2*sin(440*2*PI*t)):s=48000:d=4"]
        if video { args += ["-f", "lavfi", "-i", "color=c=blue:s=160x90:r=30:d=4", "-c:v", "prores_ks"] }
        _ = try await FFmpegRunner.run(tool: .ffmpeg, arguments: args + ["-c:a", "pcm_s16le", media.path])

        let seed = ProjectDocument(clip: ExternalMediaOpenRequest(url: media))
        var effect = ClipFilter(kind: video ? .brightnessContrast : .tone)
        effect.values[video ? "brightness" : "low"] = video ? 0.2 : 4
        seed.project.cuttingBoard?.effects = [effect]
        let url = folder.appendingPathComponent("Saved take.trimato")
        try ProjectDocument.packageWrapper(for: seed.project).write(to: url, options: .atomic, originalContentsURL: nil)

        func open() async throws -> (NSDocument, StandaloneClipCommandContext, VideoPlayerViewModel) {
            let (native, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
            for _ in 0..<1000 {
                if let window = native.windowControllers.first?.window,
                   let context = StandaloneClipCommandContext.active(for: window),
                   let model = context.viewModel, model.hasMedia, model.preparePlayback != nil,
                   model.preparePlayback?() == true {
                    return (native, context, model)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            native.close()
            throw CocoaError(.fileReadUnknown)
        }

        let (native, context, model) = try await open()
        defer { native.close() }
        let coordinator = try #require(context.saveCoordinator)
        #expect(!coordinator.hasUnsavedChanges)
        let review = try await ClipPauseReview.find(in: model, markedOnly: false, settings: SilenceTrimSettings())
        try #require(review.analysis.pauses.count == 1)
        let edit = try review.analysis.edit(including: [0], scope: .linkedTracks)
        let undo = try #require(native.undoManager)
        try await review.apply(edit, to: model, undoManager: undo)
        let window = try #require(coordinator.attachedWindow)
        func escape(in window: NSWindow) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            window.sendEvent(event)
        }
        try escape(in: window)
        for _ in 0..<200 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(window.attachedSheet != nil && coordinator.isConfirmingClose)
        try escape(in: try #require(window.attachedSheet))
        for _ in 0..<200 where coordinator.isResolvingClose { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<200 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(window.attachedSheet == nil && !coordinator.isResolvingClose && window.isVisible)
        #expect(undo.canUndo)
        let cuts = model.projectSourceSegments.map(\.sourceRange)
        try #require(cuts.count == 2)
        undo.undo()
        context.captureEdits?()
        #expect(model.duration == 4)
        #expect(!coordinator.hasUnsavedChanges)
        undo.redo()
        context.captureEdits?()
        #expect(model.projectSourceSegments.map(\.sourceRange) == cuts && coordinator.hasUnsavedChanges)
        model.setInMarker(at: ProjectTime(seconds: 0.25).cmTime)
        model.setOutMarker(at: ProjectTime(seconds: 1.5).cmTime)
        context.captureEdits?()
        #expect(coordinator.hasUnsavedChanges)
        for _ in 0..<500 where model.preparePlayback?() != true { try await Task.sleep(for: .milliseconds(10)) }
        let selected = CMTimeRange(start: try #require(model.inMarker), end: try #require(model.outMarker))
        let source = MediaSource.native(url: media, asset: AVURLAsset(url: media), contentType: video ? .quickTimeMovie : .wav,
            mode: .nativePlaybackMP4Export, hasVideo: video, hasAudio: true)
        let export = model.clipExportInput(source: source, timeline: try #require(model.editTimeline), range: selected)
        try await FFmpegClipExporter.export(sourceURL: export.source.originalURL, sourceRanges: export.ranges,
            hasAudio: true, format: video ? .h264MP4 : .wav, to: folder.appendingPathComponent(video ? "export.mp4" : "export.wav"),
            audioMode: .highQualityStereo, progress: { _ in })
        #expect(coordinator.hasUnsavedChanges)
        context.save()
        for _ in 0..<500 where coordinator.hasUnsavedChanges { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!coordinator.hasUnsavedChanges)
        let saved = try #require(ProjectDocument.decodeProject(from: FileWrapper(url: url)).cuttingBoard)
        #expect(saved.segments == cuts)
        #expect(saved.effects == [effect])
        #expect(saved.inPoint == ProjectTime(seconds: 0.25))
        #expect(saved.outPoint == ProjectTime(seconds: 1.5))
        native.close()
        let (again, reopenedContext, reopened) = try await open()
        defer { again.close() }
        #expect(reopened.projectSourceSegments.map(\.sourceRange) == cuts)
        #expect(reopened.inMarker == saved.inPoint?.cmTime && reopened.outMarker == saved.outPoint?.cmTime)
        reopened.clearIn()
        let second = try #require(reopenedContext.saveCoordinator)
        let secondWindow = try #require(second.attachedWindow)
        secondWindow.performClose(nil)
        for _ in 0..<200 where secondWindow.attachedSheet == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(secondWindow.attachedSheet != nil)
        try #require(second.isConfirmingClose)
        second.chooseCloseDecision(.discard)
        for _ in 0..<500 where again.windowControllers.first?.window?.isVisible == true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!secondWindow.isVisible)
        #expect(try ProjectDocument.decodeProject(from: FileWrapper(url: url)).cuttingBoard == saved)
    }

    @MainActor
    @Test func currentSelectionBecomesTheFirstTimelineClip() throws {
        let sourceEdit = [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 1),
            duration: ProjectTime(seconds: 8)
        ))]
        let selection = [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 3),
            duration: ProjectTime(seconds: 4)
        ))]
        var asset = fixtureAsset(name: "Interview", duration: 10)
        asset.naturalWidth = 3_840
        asset.naturalHeight = 2_160
        asset.frameRate = 24
        asset.sourceEdit = sourceEdit

        let project = try StandaloneClipProjectBuilder.build(
            asset: asset,
            timelineSegments: selection
        )

        #expect(project.media.count == 1)
        #expect(project.media[0].sourceEdit == sourceEdit)
        #expect(project.primaryTimeline.count == 1)
        #expect(project.primaryTimeline[0].segments == selection)
        #expect(project.duration == ProjectTime(seconds: 4))
        #expect(project.format.width == 3_840)
        #expect(project.format.height == 2_160)
        #expect(project.format.frameRate == 24)
    }

    @MainActor
    @Test func audioOnlySelectionCreatesAnUnresolvedAudioFirstProject() throws {
        var asset = fixtureAsset(name: "Narration", duration: 12)
        asset.naturalWidth = nil
        asset.naturalHeight = nil
        asset.frameRate = nil
        asset.hasAudio = true
        let selection = [SourceSegment(sourceRange: ProjectTimeRange(
            start: ProjectTime(seconds: 2),
            duration: ProjectTime(seconds: 5)
        ))]

        let project = try StandaloneClipProjectBuilder.build(
            asset: asset,
            timelineSegments: selection
        )

        #expect(project.primaryTimeline.count == 1)
        #expect(project.duration == ProjectTime(seconds: 5))
        #expect(project.hasTimelineAudio)
        #expect(!project.hasTimelineVideo)
        #expect(!project.format.isResolved)
    }
}
