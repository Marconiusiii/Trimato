import Foundation

nonisolated enum TextTemplate: String, Codable, CaseIterable, Identifiable, Sendable {
    case centerTitle, titleAndSubtitle, lowerCenter, lowerLeft, lowerRight, nameAndRole, caption, subtitle
    var id: Self { self }
    var title: String {
        switch self {
        case .centerTitle: "Center Title"
        case .titleAndSubtitle: "Title and Subtitle"
        case .lowerCenter: "Lower Third, Center"
        case .lowerLeft: "Lower Third, Left"
        case .lowerRight: "Lower Third, Right"
        case .nameAndRole: "Name and Role"
        case .caption: "Caption"
        case .subtitle: "Subtitle"
        }
    }
    var hasSecondaryText: Bool { self == .titleAndSubtitle || self == .nameAndRole }
    var textLabel: String { self == .nameAndRole ? "Name" : (self == .titleAndSubtitle ? "Title" : "Text") }
    var secondaryLabel: String { self == .nameAndRole ? "Role" : "Subtitle" }
}

nonisolated enum TextFontFamily: String, Codable, CaseIterable, Identifiable, Sendable {
    case sans, rounded, serif, monospaced
    var id: Self { self }
    var title: String {
        switch self {
        case .sans: "System Sans"
        case .rounded: "Rounded Sans"
        case .serif: "Serif"
        case .monospaced: "Monospaced"
        }
    }
}

nonisolated enum TextFontWeight: String, Codable, CaseIterable, Identifiable, Sendable {
    case regular, medium, semibold, bold
    var id: Self { self }
    var title: String { rawValue.capitalized }
}

nonisolated enum TextAlignmentChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case left, center, right
    var id: Self { self }
    var title: String { rawValue.capitalized }
}

nonisolated enum TextPosition: String, Codable, CaseIterable, Identifiable, Sendable {
    case topLeft, topCenter, topRight, centerLeft, center, centerRight, bottomLeft, bottomCenter, bottomRight
    var id: Self { self }
    var title: String {
        switch self {
        case .topLeft: "Top Left"
        case .topCenter: "Top Center"
        case .topRight: "Top Right"
        case .centerLeft: "Center Left"
        case .center: "Center"
        case .centerRight: "Center Right"
        case .bottomLeft: "Bottom Left"
        case .bottomCenter: "Bottom Center"
        case .bottomRight: "Bottom Right"
        }
    }
}

nonisolated enum TextBackground: String, Codable, CaseIterable, Identifiable, Sendable {
    case black, transparent
    var id: Self { self }
    var title: String { self == .black ? "Black" : "Transparent" }
}

nonisolated enum TextColorChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case white, black, red, green, blue, yellow, cyan, magenta, gray, custom
    var id: Self { self }
    var title: String { rawValue.capitalized }
    var hex: String {
        switch self {
        case .white: "FFFFFF"
        case .black: "000000"
        case .red: "FF0000"
        case .green: "008000"
        case .blue: "0000FF"
        case .yellow: "FFFF00"
        case .cyan: "00FFFF"
        case .magenta: "FF00FF"
        case .gray: "808080"
        case .custom: "FFFFFF"
        }
    }
}

nonisolated enum ColorEntryField: String, Hashable, Sendable {
    case red = "Red", green = "Green", blue = "Blue"
    case hue = "Hue in Degrees", saturation = "Saturation in Percent", lightness = "Lightness in Percent"
    case hexadecimal = "Hexadecimal"

    var range: ClosedRange<Double>? {
        switch self {
        case .red, .green, .blue: 0...255
        case .hue: 0...360
        case .saturation, .lightness: 0...100
        case .hexadecimal: nil
        }
    }

    var usesWholeNumbers: Bool {
        self == .red || self == .green || self == .blue
    }

    func number(from text: String) -> Double? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range, !input.isEmpty else { return nil }
        let value: Double?
        if usesWholeNumbers {
            value = input.allSatisfy(\.isNumber) ? Int(input).map(Double.init) : nil
        } else {
            let locale = Locale.current
            let parts = input.components(separatedBy: locale.decimalSeparator ?? ".")
            guard parts.count <= 2, parts.contains(where: { !$0.isEmpty }),
                  parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
            value = try? FloatingPointFormatStyle<Double>(locale: locale).parseStrategy.parse(input)
        }
        guard let value, range.contains(value) else { return nil }
        return value
    }

    var correction: String {
        switch self {
        case .red, .green, .blue: "Enter a whole number from 0 to 255 for \(rawValue)."
        case .hue: "Enter a hue from 0 to 360 degrees."
        case .saturation: "Enter a saturation from 0 to 100 percent."
        case .lightness: "Enter a lightness from 0 to 100 percent."
        case .hexadecimal: "Enter six hexadecimal digits, such as FFFFFF for white."
        }
    }
}

