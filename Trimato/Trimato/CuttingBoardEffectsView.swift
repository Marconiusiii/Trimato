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

    var body: some View {
        Text(heading).font(.headline).accessibilityAddTraits(.isHeader)
        Button("Add Effect…", action: add)
            .disabled(!canAdd)
            .focused(keyboard, equals: .add)
            .accessibilityFocused(accessibility, equals: .add)
        ScrollView {
            VStack(alignment: .leading) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    Button("\(row.title), \(row.enabled ? "Enabled" : "Disabled")") { edit(row.id) }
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
        }
        .accessibilityLabel("Effects")
        .frame(minHeight: 80, idealHeight: 120)
    }
}
