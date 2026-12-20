import SwiftUI
import YTMCore

/// Every song's lyrics timing, and filling in censored words
struct LyricsRows: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        @Bindable var settings = app.settings
        let timing = LyricsOptions.timing(Double(settings.value.lyricsOffsetTenths) / 10)
        SettingSection(title: "Lyrics") {
            SettingRow(label: "Lyrics timing", detail: "Moves every song's timed lyrics earlier or later, on top of each song's own timing.", keywords: "offset sync delay") {
                HStack(spacing: 12) {
                    Text(plain: timing)
                        .scaledFont(15)
                        .monospacedDigit()
                        .foregroundStyle(theme.text)
                        // The stepper reads it out
                        .accessibilityHidden(true)
                    Stepper(value: $settings.value.lyricsOffsetTenths, in: -LyricsPick.maxTenths...LyricsPick.maxTenths) {
                        Text("Lyrics timing")
                    }
                    .labelsHidden()
                    .accessibilityValue(Text(plain: timing))
                }
            }
            ToggleRow(
                label: "Fill in censored words",
                detail: "Fills in words shown with asterisks, such as f**k, from another lyrics site with the same lines.",
                isOn: $settings.value.fillCensoredLyrics
            )
            ToggleRow(
                label: "Show the current lyric",
                detail: "Shows the line being sung under the song's title. Tap it to open the lyrics.",
                isOn: $settings.value.lyricPeek
            )
        }
    }
}
