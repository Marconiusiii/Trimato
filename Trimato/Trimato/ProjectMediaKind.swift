import Foundation

nonisolated enum ProjectMediaKind: String, CaseIterable {
    case video = "Video", image = "Image", audio = "Audio", text = "Generated Text"
    case black = "Generated Black", color = "Generated Color", gradient = "Generated Gradient", silence = "Generated Silence"
    case caption = "Caption", transcript = "Descriptive Transcript", audioDescription = "Audio Description", voice = "Voice Over"
    var symbol: String {
        switch self {
        case .video: "film"
        case .image: "photo"
        case .audio: "waveform"
        case .text: "textformat"
        case .black, .color: "square.fill"
        case .gradient: "rectangle.lefthalf.filled"
        case .silence: "speaker.slash"
        case .caption: "captions.bubble"
        case .transcript: "doc.text"
        case .audioDescription, .voice: "mic"
        }
    }
}
extension MediaAssetRecord {
    var mediaKind: ProjectMediaKind {
        if image != nil { return .image }
        if let generator {
            switch generator.kind {
            case .black: return .black
            case .solidColor: return .color
            case .gradient: return .gradient
            case .silence: return .silence
            case .text: return .text
            }
        }
        if let recordingPurpose {
            switch recordingPurpose {
            case .audioDescription: return .audioDescription
            case .voiceOver: return .voice
            case .descriptionTranscript: return .transcript
            }
        }
        return hasVideo ? .video : .audio
    }
}
