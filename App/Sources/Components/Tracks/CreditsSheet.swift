import SwiftUI
import YTMCore

/// YouTube Music's song credits dialog, as a sheet
struct CreditsSheet: View {
    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var credits: [Credit]?

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetChrome("Song credits", dismiss: dismiss, theme: theme)
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let credits {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: track.title)
                            .scaledFont(18, weight: .semibold)
                            .foregroundStyle(theme.text)
                        Text(verbatim: track.artistNames)
                            .scaledFont(14)
                            .foregroundStyle(theme.textSecondary)
                    }
                    if credits.isEmpty {
                        Text("YouTube has no credits for this song.")
                            .scaledFont(15)
                            .foregroundStyle(theme.textSecondary)
                    }
                    ForEach(credits.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: credits[index].role)
                                .scaledFont(13, weight: .semibold)
                                .foregroundStyle(theme.textSecondary)
                                .accessibilityAddTraits(.isHeader)
                            Text(verbatim: credits[index].names.joined(separator: "\n"))
                                .scaledFont(15)
                                .foregroundStyle(theme.text)
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            PickerBones()
        }
    }

    private func load() async {
        await app.loadOrDismiss(dismiss, failure: { "Couldn't load the credits: \($0)" }) {
            credits = try await app.api.credits(videoId: track.id)
        }
    }
}
