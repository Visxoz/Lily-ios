import SwiftUI
import YTMCore

struct SettingRow<Control: View>: View {
    let label: LocalizedStringResource
    var detail: LocalizedStringResource?
    /// A detail whose height this one keeps, so a shorter one put in its place, as an error, doesn't move the
    /// rows below.
    var detailRoom: LocalizedStringResource?
    var stacked = false
    /// Words search also finds the row by, where its label alone wouldn't be found
    var keywords: LocalizedStringResource?
    @ViewBuilder let control: Control

    @Environment(\.theme) private var theme
    @Environment(\.settingPlace) private var place

    var body: some View {
        let title = String(localized: label)
        if let place {
            // Settings search's hidden copy reads only this
            Color.clear.frame(width: 0, height: 0)
                .preference(key: SettingIndex.self, value: [SettingEntry(title: title, keywords: keywords.map { String(localized: $0) }, place: place)])
        } else {
            row(title)
        }
    }

    @ViewBuilder
    private func row(_ title: String) -> some View {
        if stacked {
            VStack(alignment: .leading, spacing: 10) {
                header(title)
                control
            }
        } else {
            HStack(spacing: 24) {
                header(title)
                control
            }
        }
    }

    private func header(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // Search scrolls to the row by it
            Text(title)
                .scaledFont(15, weight: .semibold)
                .foregroundStyle(theme.text)
                .id(title)
            if let detail {
                // One cell for both, so it is as tall as the taller.
                ZStack(alignment: .topLeading) {
                    if let detailRoom { Text(plain: detailRoom).hidden() }
                    Text(plain: detail)
                        .foregroundStyle(theme.textSecondary)
                }
                .scaledFont(13)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A Settings subscreen, rows in one column
struct SettingScreen<Content: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.settingPlace) private var place

    var body: some View {
        if let place {
            // Settings search's hidden copy, only the rows, named after this page
            content.environment(\.settingPlace, SettingPlace(target: place.target, name: String(localized: title)))
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
            .scrollsToSettingFocus(onPage: true)
            .scrollBounceBehavior(.basedOnSize)
            .background(theme.menu)
            .navigationTitle(Text(plain: title))
        }
    }
}

/// Rows under a heading, laid out by the stack around it
struct SettingSection<Content: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let content: Content

    @Environment(\.theme) private var theme

    var body: some View {
        Text(plain: title)
            .scaledFont(20, weight: .bold)
            .foregroundStyle(theme.text)
            .padding(.top, 14)
            .accessibilityAddTraits(.isHeader)
        content
    }
}

extension View {
    /// A text field's look in Settings.
    func settingField(autocapitalization: TextInputAutocapitalization = .never) -> some View {
        modifier(SettingField(autocapitalization: autocapitalization))
    }

    /// A note between rows
    func settingNote() -> some View {
        modifier(SettingNote())
    }
}

private struct SettingNote: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .scaledFont(13)
            .foregroundStyle(theme.textSecondary)
    }
}

private struct SettingField: ViewModifier {
    let autocapitalization: TextInputAutocapitalization

    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .scaledFont(13)
            .foregroundStyle(theme.text)
            .textInputAutocapitalization(autocapitalization)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minHeight: 32)
            .background(Capsule().strokeBorder(theme.ink.opacity(0.44), lineWidth: 1))
    }
}

struct ToggleRow: View {
    let label: LocalizedStringResource
    var detail: LocalizedStringResource?
    var keywords: LocalizedStringResource?
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(label: label, detail: detail, keywords: keywords) {
            Toggle(isOn: $isOn) { Text(plain: label) }
                .labelsHidden()
        }
    }
}

/// Prebuilt choices for pills, kept static so renders never rebuild the title array
struct SettingChoices<Value: Hashable> {
    let items: [(value: Value, title: LocalizedStringResource)]
    let titles: [LocalizedStringResource]

    init(_ items: [(value: Value, title: LocalizedStringResource)]) {
        self.items = items
        titles = items.map(\.title)
    }
}

extension SettingChoices where Value == AudioQuality {
    static let quality = Self([(AudioQuality.low, "Low"), (.normal, "Normal"), (.high, "High")])
}

struct ChoicePills<Value: Hashable>: View {
    let choices: SettingChoices<Value>
    @Binding var selection: Value

    init(choices: SettingChoices<Value>, selection: Binding<Value>) {
        self.choices = choices
        _selection = selection
    }

    init(choices: [(value: Value, title: LocalizedStringResource)], selection: Binding<Value>) {
        self.choices = SettingChoices(choices)
        _selection = selection
    }

    var body: some View {
        PillGroup(
            titles: choices.titles,
            selection: Binding {
                choices.items.firstIndex { $0.value == selection } ?? 0
            } set: {
                selection = choices.items[$0].value
            }
        )
    }
}

/// A menu of choices, `label` is for VoiceOver and `face` shows it closed given the choice's title
struct ChoiceMenu<Value: Hashable, Face: View>: View {
    let label: LocalizedStringResource
    let choices: [(value: Value, title: LocalizedStringResource)]
    @Binding var selection: Value
    @ViewBuilder let face: (String) -> Face

    var body: some View {
        let title = choices.first { $0.value == selection }.map { String(localized: $0.title) } ?? ""
        Menu {
            // A picker, so the choice made is ticked
            Picker(selection: $selection) {
                ForEach(choices.indices, id: \.self) { Text(plain: choices[$0].title).tag(choices[$0].value) }
            } label: {
                Text(plain: label)
            }
        } label: {
            face(title)
        }
        .accessibilityLabel(Text(plain: label))
        .accessibilityValue(title)
    }
}

extension ChoiceMenu where Face == PillLabel {
    /// A pill naming the choice
    init(label: LocalizedStringResource, choices: [(value: Value, title: LocalizedStringResource)], selection: Binding<Value>) {
        self.init(label: label, choices: choices, selection: selection) { PillLabel(title: "\($0)", small: true) }
    }
}
