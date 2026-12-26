import SwiftUI
import YTMCore

struct AppearanceSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        let accent = settings.value.accent
        let accentDetail: LocalizedStringResource = accent == .artwork ? "Follows the artwork of the song playing." : "\(accent.name)"
        let regionTitle: LocalizedStringResource = settings.value.contentRegion.map { "\(RegionScreen.name(for: $0))" } ?? "Automatic"
        SettingRow(label: "Theme", stacked: true, keywords: "dark mode light mode") {
            ChoicePills(choices: Self.lookChoices, selection: $settings.value.look)
        }
        SettingRow(
            label: "Accent colour",
            detail: accentDetail,
            stacked: true,
            keywords: "color tint"
        ) {
            HStack(spacing: 6) {
                ForEach(Accent.allCases, id: \.self) { choice in
                    Swatch(accent: choice, active: choice == accent) { settings.value.accent = choice }
                }
            }
        }
        AppIconRow()
        SettingRow(label: "Animated art", detail: "Art that moves: a song's Spotify Canvas once signed in below, else its album's Apple Music or Tidal cover. Stays still in Low Power Mode or while the phone is hot.", stacked: true) {
            ChoicePills(choices: Self.animatedArtChoices, selection: $settings.value.animatedArt)
        }
        SpotifyRow()
        SettingSection(title: "Player") {
            SettingRow(label: "Player buttons", detail: "Which actions sit on the player as buttons.") {
                PillLink(title: "Choose", page: .playerButtons)
            }
            if app.isSignedIn {
                ToggleRow(
                    label: "Like and dislike buttons",
                    detail: "Shows them beside the song playing. Liking adds a song to your Liked music; disliking steers your recommendations away from it.",
                    isOn: $settings.value.ratingButtons
                )
            }
            ToggleRow(
                label: "Haptics",
                detail: "A tap as you play, skip and use the player's controls.",
                keywords: "vibration",
                isOn: $settings.value.haptics
            )
            SettingRow(label: "Keep screen on", detail: "While music plays with the player or its lyrics open. Not in Low Power Mode or while the phone is hot.", stacked: true, keywords: "auto-lock awake display") {
                ChoicePills(choices: Self.keepAwakeChoices, selection: $settings.value.keepScreenOn)
            }
            if app.hasHinge {
                ToggleRow(
                    label: "Fold to scrub",
                    detail: "With Now Playing open and the phone half open like a book, rest it a moment, then fold it to skip back or open it to skip ahead, 10 seconds a step.",
                    isOn: $settings.value.foldToScrub
                )
            }
        }
        LyricsRows()
        SettingSection(title: "Browsing") {
            SettingRow(label: "Start tab", detail: "The tab Lily opens on.", stacked: true) {
                ChoicePills(choices: Self.startTabChoices, selection: $settings.value.startTab)
            }
            // The Duo keeps the system's tabs, which never collapse
            if !app.hasHinge {
                ToggleRow(
                    label: "Collapse tab bar when scrolling",
                    detail: "The tab bar and mini player shrink while a page scrolls.",
                    keywords: "navigation bar minimise",
                    isOn: $settings.value.collapsesBar
                )
            }
            swipeRow("Swipe right on a song", detail: "Not from the screen's edge, which goes back.", $settings.value.swipeRight)
            swipeRow("Swipe left on a song", $settings.value.swipeLeft)
            ToggleRow(
                label: "Albums first on artist pages",
                detail: "Artist pages show albums before songs.",
                isOn: $settings.value.albumsByArtist
            )
            SettingRow(label: "Library layout", detail: "Compact and List show the first rows of each list, with More for the rest.", stacked: true) {
                ChoicePills(choices: Self.libraryLayoutChoices, selection: $settings.value.libraryLayout)
            }
            ToggleRow(
                label: "Hide podcasts",
                detail: "Takes shows and episodes off Home, Library and search. History and Replay keep what you've played.",
                isOn: $settings.value.hidesPodcasts
            )
            if app.isSignedIn {
                ToggleRow(
                    label: "Mood pills on Home",
                    detail: "All, Energise, Podcasts and the rest above Home's feed.",
                    keywords: "chips filters",
                    isOn: Binding {
                        settings.value.showsHomeChips
                    } set: {
                        settings.value.showsHomeChips = $0
                        // Back to the full feed, else a picked mood would stick with no way out
                        if !$0 { app.homeMood = nil }
                    }
                )
            }
            SettingRow(
                label: "Music language",
                detail: "Song titles, artist names and descriptions from YouTube Music."
            ) {
                ChoiceMenu(label: "Music language", choices: Self.languageChoices, selection: $settings.value.contentLanguage)
            }
            SettingRow(
                label: "Music region",
                detail: "Charts, new releases and regional search results."
            ) {
                PillLink(title: regionTitle, page: .contentRegion)
            }
        }
    }

    private static let lookChoices = SettingChoices<Look>([(.dark, "Dark"), (.light, "Light"), (.black, "Black"), (.system, "System")])
    private static let animatedArtChoices = SettingChoices<AnimatedArt>([(.on, "On"), (.wifi, "Wi-Fi only"), (.off, "Off")])
    private static let keepAwakeChoices = SettingChoices<KeepAwake>([(.never, "Never"), (.player, "Player"), (.lyrics, "Lyrics"), (.both, "Both")])
    private static let startTabChoices = SettingChoices<StartTab>(StartTab.allCases.map { ($0, AppTab($0).title) })
    private static let libraryLayoutChoices = SettingChoices<LibraryLayout>([(.grid, "Grid"), (.compact, "Compact"), (.list, "List")])
    private static let swipeChoices: [(value: SwipeAction, title: LocalizedStringResource)] = SwipeAction.allCases.map { ($0, "\($0.name)") }

    private static let languageChoices: [(value: String?, title: LocalizedStringResource)] = {
        let languages = YouTubeLocale.contentLanguages
            .map { (code: $0, name: languageName($0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return [(String?.none, LocalizedStringResource("App language"))]
            + languages.map { (Optional($0.code), "\($0.name)") }
    }()

    private static func languageName(_ code: String) -> String {
        guard let name = Locale.current.localizedString(forIdentifier: code) else { return code }
        return name.prefix(1).localizedUppercase + name.dropFirst()
    }

    private func swipeRow(_ label: LocalizedStringResource, detail: LocalizedStringResource? = nil, _ selection: Binding<SwipeAction>) -> some View {
        SettingRow(label: label, detail: detail) {
            ChoiceMenu(label: label, choices: Self.swipeChoices, selection: selection)
        }
    }
}

private struct SpotifyRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.settingPlace) private var indexing
    /// Nil while it is read.
    @State private var signedIn: Bool?

    var body: some View {
        // Typed, an optional ternary extracts only its first string
        let detail: LocalizedStringResource = signedIn == true
            ? "Signed in: songs with a Canvas show it."
            : "Each song's moving art from Spotify, where it has one, ahead of Apple Music's and Tidal's album covers. Uses your Spotify account."
        let brand = "Spotify Canvas"
        SettingRow(label: "\(brand)", detail: detail) {
            switch signedIn {
            case true?:
                PillButton(title: "Sign out", small: true) {
                    Task {
                        await MotionArtwork.shared.signOutOfSpotify()
                        app.player.refreshMotion()
                        await refresh()
                    }
                }
                .accessibilityLabel("Sign out of Spotify")
            case false?:
                PillButton(title: "Sign in", small: true) { app.sheet = .spotifySignIn }
                    .accessibilityLabel("Sign in to Spotify")
            case nil:
                EmptyView()
            }
        }
        // Settings closes for the sign-in sheet, so this reads again once it is back, search's hidden copy needs no answer
        .task { if indexing == nil { await refresh() } }
    }

    private func refresh() async {
        signedIn = await MotionArtwork.shared.isSignedInToSpotify
    }
}

private struct Swatch: View {
    let accent: Accent
    let active: Bool
    let action: () -> Void

    @Environment(\.theme) private var theme

    private static let size: CGFloat = 34
    private static let fill: CGFloat = 24
    private static let artwork = LinearGradient(
        colors: [Accent.red, .purple, .teal].compactMap(\.rgb).map { Color(rgb: RGB(hex: $0)) },
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .strokeBorder(active ? theme.text : .clear, lineWidth: 2)
                Group {
                    if let rgb = accent.rgb {
                        Circle().fill(Color(rgb: RGB(hex: rgb)))
                    } else {
                        Circle().fill(Self.artwork)
                    }
                }
                .frame(width: Self.fill, height: Self.fill)
            }
            .frame(width: Self.size, height: Self.size)
            .contentShape(Circle())
        }
        .buttonStyle(PressScale(scale: 0.9))
        .animation(Theme.fast, value: active)
        .accessibilityLabel(accent.name)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
