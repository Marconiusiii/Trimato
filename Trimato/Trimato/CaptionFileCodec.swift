import Foundation

nonisolated enum CaptionFileCodec {
	struct Issue: Identifiable, Sendable {
		let id = UUID()
		let number: Int
		let start: ProjectTime?
		let end: ProjectTime?
		let identifier: String?
		let settings: String?
		let message: String
		let text: String
	}

	struct Import: Sendable {
		var cues: [CaptionCue] = []
		var issues: [Issue] = []
	}

	static func decode(data: Data, format: CaptionFileFormat) throws -> [CaptionCue] {
		let result = try read(data: data, format: format)
		if result.cues.isEmpty { throw CaptionFileError.noCues }
		return result.cues
	}

	static func read(data: Data, format: CaptionFileFormat, limit: ProjectTime? = nil) throws -> Import {
		guard let source = decodedString(data) else { throw CaptionFileError.unreadableText }
		let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
			.replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\u{feff}", with: "")
		var blocks = splitBlocks(normalized)
		let vtt = format == .webVTT
		if vtt {
			guard let header = blocks.first?.components(separatedBy: "\n").first,
				header == "WEBVTT" || header.hasPrefix("WEBVTT ") || header.hasPrefix("WEBVTT\t") else {
				throw CaptionFileError.malformedCue(1, "The WEBVTT header is missing.")
			}
			blocks.removeFirst()
		}
		var result = Import()
		var number = 0
		var pending: [(number: Int, cue: CaptionCue)] = []
		func flushPending() {
			for item in pending {
				result.issues.append(Issue(number: item.number, start: item.cue.start, end: item.cue.end,
					identifier: item.cue.identifier, settings: item.cue.webVTTSettings,
					message: "Set Out after In.", text: item.cue.text))
			}
			pending.removeAll()
		}
		for block in blocks {
			let lines = block.components(separatedBy: "\n")
			let first = lines[0]
			if vtt && (first == "STYLE" || first == "REGION" || first == "NOTE" ||
				first.hasPrefix("NOTE ") || first.hasPrefix("NOTE\t")) { continue }
			number += 1
			let index = first.contains("-->") ? 0 : 1
			let timing = lines.indices.contains(index) ? lines[index] : ""
			let hasTiming = timing.contains("-->")
			let text = visibleCaptionText(lines.dropFirst(hasTiming ? index + 1 : (first.allSatisfy(\.isNumber) ? 1 : 0)).joined(separator: "\n"))
				.trimmingCharacters(in: .whitespacesAndNewlines)
			do {
				guard timing.contains("-->") else { throw CaptionFileError.invalidCue("Add a timing line.") }
				var cue: CaptionCue
				if vtt {
					let parsed = try parseWebVTTTiming(timing, cueNumber: number)
					cue = CaptionCue(start: parsed.start, end: parsed.end, text: text,
						identifier: index == 1 ? first : nil, webVTTSettings: parsed.settings)
				} else {
					let parsed = try parseTiming(timing, cueNumber: number, webVTT: false)
					cue = CaptionCue(start: parsed.start, end: parsed.end, text: text)
				}
				if let limit, cue.end > limit {
					throw CaptionFileError.invalidCue("The caption ends after the project media. Check its timing.")
				}
				if cue.start == cue.end && !text.isEmpty {
					if let previous = result.cues.last, previous.end == cue.start {
						result.cues[result.cues.count - 1].text += " " + text
					} else {
						pending.append((number, cue))
					}
					continue
				}
				cue = try cue.validated()
				if !pending.isEmpty {
					var prefix: [String] = []
					for item in pending where item.cue.start == cue.start {
						prefix.append(item.cue.text)
					}
					pending.removeAll { $0.cue.start == cue.start }
					flushPending()
					cue.text = (prefix + [cue.text]).joined(separator: " ")
				}
				result.cues.append(cue)
			} catch {
				flushPending()
				let parts = timing.components(separatedBy: "-->")
				let tail = parts.count == 2 ? parts[1].split(whereSeparator: \.isWhitespace) : []
				let start = hasTiming ? parseTimestamp(parts[0].trimmingCharacters(in: .whitespaces), webVTT: vtt) : nil
				let end = tail.first.flatMap { parseTimestamp(String($0), webVTT: vtt) }
				let reason: String
				if start == nil || end == nil { reason = "Enter valid In and Out times." }
				else if let limit, let end, end > limit { reason = "Set Out at or before the end of the project media." }
				else { reason = error.localizedDescription }
				result.issues.append(Issue(number: number, start: start, end: end,
					identifier: vtt && hasTiming && index == 1 ? first : nil,
					settings: vtt && tail.count > 1 ? tail.dropFirst().joined(separator: " ") : nil,
					message: reason, text: text))
			}
		}
		flushPending()
		guard number > 0 else { throw CaptionFileError.noCues }
		result.cues.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
		return result
	}

    static func encode(_ cues: [CaptionCue], format: CaptionFileFormat) throws -> Data {
        let sorted = try cues.map { try $0.validated() }.sorted {
            if $0.start == $1.start { return $0.end < $1.end }
            return $0.start < $1.start
        }
		func escaped(_ text: String) -> String {
			text.replacingOccurrences(of: "&", with: "&amp;")
				.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
		}
        let body: String
        if format == .subRip {
            body = sorted.enumerated().map { index, cue in
				"\(index + 1)\n\(timestamp(cue.start, separator: ",")) --> \(timestamp(cue.end, separator: ","))\n\(escaped(cue.text))"
            }.joined(separator: "\n\n")
        } else {
            body = sorted.map { cue in
                let identifier = cue.identifier.map { "\($0)\n" } ?? ""
                let settings = cue.webVTTSettings.map { " \($0)" } ?? ""
				return "\(identifier)\(timestamp(cue.start, separator: ".")) --> \(timestamp(cue.end, separator: "."))\(settings)\n\(escaped(cue.text))"
            }.joined(separator: "\n\n")
        }
        let result = (format == .webVTT ? "WEBVTT\n\n" : "") + body + (body.isEmpty ? "" : "\n")
        return Data(result.utf8)
    }

    static func encodePlainText(_ cues: [CaptionCue], projectTitle: String) throws -> Data {
        let sorted = try cues.map { try $0.validated() }.sorted {
            if $0.start == $1.start { return $0.end < $1.end }
            return $0.start < $1.start
        }
        let paragraphs = sorted.map { cue in
            cue.text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        .filter { !$0.isEmpty }
        let title = projectTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = paragraphs.joined(separator: "\n\n")
        let result = title + (body.isEmpty ? "" : "\n\n\(body)") + "\n"
        return Data(result.utf8)
    }

    static func cues(_ cues: [CaptionCue], within range: ProjectTimeRange?) -> [CaptionCue] {
        guard let range else { return cues }
        return cues.compactMap { cue in
            let start = max(cue.start, range.start)
            let end = min(cue.end, range.end)
            guard end > start else { return nil }
            var shifted = cue
            shifted.start = start - range.start
            shifted.end = end - range.start
            return shifted
        }
    }

    private static func decodedString(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        return String(data: data, encoding: .utf8)
    }

    private static func splitBlocks(_ source: String) -> [String] {
        source.replacingOccurrences(of: "\\n[ \\t]*\\n", with: "\n\n", options: .regularExpression)
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func parseTiming(_ line: String, cueNumber: Int, webVTT: Bool) throws -> (start: ProjectTime, end: ProjectTime) {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2,
              let start = parseTimestamp(parts[0].trimmingCharacters(in: .whitespaces), webVTT: webVTT),
              let end = parseTimestamp(parts[1].trimmingCharacters(in: .whitespaces), webVTT: webVTT) else {
            throw CaptionFileError.malformedCue(cueNumber, "The timestamps are invalid.")
        }
        return (start, end)
    }

    private static func parseWebVTTTiming(_ line: String, cueNumber: Int) throws -> (start: ProjectTime, end: ProjectTime, settings: String?) {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2 else { throw CaptionFileError.malformedCue(cueNumber, "The timing separator is invalid.") }
        let remainder = parts[1].trimmingCharacters(in: .whitespaces)
        let endParts = remainder.split(whereSeparator: { $0.isWhitespace })
        guard let endText = endParts.first,
              let start = parseTimestamp(parts[0].trimmingCharacters(in: .whitespaces), webVTT: true),
              let end = parseTimestamp(String(endText), webVTT: true) else {
            throw CaptionFileError.malformedCue(cueNumber, "The timestamps are invalid.")
        }
        let settings = endParts.dropFirst().joined(separator: " ")
        return (start, end, settings.isEmpty ? nil : settings)
    }

    private static func parseTimestamp(_ value: String, webVTT: Bool) -> ProjectTime? {
        let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              webVTT || parts.count == 3,
              let seconds = Double(parts.last ?? ""), seconds >= 0, seconds < 60,
              let minutes = Int(parts[parts.count - 2]), minutes >= 0, minutes < 60 else { return nil }
        let hours: Int
        if parts.count == 3 {
			guard let parsedHours = Int(parts[0]), parsedHours >= 0, parsedHours <= 99_999 else { return nil }
            hours = parsedHours
        } else { hours = 0 }
		let total = Double(hours * 3_600 + minutes * 60) + seconds
		return ProjectTime(value: Int64((total * Double(ProjectTime.defaultTimescale)).rounded()), timescale: ProjectTime.defaultTimescale)
    }

    private static func timestamp(_ time: ProjectTime, separator: String) -> String {
        let milliseconds = max(Int((time.seconds * 1_000).rounded()), 0)
        return String(format: "%02d:%02d:%02d%@%03d", milliseconds / 3_600_000,
                      (milliseconds / 60_000) % 60, (milliseconds / 1_000) % 60,
                      separator, milliseconds % 1_000)
    }

    private static func visibleCaptionText(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
		for (entity, replacement) in ["&lt;": "<", "&gt;": ">", "&lrm;": "\u{200e}", "&rlm;": "\u{200f}", "&nbsp;": "\u{a0}"] {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
		return result.replacingOccurrences(of: "&amp;", with: "&")
    }
}