nonisolated extension ColorEntryFormat {
    var fields: [ColorEntryField] {
        switch self {
        case .rgb: [.red, .green, .blue]
        case .hsl: [.hue, .saturation, .lightness]
        case .hexadecimal: [.hexadecimal]
        }
    }
}

nonisolated struct SRGBColor: Hashable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    static let white = Self(red: 1, green: 1, blue: 1)

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, text.allSatisfy(\.isHexDigit), let value = UInt32(text, radix: 16) else { return nil }
        red = Double((value >> 16) & 255) / 255
        green = Double((value >> 8) & 255) / 255
        blue = Double(value & 255) / 255
    }

    static func byte(_ component: Double) -> Int {
        Int((min(max(component, 0), 1) * 255).rounded())
    }

    var hex: String { [red, green, blue].map { String(format: "%02X", Self.byte($0)) }.joined() }

    // Standard HSL conversion in sRGB. The angle for a gray color defaults to zero.
    var hsl: (hue: Double, saturation: Double, lightness: Double) {
        let maximum = max(red, green, blue)
        let minimum = min(red, green, blue)
        let chroma = maximum - minimum
        let lightness = (maximum + minimum) / 2
        guard chroma > 0, lightness > 0, lightness < 1 else { return (0, 0, lightness * 100) }
        let angle: Double
        if maximum == red { angle = (green - blue) / chroma }
        else if maximum == green { angle = (blue - red) / chroma + 2 }
        else { angle = (red - green) / chroma + 4 }
        return ((angle < 0 ? angle + 6 : angle) * 60,
                min(1, chroma / (1 - abs(2 * lightness - 1))) * 100, lightness * 100)
    }

    init(hue: Double, saturation: Double, lightness: Double) {
        let light = lightness / 100
        let amplitude = saturation / 100 * min(light, 1 - light)
        func channel(_ offset: Double) -> Double {
            let k = (offset + hue / 30).truncatingRemainder(dividingBy: 12)
            return min(max(light - amplitude * max(-1, min(k - 3, 9 - k, 1)), 0), 1)
        }
        self.init(red: channel(0), green: channel(8), blue: channel(4))
    }
}

nonisolated struct CustomColorInput: Hashable, Sendable {
    let format: ColorEntryFormat
    let initial: SRGBColor
    var edits: [ColorEntryField: String] = [:]

    func text(for field: ColorEntryField) -> String {
        edits[field] ?? initialText(for: field)
    }

    private func initialText(for field: ColorEntryField) -> String {
        switch field {
        case .red: String(SRGBColor.byte(initial.red))
        case .green: String(SRGBColor.byte(initial.green))
        case .blue: String(SRGBColor.byte(initial.blue))
        case .hue: decimal(initial.hsl.hue)
        case .saturation: decimal(initial.hsl.saturation)
        case .lightness: decimal(initial.hsl.lightness)
        case .hexadecimal: initial.hex
        }
    }

    private func decimal(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...6)))
    }

    var invalidField: ColorEntryField? {
        format.fields.first { field in
            guard let edit = edits[field] else { return false }
            if field == .hexadecimal { return SRGBColor(hex: edit) == nil }
            return field.number(from: edit) == nil
        }
    }

    var color: SRGBColor? {
        guard invalidField == nil else { return nil }
        func changedNumber(_ field: ColorEntryField) -> Double? {
            guard let edit = edits[field], edit != initialText(for: field) else { return nil }
            return field.number(from: edit)
        }
        switch format {
        case .rgb:
            return SRGBColor(red: changedNumber(.red).map { $0 / 255 } ?? initial.red,
                             green: changedNumber(.green).map { $0 / 255 } ?? initial.green,
                             blue: changedNumber(.blue).map { $0 / 255 } ?? initial.blue)
        case .hsl:
            let hue = changedNumber(.hue), saturation = changedNumber(.saturation), lightness = changedNumber(.lightness)
            guard hue != nil || saturation != nil || lightness != nil else { return initial }
            let base = initial.hsl
            return SRGBColor(hue: hue ?? base.hue, saturation: saturation ?? base.saturation,
                             lightness: lightness ?? base.lightness)
        case .hexadecimal:
            guard let edit = edits[.hexadecimal], let color = SRGBColor(hex: edit), color.hex != initial.hex else { return initial }
            return color
        }
    }
}

