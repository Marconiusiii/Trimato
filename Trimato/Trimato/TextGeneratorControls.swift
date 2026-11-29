import SwiftUI

struct TextGeneratorControls: View {
    @Binding var definition: GeneratorDefinition
    @AppStorage(AppPreferenceKey.colorEntryFormat) private var colorEntryFormat = ColorEntryFormat.rgb
    @State private var expandedSection: Section?
    @State private var fitReport: ApplicationMessageDescriptor?

    private enum Section { case typography, appearance, layout }

    private var settings: Binding<TextGeneratorSettings> { $definition.textSettings }

    var body: some View {
        Group {
            Picker("Template", selection: Binding(
                get: { definition.textSettings.template },
                set: { definition.textSettings.apply($0) }
            )) {
                ForEach(TextTemplate.allCases) { template in
                    Text(template.title).tag(template)
                }
            }
            .pickerStyle(.menu)

            LabeledContent(definition.textSettings.template.textLabel) {
                TextEditor(text: settings.text)
                    .editorFont(.body)
                    .frame(height: 80)
            }
            if definition.textSettings.template.hasSecondaryText {
                LabeledContent(definition.textSettings.template.secondaryLabel) {
                    TextEditor(text: settings.secondaryText)
                        .editorFont(.body)
                        .frame(height: 64)
                }
            }

            DisclosureGroup("Typography", isExpanded: expanded(.typography)) {
                typographyControls
            }
            DisclosureGroup("Appearance", isExpanded: expanded(.appearance)) {
                appearanceControls
            }
            DisclosureGroup("Layout", isExpanded: expanded(.layout)) {
                layoutControls
            }
            Button("Check Text Fit") {
                let report: String
                do { report = try TextGeneratorRenderer.layout(definition).report }
                catch { report = error.localizedDescription }
                fitReport = ApplicationMessageDescriptor(
                    title: "Text Fit Result",
                    message: report,
                    initialFocus: .message
                )
            }
            Button("Reset Style") {
                definition.textSettings.apply(definition.textSettings.template)
            }
        }
        .onChange(of: colorEntryFormat, initial: true) { _, format in
            definition.textSettings.color.resetInput(for: format)
            definition.textSettings.outlineColor.resetInput(for: format)
            definition.textSettings.panelColor.resetInput(for: format)
        }
        .applicationMessage(fitReport) { fitReport = nil }
    }

    private var typographyControls: some View {
        Group {
            Picker("Font", selection: settings.font) {
                ForEach(TextFontFamily.allCases) { Text($0.title).tag($0) }
            }

            Picker("Weight", selection: settings.weight) {
                ForEach(TextFontWeight.allCases) { Text($0.title).tag($0) }
            }

            TextField("Font Size in Points", value: $definition.textFontSizeWholePoints,
                      format: .number, prompt: Text(""))
            Picker("Text Alignment", selection: settings.alignment) {
                ForEach(TextAlignmentChoice.allCases) { Text($0.title).tag($0) }
            }

            TextField("Line Spacing", value: $definition.textLineHeightMultiple,
                      format: .number.precision(.fractionLength(0...2)), prompt: Text(""))
                .help("A multiplier of 1 uses the font's natural line spacing.")
        }
    }

    private var appearanceControls: some View {
        Group {
            colorControls("Text Color", channelPrefix: "Text", color: settings.color)
            Picker("Full-frame Background", selection: settings.background) {
                ForEach(TextBackground.allCases) { Text($0.title).tag($0) }
            }

            Toggle("Outline", isOn: settings.outlineEnabled)
            if definition.textSettings.outlineEnabled {
                colorControls("Outline Color", channelPrefix: "Outline", color: settings.outlineColor)
            }
            Toggle("Shadow", isOn: settings.shadowEnabled)
            Toggle("Text Backing Panel", isOn: settings.panelEnabled)
            if definition.textSettings.panelEnabled {
                colorControls("Panel Color", channelPrefix: "Panel", color: settings.panelColor)
                TextField("Panel Opacity in Percent", value: settings.panelOpacity,
                          format: .number.precision(.fractionLength(0...2)), prompt: Text(""))
            }
        }
    }

