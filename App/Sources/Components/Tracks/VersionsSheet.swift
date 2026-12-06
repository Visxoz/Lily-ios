import SwiftUI
import YTMCore

/// Other takes of a song to play in its place, the pick kept for whenever the song plays
struct VersionsSheet: View {
    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var versions: [Track]?

    var body: some View {
        // Opened on a pick, the sheet is the original's
        let pick = app.player.versionPick(for: track)
        NavigationStack {
            content(pick)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetChrome("Other versions", dismiss: dismiss, theme: theme)
        }
        .presentationDetents([.medium, .large])
        .task { await load(pick) }
    }

    @ViewBuilder
    private func content(_ pick: (original: Track, version: Track)) -> some View {
        if let versions {
            PickerList {
                ForEach([pick.original] + versions) { version in
                    VersionRow(version: version, chosen: version.id == pick.version.id) { choose(version, pick) }
                }
                if versions.isEmpty {
                    Text("YouTube has no other versions of this song.")
                        .scaledFont(14)
                        .foregroundStyle(theme.textSecondary)
                        .padding(12)
                }
            }
        } else {
            PickerBones()
        }
    }

    private func load(_ pick: (original: Track, version: Track)) async {
        await app.loadOrDismiss(dismiss, failure: { "Couldn't load other versions: \($0)" }) {
            let found = try await app.api.otherVersions(of: pick.original)
            // The pick stays listed should the search miss it
            let listed = pick.version.id == pick.original.id || found.contains { $0.id == pick.version.id }
            versions = listed ? found : [pick.version] + found
        }
    }

    private func choose(_ version: Track, _ pick: (original: Track, version: Track)) {
        dismiss()
        guard version.id != pick.version.id else { return }
        app.player.pickVersion(version, for: pick.original)
        app.showToast(version.id == pick.original.id ? "The song plays its own version again" : "This version plays in the song's place from now on")
    }
}

/// Album and length tell takes apart, as their titles are often the same
private struct VersionRow: View {
    let version: Track
    let chosen: Bool
    let action: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.rowSpacing) {
                ArtworkView(url: version.thumbnail, size: Metrics.rowArt)
                VStack(alignment: .leading, spacing: 2) {
                    Text(version.title)
                        .scaledFont(15, weight: .medium)
                        .foregroundStyle(chosen ? theme.accent : theme.text)
                    Text(detail)
                        .scaledFont(13)
                        .foregroundStyle(theme.textSecondary)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                if chosen {
                    IconView(icon: .check, size: 18, colour: theme.textSecondary)
                        .accessibilityLabel("Playing for this song")
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: Metrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var detail: String {
        let kind = version.album?.name ?? (version.isVideo ? String(localized: "Video") : version.artistNames)
        return [kind, version.duration.map(Formatting.duration)].compactMap(\.self).joined(separator: " • ")
    }
}