nonisolated struct TextGeneratorColor: Codable, Hashable, Sendable {
    var choice: TextColorChoice = .white
    var customHex = "FFFFFF"
    private var customInput: CustomColorInput?

    private enum CodingKeys: String, CodingKey { case choice, customHex }

    init(choice: TextColorChoice = .white, customHex: String = "FFFFFF") {
        self.choice = choice
        self.customHex = customHex
    }

    var hex: String { choice == .custom ? customHex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "") : choice.hex }

    var rgb: (Double, Double, Double)? {
        guard invalidInput == nil, let color = SRGBColor(hex: hex) else { return nil }
        return (color.red, color.green, color.blue)
    }

    var invalidInput: ColorEntryField? { choice == .custom ? customInput?.invalidField : nil }

    private var unresolvedEdits: CustomColorInput? { invalidInput == nil ? nil : customInput }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.choice == rhs.choice && lhs.customHex == rhs.customHex && lhs.unresolvedEdits == rhs.unresolvedEdits
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(choice)
        hasher.combine(customHex)
        hasher.combine(unresolvedEdits)
    }

    func text(for field: ColorEntryField, format: ColorEntryFormat) -> String {
        input(for: format).text(for: field)
    }

    mutating func setText(_ text: String, for field: ColorEntryField, format: ColorEntryFormat) {
        var input = input(for: format)
        input.edits[field] = text
        if let color = input.color { customHex = color.hex }
        customInput = input
    }

    private func input(for format: ColorEntryFormat) -> CustomColorInput {
        if let customInput, customInput.format == format { return customInput }
        return CustomColorInput(format: format, initial: SRGBColor(hex: hex) ?? .white)
    }

    mutating func resetInput(for format: ColorEntryFormat) {
        if customInput?.format != format { customInput = nil }
    }

    mutating func selectColor(_ choice: TextColorChoice) {
        self.choice = choice
        customInput = nil
    }
}

nonisolated struct TextGeneratorSettings: Codable, Hashable, Sendable {
    var template: TextTemplate = .centerTitle
    var text = ""
    var secondaryText = ""
    var font: TextFontFamily = .sans
    var weight: TextFontWeight = .semibold
    // Relative sizing makes the saved style scale with the project frame.
    var sizePercent = 65.0 / 1080.0 * 100.0
    var alignment: TextAlignmentChoice = .center
    var position: TextPosition = .center
    var color = TextGeneratorColor()
    var background: TextBackground = .black
    var outlineEnabled = false
    var outlineColor = TextGeneratorColor(choice: .black)
    var shadowEnabled = false
    var panelEnabled = false
    var panelColor = TextGeneratorColor(choice: .black)
    var panelOpacity = 70.0
    var safeMargin = 5.0
    var maximumWidth = 90.0
    var horizontalOffset = 0.0
    var verticalOffset = 0.0
    // Retained so projects created before line-height multipliers continue to decode.
    var lineSpacing = 15.0
    var lineHeightMultiple: Double? = 1.0

    mutating func apply(_ template: TextTemplate) {
        // Reset style only. Keep both text fields even when the new preset hides the second.
        let savedText = text, savedSecondary = secondaryText
        self = Self()
        self.template = template
        text = savedText
        secondaryText = savedSecondary
        switch template {
        case .centerTitle, .titleAndSubtitle: break
        case .lowerCenter, .lowerLeft, .lowerRight, .nameAndRole:
            background = .transparent
            sizePercent = 49.0 / 1080.0 * 100.0
            position = .bottomCenter
            outlineEnabled = true
            if template == .lowerLeft || template == .nameAndRole { position = .bottomLeft; alignment = .left }
            if template == .lowerRight { position = .bottomRight; alignment = .right }
        case .caption, .subtitle:
            background = .transparent
            sizePercent = 45.0 / 1080.0 * 100.0
            position = .bottomCenter
            maximumWidth = 85
            weight = .medium
            panelEnabled = template == .caption
            outlineEnabled = template == .subtitle
        }
    }

    func validate() throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MediaSourceError.unreadable("Enter text for the generator.")
        }
        guard text.utf16.count + secondaryText.utf16.count <= 10_000 else {
            throw MediaSourceError.unreadable("Use no more than 10,000 characters in one text generator.")
        }
        let values: [(Double, ClosedRange<Double>, String)] = [
            (sizePercent, 1...25, "Text size"), (safeMargin, 0...20, "Safe margin"),
            (maximumWidth, 10...100, "Maximum text width"), (panelOpacity, 0...100, "Panel opacity"),
            (horizontalOffset, -50...50, "Horizontal offset"), (verticalOffset, -50...50, "Vertical offset")
        ]
        for (value, range, name) in values where !value.isFinite || !range.contains(value) {
            throw MediaSourceError.unreadable("\(name) must be between \(range.lowerBound) and \(range.upperBound) percent.")
        }
        if let lineHeightMultiple {
            guard lineHeightMultiple.isFinite, (0.5...3).contains(lineHeightMultiple) else {
                throw MediaSourceError.unreadable("Line spacing must be between 0.5 and 3.")
            }
        } else if !lineSpacing.isFinite || !(0...100).contains(lineSpacing) {
            throw MediaSourceError.unreadable("Line spacing must be between 0 and 100 percent.")
        }
        for ink in [color, outlineEnabled ? outlineColor : color, panelEnabled ? panelColor : color] {
            guard ink.rgb != nil else { throw MediaSourceError.unreadable(ink.invalidInput?.correction ?? "Enter a valid custom color.") }
        }
    }
}