    private var layoutControls: some View {
        Group {
            Picker("Screen Position", selection: settings.position) {
                ForEach(TextPosition.allCases) { Text($0.title).tag($0) }
            }

            TextField("Safe Margin in Percent", value: settings.safeMargin,
                      format: .number.precision(.fractionLength(0...2)), prompt: Text(""))
                .help("Keeps text away from the edges of the video.")
            TextField("Maximum Width as Percent of Safe Area", value: settings.maximumWidth,
                      format: .number.precision(.fractionLength(0...2)), prompt: Text(""))
            TextField("Horizontal Offset as Percent of Frame Width", value: settings.horizontalOffset,
                      format: .number.precision(.fractionLength(0...2)), prompt: Text(""))
                .help("Positive values move text right; negative values move it left.")
            TextField("Vertical Offset as Percent of Frame Height", value: settings.verticalOffset,
                      format: .number.precision(.fractionLength(0...2)), prompt: Text(""))
                .help("Positive values move text down; negative values move it up.")
        }
    }

    private func colorControls(_ title: String, channelPrefix: String, color: Binding<TextGeneratorColor>) -> some View {
        TextGeneratorColorControls(title: title, channelPrefix: channelPrefix, color: color, format: colorEntryFormat)
    }

    private func expanded(_ section: Section) -> Binding<Bool> {
        Binding(get: { expandedSection == section }, set: { isExpanded in
            if isExpanded { expandedSection = section }
            else if expandedSection == section { expandedSection = nil }
        })
    }
}

struct TextGeneratorColorControls: View {
    let title: String
    let channelPrefix: String
    @Binding var color: TextGeneratorColor
    let format: ColorEntryFormat

    var body: some View {
        Picker(title, selection: Binding(get: { color.choice }, set: { color.selectColor($0) })) {
            ForEach(TextColorChoice.allCases) { Text($0.title).tag($0) }
        }
        if color.choice == .custom {
            ForEach(format.fields, id: \.self) { field in
                TextField("\(channelPrefix) \(field.rawValue)", text: Binding(
                    get: { color.text(for: field, format: format) },
                    set: { color.setText($0, for: field, format: format) }
                ), prompt: Text(""))
            }
        }
    }
}

// Text is edited on a resolution-independent 1080-point canvas. The saved percentage
// keeps existing projects visually consistent when they render at another resolution.
nonisolated extension GeneratorDefinition {
    static let textTypographyReferenceHeight = 1080.0

    var textFontSizePoints: Double {
        get { Self.textTypographyReferenceHeight * textSettings.sizePercent / 100 }
        set { textSettings.sizePercent = newValue / Self.textTypographyReferenceHeight * 100 }
    }

    var textFontSizeWholePoints: Int {
        get { Int(textFontSizePoints.rounded()) }
        set { textFontSizePoints = Double(newValue) }
    }

    var textLineHeightMultiple: Double {
        get { textSettings.lineHeightMultiple ?? 1 + textSettings.lineSpacing / 100 }
        set { textSettings.lineHeightMultiple = newValue }
    }

    var textTypographyError: String? {
        guard height > 0 else { return nil } // Definition validation reports invalid video dimensions.
        let minimum = Self.textTypographyReferenceHeight / 100
        let maximum = Self.textTypographyReferenceHeight / 4
        if !textFontSizePoints.isFinite || !(minimum...maximum).contains(textFontSizePoints) {
            return "Font Size must be between \(minimum.formatted()) and \(maximum.formatted()) points."
        }
        if !textLineHeightMultiple.isFinite || !(0.5...3).contains(textLineHeightMultiple) {
            return "Line Spacing must be between 0.5 and 3."
        }
        return nil
    }
}
