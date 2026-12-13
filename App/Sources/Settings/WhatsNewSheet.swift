import SwiftUI
import YTMCore

/// A release's notes, a section per heading, with bold, code and links drawn by Markdown
struct WhatsNewSheet: View {
    let version: String
    let notes: String
    /// Parsed once on appear, as the parent rebuilds this struct often
    @State private var sections: [(heading: String?, body: AttributedString)] = []

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(sections.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            if let heading = sections[index].heading {
                                Text(verbatim: heading)
                                    .scaledFont(13, weight: .semibold)
                                    .foregroundStyle(theme.textSecondary)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            Text(sections[index].body)
                                .scaledFont(15)
                                .foregroundStyle(theme.text)
                                .tint(theme.accent)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { if sections.isEmpty { sections = AppRelease.sections(of: notes) } }
            .sheetChrome("What's new in Lily \(version)", dismiss: dismiss, theme: theme)
        }
        .presentationDetents([.medium, .large])
    }
}
