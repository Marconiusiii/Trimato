import Foundation

nonisolated enum FFmpegTimelineEffectRenderer {
    @concurrent
    static func renderAudio(
        sourceURL: URL,
        segments: [SourceSegment],
        settings: AudioClipSettings,
        stereo: Bool = false,
        sourceChannels: Int = 2,
        sampleRate: Int? = nil,
        progress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let directory = try TemporaryMediaSession.directory(named: "TrimatoTimelineEffects")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        let usable = segments.filter { $0.duration.isPositive }
        guard !usable.isEmpty else { throw ProjectTimelineError.emptyIncomingClip }
		let report = try await FFmpegMediaProbe.inspect(url: sourceURL)
		guard let rate = Int(report.audioStream?.sampleRate ?? ""), rate > 0 else { throw AudioProcessingError.unsupportedFormat }
		var chains: [String] = usable.enumerated().map { index, segment in
			let window = AudioProcessingFormat.window(start: segment.sourceRange.start.seconds, length: segment.duration.seconds, rate: rate)
			return "[0:a:\(report.editingAudioIndex)]\(AudioProcessingFormat.alignedInput),\(window)[s\(index)]"
		}
        let inputs = usable.indices.map { "[s\($0)]" }.joined()
        var final = "\(inputs)concat=n=\(usable.count):v=0:a=1"
        final += ",aformat=sample_fmts=fltp"
        if let sampleRate { final += ",aresample=\(sampleRate)" }
        if let effects = audioFilter(for: settings) { final += ",\(effects)" }
        if stereo, sourceChannels == 1 { final += ",pan=stereo|c0=c0|c1=c0" }
        if stereo { final += ",aformat=sample_fmts=fltp:channel_layouts=stereo" }
        final += "[outa]"
        chains.append(final)
        let arguments = [
            "-hide_banner", "-nostdin", "-y", "-i", sourceURL.path,
            "-filter_complex", chains.joined(separator: ";"),
            "-map", "[outa]", "-vn", "-sn", "-dn",
            "-c:a", "pcm_f32le", "-progress", "pipe:1", "-nostats", outputURL.path,
        ]
        do {
            _ = try await FFmpegRunner.run(
                tool: .ffmpeg,
                arguments: arguments,
                progress: progress,
                expectedDuration: usable.reduce(0) { $0 + $1.duration.seconds }
            )
            try Task.checkCancellation()
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    @concurrent
    static func renderVideoTransition(
        leadingURL: URL,
        trailingURL: URL,
        leadingClip: TimelineClip,
        trailingClip: TimelineClip,
        type: VideoTransitionType,
        ease: VideoTransitionEase = .linear,
        duration: ProjectTime,
        width: Int,
        height: Int,
        frameRate: Double,
        leadingIsGenerator: Bool = false,
        trailingIsGenerator: Bool = false,
        progress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard let leadingEnd = leadingClip.segments.last?.sourceRange.end,
              let trailingStart = trailingClip.segments.first?.sourceRange.start else {
            throw ProjectTimelineError.transitionNotAvailable("The transition media is no longer available.")
        }
        let half = duration.seconds / 2
        let directory = try TemporaryMediaSession.directory(named: "TrimatoTimelineEffects")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        let leadingReport = try await FFmpegMediaProbe.inspect(url: leadingURL)
        let trailingReport = try await FFmpegMediaProbe.inspect(url: trailingURL)
        let isHDR = leadingReport.isHDR || trailingReport.isHDR
        var leadingURL = leadingURL
        var trailingURL = trailingURL
        var colorConversions: [URL] = []
        defer { for url in colorConversions { try? FileManager.default.removeItem(at: url) } }
        if isHDR {
            for (index, report) in [leadingReport, trailingReport].enumerated() where report.videoStream?.colorTransfer != "arib-std-b67" {
                let converted = try await HDRVideoRenderer.render(source: index == 0 ? leadingURL : trailingURL)
                colorConversions.append(converted)
                if index == 0 { leadingURL = converted } else { trailingURL = converted }
            }
        }
        let hasAlpha = leadingReport.hasAlpha || trailingReport.hasAlpha
        var graph: String
        if type == .fadeOutIn || type == .fadeThroughWhite {
            graph = videoFadeOutInGraph(
                leadingStart: leadingIsGenerator ? 0 : max(leadingEnd.seconds - half, 0),
                trailingStart: trailingIsGenerator ? 0 : trailingStart.seconds,
                duration: duration.seconds,
                width: width,
                height: height,
                frameRate: frameRate,
                hasAlpha: hasAlpha, fadeColor: type == .fadeThroughWhite ? "white" : "black"
            )
        } else if let transitionName = videoTransitionName(type) {
            graph = videoTransitionGraph(
                leadingStart: leadingIsGenerator ? 0 : max(leadingEnd.seconds - half, 0),
                trailingStart: trailingIsGenerator ? 0 : max(trailingStart.seconds - half, 0),
                type: transitionName,
                ease: type.supportsEasing ? ease : .linear,
                duration: duration.seconds,
                width: width,
                height: height,
                frameRate: frameRate,
                hasAlpha: hasAlpha
            )
        } else {
            throw ProjectTimelineError.transitionNotAvailable("The transition media is no longer available.")
        }
        if isHDR {
            graph = graph.replacingOccurrences(of: "format=yuv444p", with: "format=yuv444p16le")
                .replacingOccurrences(of: "format=yuva444p", with: "format=yuva444p16le")
                .replacingOccurrences(of: "[outv]", with: ",setparams=range=limited:color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc[outv]")
        }
        var arguments = ["-hide_banner", "-nostdin", "-y"]
        if leadingReport.hasAlpha, leadingReport.videoStream?.codecName == "prores" { arguments += ["-alpha_mode", "premultiplied"] }
        if leadingIsGenerator { arguments += ["-stream_loop", "-1"] }
        arguments += ["-i", leadingURL.path]
        if trailingReport.hasAlpha, trailingReport.videoStream?.codecName == "prores" { arguments += ["-alpha_mode", "premultiplied"] }
        if trailingIsGenerator { arguments += ["-stream_loop", "-1"] }
        arguments += ["-i", trailingURL.path,
            "-filter_complex", graph, "-map", "[outv]", "-an", "-sn", "-dn",
            "-c:v", "prores_ks", "-profile:v", hasAlpha ? "4" : "3", "-pix_fmt", hasAlpha ? "yuva444p10le" : "yuv422p10le",
            "-alpha_mode", hasAlpha ? "premultiplied" : "unknown",
            "-video_track_timescale", "60000", "-t", number(duration.seconds),
            "-progress", "pipe:1", "-nostats", outputURL.path,
        ]
        if isHDR {
            arguments.insert(contentsOf: ["-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc"], at: arguments.count - 1)
        }
        do {
            _ = try await FFmpegRunner.run(
                tool: .ffmpeg,
                arguments: arguments,
                progress: progress,
                expectedDuration: duration.seconds
            )
            try Task.checkCancellation()
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    @concurrent
    static func renderAudioTransition(
        leadingURL: URL,
        trailingURL: URL,
        leadingClip: TimelineClip,
        trailingClip: TimelineClip,
        type: AudioTransitionType,
        duration: ProjectTime,
        curve: AudioCrossFadeCurve = .linear,
        muteLeading: Bool = false,
        muteTrailing: Bool = false,
        sampleRate: Int? = nil,
        leadingIsGenerator: Bool = false,
        trailingIsGenerator: Bool = false,
        progress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard let leadingEnd = leadingClip.segments.last?.sourceRange.end,
              let trailingStart = trailingClip.segments.first?.sourceRange.start else {
            throw ProjectTimelineError.transitionNotAvailable("The transition media is no longer available.")
        }
        let half = duration.seconds / 2
        let leadingReport = try await FFmpegMediaProbe.inspect(url: leadingURL)
        let trailingReport = try await FFmpegMediaProbe.inspect(url: trailingURL)
        let sources = [leadingReport.audioStream, trailingReport.audioStream].compactMap { $0 }.map {
            AudioProcessingFormat(sampleRate: Double($0.sampleRate ?? "") ?? 0, channels: $0.channels ?? 0)
        }
        let selected = try AudioProcessingFormat.select(sources, stereoMix: sampleRate != nil)
        let audioFormat = AudioTransitionFormat(sampleRate: sampleRate ?? Int(selected.sampleRate),
                                                channelLayout: selected.channels == 1 ? "mono" : "stereo")
        var graph: String
        if type == .fadeOutIn {
            graph = audioFadeOutInGraph(
                leadingStart: leadingIsGenerator ? 0 : max(leadingEnd.seconds - half, 0),
                trailingStart: trailingIsGenerator ? 0 : trailingStart.seconds,
                duration: duration.seconds,
                leadingSettings: leadingClip.audioSettings,
                trailingSettings: trailingClip.audioSettings,
                format: audioFormat
            )
        } else {
            graph = audioCrossFadeGraph(
                leadingStart: leadingIsGenerator ? 0 : max(leadingEnd.seconds - half, 0),
                trailingStart: trailingIsGenerator ? 0 : max(trailingStart.seconds - half, 0),
                duration: duration.seconds,
                leadingSettings: leadingClip.audioSettings,
                trailingSettings: trailingClip.audioSettings,
                format: audioFormat,
                curve: curve
            )
        }
        if selected.channels == 2 {
            // Duplicate mono at unity gain, matching the project mixer and voice metering.
            for (index, report) in [leadingReport, trailingReport].enumerated() where report.audioStream?.channels == 1 {
                graph = graph.replacingOccurrences(of: "[\(index):a:0]", with: "[\(index):a:0]pan=stereo|c0=c0|c1=c0,")
            }
        }
		for (index, report) in [leadingReport, trailingReport].enumerated() {
			graph = graph.replacingOccurrences(of: "[\(index):a:0]", with: "[\(index):a:\(report.editingAudioIndex)]")
		}
        if muteLeading { graph = graph.replacingOccurrences(of: "[a0];", with: ",volume=0[a0];") }
        if muteTrailing { graph = graph.replacingOccurrences(of: "[a1];", with: ",volume=0[a1];") }
        let directory = try TemporaryMediaSession.directory(named: "TrimatoTimelineEffects")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        var arguments = ["-hide_banner", "-nostdin", "-y"]
        if leadingIsGenerator { arguments += ["-stream_loop", "-1"] }
        arguments += ["-i", leadingURL.path]
        if trailingIsGenerator { arguments += ["-stream_loop", "-1"] }
        arguments += ["-i", trailingURL.path,
            "-filter_complex", graph, "-map", "[outa]", "-vn", "-sn", "-dn",
            "-c:a", "pcm_f32le", "-t", number(duration.seconds),
            "-progress", "pipe:1", "-nostats", outputURL.path,
        ]
        do {
            _ = try await FFmpegRunner.run(
                tool: .ffmpeg,
                arguments: arguments,
                progress: progress,
                expectedDuration: duration.seconds
            )
            try Task.checkCancellation()
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    static func videoTransitionGraph(
        leadingStart: Double,
        trailingStart: Double,
        type: String,
        ease: VideoTransitionEase = .linear,
        duration: Double,
        width: Int,
        height: Int,
        frameRate: Double,
        hasAlpha: Bool = false
    ) -> String {
        let normalized = "fps=\(frameRateExpression(frameRate)),settb=AVTB,setpts=PTS-STARTPTS," +
            (hasAlpha ? "format=yuva444p," : "") +
            "scale=\(width):\(height):force_original_aspect_ratio=decrease," +
            "pad=\(width):\(height):(ow-iw)/2:(oh-ih)/2:\(hasAlpha ? "black@0" : "black"),setsar=1,format=\(hasAlpha ? "yuva444p" : "yuv444p")"
        let transition: String
        if ease != .linear, let expression = videoTransitionExpression(type: type, ease: ease) {
            transition = "custom:expr='\(expression)'"
        } else {
            transition = type
        }
        let association = hasAlpha ? ",premultiply=inplace=1" : ""
        let restore = hasAlpha ? "unpremultiply=inplace=1," : ""
        return "[0:v:0]trim=start=\(number(leadingStart)):duration=\(number(duration)),\(normalized)\(association)[v0];" +
            "[1:v:0]trim=start=\(number(trailingStart)):duration=\(number(duration)),\(normalized)\(association)[v1];" +
            "[v0][v1]xfade=transition=\(transition):duration=\(number(duration)):offset=0," +
            "\(restore)trim=duration=\(number(duration)),setpts=PTS-STARTPTS[outv]"
    }

    // Reparameterize spatial movement, keeping both source streams at their original timestamps.
    // Geometry follows FFmpeg xfade's named effects; P is the remaining outgoing progress.
    // https://github.com/FFmpeg/FFmpeg/blob/master/libavfilter/vf_xfade.c
    // Avoid expression registers (st/ld): xfade evaluates pixels on multiple threads.
    static func videoTransitionExpression(type: String, ease: VideoTransitionEase) -> String? {
        let p = ease.remainingProgressExpression
        let body: String
        switch type {
        case "wipeleft": body = "if(gt(X,floor(W*\(p))),B,A)"
        case "wiperight": body = "if(gt(X,floor(W*(1-\(p)))),A,B)"
        case "wipeup": body = "if(gt(Y,floor(H*\(p))),B,A)"
        case "wipedown": body = "if(gt(Y,floor(H*(1-\(p)))),A,B)"
        case "circleopen", "circleclose":
            let phase = type == "circleopen" ? p : "(1-\(p))"
            let radius = "hypot(X-floor(W/2),Y-floor(H/2))/hypot(floor(W/2),floor(H/2))"
            let ramp = "clip(\(radius)+(\(phase)-0.5)*3,0,1)"
            let weight = "(\(ramp)*\(ramp)*(3-2*\(ramp)))"
            body = type == "circleopen" ? "B+(A-B)*\(weight)" : "A+(B-A)*\(weight)"
        case "slideleft", "slideright", "slideup", "slidedown",
             "coverleft", "coverright", "coverup", "coverdown",
             "revealleft", "revealright", "revealup", "revealdown":
            let horizontal = type.hasSuffix("left") || type.hasSuffix("right")
            let negative = type.hasSuffix("left") || type.hasSuffix("up")
            let coordinate = horizontal ? "X" : "Y"
            let length = horizontal ? "W" : "H"
            let shifted = "(\(coordinate)\(negative ? "-" : "+")floor(\(p)*\(length)))"
            let wrapped = "mod(\(shifted)+\(length),\(length))"
            let x = horizontal ? wrapped : "X"
            let y = horizontal ? "Y" : wrapped
            let outgoing = type.hasPrefix("cover") ? "A" : transitionSample("a", x: x, y: y)
            let incoming = type.hasPrefix("reveal") ? "B" : transitionSample("b", x: x, y: y)
            body = "if(between(\(shifted),0,\(length)-1),\(incoming),\(outgoing))"
        default: return nil
        }
        return "if(gte(P,1),A,if(lte(P,0),B,\(body)))"
    }

    private static func transitionSample(_ source: String, x: String, y: String) -> String {
        "if(eq(PLANE,0),\(source)0(\(x),\(y))," +
        "if(eq(PLANE,1),\(source)1(\(x),\(y))," +
        "if(eq(PLANE,2),\(source)2(\(x),\(y)),\(source)3(\(x),\(y)))))"
    }

    static func videoFadeOutInGraph(
        leadingStart: Double,
        trailingStart: Double,
        duration: Double,
        width: Int,
        height: Int,
        frameRate: Double,
        hasAlpha: Bool = false,
        fadeColor: String = "black"
    ) -> String {
        let half = duration / 2
        let normalized = "fps=\(frameRateExpression(frameRate)),settb=AVTB,setpts=PTS-STARTPTS," +
            (hasAlpha ? "format=yuva444p," : "") +
            "scale=\(width):\(height):force_original_aspect_ratio=decrease," +
            "pad=\(width):\(height):(ow-iw)/2:(oh-ih)/2:\(hasAlpha ? "black@0" : "black"),setsar=1,format=\(hasAlpha ? "yuva444p:alpha_modes=straight" : "yuv444p")"
        // White must be opaque at the edit, including for transparent sources.
        let whiteAlphaOut = hasAlpha && fadeColor == "white"
            ? ",lut=a=negval,fade=t=out:st=0:d=\(number(half)):alpha=1,lut=a=negval" : ""
        let whiteAlphaIn = hasAlpha && fadeColor == "white"
            ? ",lut=a=negval,fade=t=in:st=0:d=\(number(half)):alpha=1,lut=a=negval" : ""
        return "[0:v:0]trim=start=\(number(leadingStart)):duration=\(number(half)),\(normalized)," +
            "fade=t=out:st=0:d=\(number(half)):color=\(fadeColor)\(hasAlpha && fadeColor == "black" ? ":alpha=1" : "")\(whiteAlphaOut)[v0];" +
            "[1:v:0]trim=start=\(number(trailingStart)):duration=\(number(half)),\(normalized)," +
            "fade=t=in:st=0:d=\(number(half)):color=\(fadeColor)\(hasAlpha && fadeColor == "black" ? ":alpha=1" : "")\(whiteAlphaIn)[v1];" +
            "[v0][v1]concat=n=2:v=1:a=0,trim=duration=\(number(duration))," +
            "setpts=PTS-STARTPTS[outv]"
    }

    static func audioCrossFadeGraph(
        leadingStart: Double,
        trailingStart: Double,
        duration: Double,
        leadingSettings: AudioClipSettings,
        trailingSettings: AudioClipSettings,
        format: AudioTransitionFormat = .unspecified,
        curve: AudioCrossFadeCurve = .linear
    ) -> String {
        let leadingEffects = audioFilter(for: leadingSettings).map { ",\($0)" } ?? ""
        let trailingEffects = audioFilter(for: trailingSettings).map { ",\($0)" } ?? ""
        let leadingWindow = audioTransitionWindow(
            start: leadingStart,
            duration: duration,
            format: format
        )
        let trailingWindow = audioTransitionWindow(
            start: trailingStart,
            duration: duration,
            format: format
        )
        let exactOutput = exactAudioLengthFilter(duration: duration, sampleRate: format.sampleRate)
        return "[0:a:0]\(leadingWindow)" +
            "\(leadingEffects)[a0];" +
            "[1:a:0]\(trailingWindow)" +
            "\(trailingEffects)[a1];" +
            "[a0][a1]acrossfade=d=\(number(duration)):o=1:" +
            "c1=\(curve.ffmpegName):c2=\(curve.ffmpegName)," +
            "\(exactOutput),asetpts=PTS-STARTPTS[outa]"
    }

    static func audioFadeOutInGraph(
        leadingStart: Double,
        trailingStart: Double,
        duration: Double,
        leadingSettings: AudioClipSettings,
        trailingSettings: AudioClipSettings,
        format: AudioTransitionFormat = .unspecified
    ) -> String {
        let half = duration / 2
        let leadingEffects = audioFilter(for: leadingSettings).map { ",\($0)" } ?? ""
        let trailingEffects = audioFilter(for: trailingSettings).map { ",\($0)" } ?? ""
		let first = audioTransitionWindow(start: leadingStart, duration: half, format: format)
		let second = audioTransitionWindow(start: trailingStart, duration: half, format: format)
		return "[0:a:0]\(first)" +
            "\(leadingEffects),afade=t=out:st=0:d=\(number(half))[a0];" +
			"[1:a:0]\(second)" +
            "\(trailingEffects),afade=t=in:st=0:d=\(number(half))[a1];" +
            "[a0][a1]concat=n=2:v=0:a=1,atrim=duration=\(number(duration))," +
            "asetpts=PTS-STARTPTS[outa]"
    }

    nonisolated static func audioFilter(for settings: AudioClipSettings) -> String? {
        var filters: [String] = []
        if settings.gainDecibels != 0 {
            filters.append("volume=\(number(settings.gainDecibels))dB")
        }
        if settings.lowGainDecibels != 0 {
            filters.append("equalizer=f=100:t=q:w=0.7:g=\(number(settings.lowGainDecibels))")
        }
        if settings.midGainDecibels != 0 {
            filters.append("equalizer=f=1000:t=q:w=1:g=\(number(settings.midGainDecibels))")
        }
        if settings.highGainDecibels != 0 {
            filters.append("equalizer=f=8000:t=q:w=0.7:g=\(number(settings.highGainDecibels))")
        }
        if settings.highPassEnabled {
            filters.append("highpass=f=\(number(settings.highPassFrequency))")
        }
        if settings.lowPassEnabled {
            filters.append("lowpass=f=\(number(settings.lowPassFrequency))")
        }
        return filters.isEmpty ? nil : filters.joined(separator: ",")
    }

    static func videoTransitionName(_ type: VideoTransitionType) -> String? {
        switch type {
        case .fade, .fadeOutIn, .fadeThroughWhite: nil
        case .crossDissolve: "fade"
        case .wipeLeft: "wipeleft"
        case .wipeRight: "wiperight"
        case .wipeUp: "wipeup"
        case .wipeDown: "wipedown"
        case .slideLeft: "slideleft"
        case .slideRight: "slideright"
        case .slideUp: "slideup"
        case .slideDown: "slidedown"
        case .coverLeft: "coverleft"
        case .coverRight: "coverright"
        case .coverUp: "coverup"
        case .coverDown: "coverdown"
        case .revealLeft: "revealleft"
        case .revealRight: "revealright"
        case .revealUp: "revealup"
        case .revealDown: "revealdown"
        case .circleOpen: "circleopen"
        case .circleClose: "circleclose"
        case .pixelDissolve: "dissolve"

        }
    }

    static func fadeFilter(edge: TimelineTransitionEdge, duration: ProjectTime, clipDuration: ProjectTime, audio: Bool) -> String {
        let type = edge == .intro ? "in" : "out"
        let start = edge == .intro ? 0 : max(clipDuration.seconds - duration.seconds, 0)
        return "\(audio ? "afade" : "fade")=t=\(type):st=\(number(start)):d=\(number(duration.seconds))"
    }

    static func crossFilter(kind: TimelineTransitionKind, duration: ProjectTime, offset: ProjectTime) -> String {
        switch kind {
        case .video(let type):
            return "xfade=transition=\(videoTransitionName(type) ?? "fade"):duration=\(number(duration.seconds)):offset=\(number(offset.seconds))"
        case .audio:
            return "acrossfade=d=\(number(duration.seconds)):o=1:c1=tri:c2=tri"
        }
    }

    private static func audioTransitionWindow(
        start: Double,
        duration: Double,
        format: AudioTransitionFormat
    ) -> String {
        guard let sampleRate = format.sampleRate else {
            return "atrim=start=\(number(start)):duration=\(number(duration))," +
                "asetpts=PTS-STARTPTS\(format.filterSuffix)"
        }
        let startSample = sampleCount(seconds: start, sampleRate: sampleRate)
        let durationSamples = max(sampleCount(seconds: duration, sampleRate: sampleRate), 1)
        let endSample = startSample + durationSamples
        return "aresample=\(sampleRate):" + AudioProcessingFormat.alignment +
            format.constraintsSuffix +
            ",atrim=start_sample=\(startSample):end_sample=\(endSample)," +
            "asetpts=PTS-STARTPTS,apad=whole_len=\(durationSamples)," +
            "atrim=end_sample=\(durationSamples),asetpts=PTS-STARTPTS"
    }

    private static func exactAudioLengthFilter(duration: Double, sampleRate: Int?) -> String {
        guard let sampleRate else { return "atrim=duration=\(number(duration))" }
        let durationSamples = max(sampleCount(seconds: duration, sampleRate: sampleRate), 1)
        return "apad=whole_len=\(durationSamples),atrim=end_sample=\(durationSamples)"
    }

    private static func sampleCount(seconds: Double, sampleRate: Int) -> Int64 {
        Int64((max(seconds, 0) * Double(sampleRate)).rounded(.toNearestOrAwayFromZero))
    }

    static func frameRateExpression(_ frameRate: Double) -> String {
        let stable = ProjectFormat.stableFrameRate(frameRate)
        if abs(stable - (24_000.0 / 1_001.0)) < 0.000_001 { return "24000/1001" }
        if abs(stable - (30_000.0 / 1_001.0)) < 0.000_001 { return "30000/1001" }
        if abs(stable - (60_000.0 / 1_001.0)) < 0.000_001 { return "60000/1001" }
        return number(stable)
    }

    nonisolated private static func number(_ value: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
            .replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
    }
}

nonisolated enum AudioCrossFadeCurve: String, Codable, CaseIterable, Identifiable, Sendable {
    case linear
    case equalPower

    var id: String { rawValue }
    var title: String { self == .linear ? "Linear" : "Equal Power" }

    var ffmpegName: String {
        switch self {
        case .linear: "tri"
        case .equalPower: "qsin"
        }
    }
}

nonisolated struct AudioTransitionFormat: Equatable {
    let sampleRate: Int?
    let channelLayout: String?

    static let unspecified = AudioTransitionFormat(sampleRate: nil, channelLayout: nil)

    init(sampleRate: Int?, channelLayout: String?) {
        self.sampleRate = sampleRate
        self.channelLayout = channelLayout
    }

    init(
        reference: FFmpegMediaProbe.Report.Stream?,
        leading: FFmpegMediaProbe.Report.Stream?,
        trailing: FFmpegMediaProbe.Report.Stream?
    ) {
        sampleRate = Self.validSampleRate(reference?.sampleRate)
            ?? Self.validSampleRate(leading?.sampleRate)
            ?? Self.validSampleRate(trailing?.sampleRate)
        channelLayout = Self.validChannelLayout(reference?.channelLayout)
            ?? Self.channelLayout(for: reference?.channels)
            ?? Self.validChannelLayout(leading?.channelLayout)
            ?? Self.channelLayout(for: leading?.channels)
            ?? Self.validChannelLayout(trailing?.channelLayout)
            ?? Self.channelLayout(for: trailing?.channels)
    }

    var filterSuffix: String {
        var filters: [String] = []
        if let sampleRate {
            filters.append("aresample=\(sampleRate)")
        }
        var constraints: [String] = ["sample_fmts=fltp"]
        if let sampleRate {
            constraints.append("sample_rates=\(sampleRate)")
        }
        if let channelLayout {
            constraints.append("channel_layouts=\(channelLayout)")
        }
        if !constraints.isEmpty {
            filters.append("aformat=\(constraints.joined(separator: ":"))")
        }
        return filters.isEmpty ? "" : "," + filters.joined(separator: ",")
    }

    var constraintsSuffix: String {
        var constraints: [String] = ["sample_fmts=fltp"]
        if let sampleRate {
            constraints.append("sample_rates=\(sampleRate)")
        }
        if let channelLayout {
            constraints.append("channel_layouts=\(channelLayout)")
        }
        return constraints.isEmpty ? "" : ",aformat=\(constraints.joined(separator: ":"))"
    }

    private static func validSampleRate(_ value: String?) -> Int? {
        guard let value, let rate = Int(value), rate > 0 else { return nil }
        return rate
    }

    private static func validChannelLayout(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value != "unknown" else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._()+-"))
        guard value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return value
    }

    private static func channelLayout(for channels: Int?) -> String? {
        switch channels {
        case 1: "mono"
        case 2: "stereo"
        default: nil
        }
    }
}
