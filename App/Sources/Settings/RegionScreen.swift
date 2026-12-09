import SwiftUI
import YTMCore

struct RegionScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private static let regions: [(code: String, name: String)] = YouTubeLocale.contentRegions
        .map { ($0, Locale.current.localizedString(forRegionCode: $0) ?? $0) }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

    private static let names = Dictionary(uniqueKeysWithValues: regions)

    static func name(for code: String) -> String {
        names[code] ?? Locale.current.localizedString(forRegionCode: code) ?? code
    }

    var body: some View {
        let selection = app.settings.value.contentRegion
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = filtered(by: trimmed)
        SettingScreen(title: "Music region") {
            TextField("Search regions", text: $query)
                .settingField()
            if !trimmed.isEmpty, items.isEmpty {
                Text("No regions match “\(trimmed)”.")
                    .settingNote()
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if trimmed.isEmpty {
                        PickerRow(title: "Automatic", tick: selection == nil ? "Selected" : nil) {
                            pick(nil)
                        }
                    }
                    ForEach(items, id: \.code) { item in
                        PickerRow(title: "\(item.name)", tick: selection == item.code ? "Selected" : nil) {
                            pick(item.code)
                        }
                    }
                }
                .padding(.horizontal, -12)
            }
        }
        .scrollDismissesKeyboard(.immediately)
    }

    private func filtered(by term: String) -> [(code: String, name: String)] {
        guard !term.isEmpty else { return Self.regions }
        return Self.regions.filter {
            $0.name.localizedCaseInsensitiveContains(term) || $0.code.localizedCaseInsensitiveContains(term)
        }
    }

    private func pick(_ code: String?) {
        app.settings.value.contentRegion = code
        dismiss()
    }
}
