import SwiftUI

/// Every Lossless warning as a short list, turning it on only from its own button; nil once it's on, to re-read
struct LosslessSheet: View {
    let turnOn: (() -> Void)?

    private static let warnings: [(icon: Icon, lead: LocalizedStringResource, line: LocalizedStringResource)] = [
        (.link, "A third-party service", "Monochrome isn't run, controlled or vetted by Lily."),
        (.search, "Not every song", "Monochrome doesn't have every song, and can be slow or down. Lily can't fix that, so those songs play from YouTube."),
        (.note, "Monochrome sees what you play", "Each song's title and artist, including songs up next, and your IP address. Nothing from your YouTube account is sent."),
        (.folder, "Audio from servers it chooses", "Lily downloads from any public server Monochrome names, currently Cloudflare's storage. They see your IP address, and Lily doesn't vet them."),
        (.album, "Lily can't check what's in the audio", "Lily reads only the file's header, to check it's FLAC of the right length. iOS's decoder plays the rest."),
        (.radar, "A Cloudflare check", "Monochrome's check page runs hidden inside Lily, limited to Monochrome and Cloudflare, and shows on a small card, at most every half hour, if it needs a tap. Both see your IP address, even if you set a proxy in Lily, and browser details, and can recognise this device while Lossless is on."),
        (.download, "Wi-Fi only", "Not used on mobile data, a personal hotspot iOS reports as one, or in Low Data Mode. It uses much more data and storage: each song downloads whole as it starts."),
        (.clock, "Slower to start", "Lily asks Monochrome before each song plays, so songs usually take up to two seconds longer to start, more if its server is slow."),
        (.play, "If anything goes wrong", "The song switches to YouTube, even part way through."),
    ]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 22

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(plain: "Plays a lossless FLAC copy of a song when Monochrome has one.")
                        .scaledFont(15)
                        .foregroundStyle(theme.text)
                    ForEach(Self.warnings.indices, id: \.self) { index in
                        row(Self.warnings[index])
                    }
                    Text(plain: "Turning Lossless off deletes Monochrome's session and the check's data from this device.")
                        .scaledFont(13)
                        .foregroundStyle(theme.textSecondary)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Pinned, with a hairline above, so the rows scroll under it rather than being sliced
            .safeAreaInset(edge: .bottom) {
                if let turnOn {
                    let notNow = PillButton(title: "Not now") { dismiss() }
                    let on = PillButton(title: "Turn on Lossless", primary: true) {
                        turnOn()
                        dismiss()
                    }
                    // Side by side, stacked only where large type won't fit them
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            notNow
                            on
                        }
                        VStack(spacing: 12) {
                            on
                            notNow
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(theme.menu)
                    .overlay(alignment: .top) { Rectangle().fill(theme.divider).frame(height: 1) }
                }
            }
            .sheetChrome("Lossless", dismiss: dismiss, theme: theme)
        }
        // Large only, as a consent screen is read in full
        .presentationDetents([.large])
    }

    private func row(_ warning: (icon: Icon, lead: LocalizedStringResource, line: LocalizedStringResource)) -> some View {
        HStack(alignment: .top, spacing: 14) {
            IconView(icon: warning.icon, size: iconSize, colour: theme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(plain: warning.lead)
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(theme.text)
                Text(plain: warning.line)
                    .scaledFont(13)
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Lead then sentence as one stop
        .accessibilityElement(children: .combine)
    }
}
