import SwiftUI

enum BoardEffectFocus<ID: Hashable>: Hashable {
    case add, effect(ID)
}

struct BoardEffectRow<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    let enabled: Bool
}

struct CuttingBoardEffectsView<ID: Hashable>: View {
    let heading: String
    let rows: [BoardEffectRow<ID>]
    let canAdd: Bool
    let keyboard: FocusState<BoardEffectFocus<ID>?>.Binding
    let accessibility: AccessibilityFocusState<BoardEffectFocus<ID>?>.Binding
    let add: () -> Void
    let edit: (ID) -> Void
    let toggle: (ID) -> Void
    let remove: (ID) -> Void
    var scrollsRows = true

    var body: some View {
        Text(heading).editorFont(.headline).accessibilityAddTraits(.isHeader)
        Button(action: add) { Text("Add Effect…").editorFont(.body) }
            .disabled(!canAdd)
            .focused(keyboard, equals: .add)
            .accessibilityFocused(accessibility, equals: .add)
        if !rows.isEmpty {
            if scrollsRows {
                ScrollView { effectRows }
                    .accessibilityLabel("Effects")
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(minHeight: 48, idealHeight: 120, maxHeight: 120)
            } else {
                effectRows
            }
        }
    }

    private var effectRows: some View {
        VStack(alignment: .leading) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                Button { edit(row.id) } label: {
                    Text("\(row.title), \(row.enabled ? "Enabled" : "Disabled")")
                        .editorFont(.body)
                }
                .buttonStyle(.bordered)
                .onDeleteCommand { remove(row.id) }
                .focused(keyboard, equals: .effect(row.id))
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { key in
                    guard key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
                    let next = index + (key.key == .upArrow ? -1 : 1)
                    if rows.indices.contains(next) { keyboard.wrappedValue = .effect(rows[next].id) }
                    return .handled
                }
                .accessibilityFocused(accessibility, equals: .effect(row.id))
                .accessibilityActions {
                    Button(row.enabled ? "Disable" : "Enable") { toggle(row.id) }
                    Button("Remove…") { remove(row.id) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
