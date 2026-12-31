import SwiftUI
import YTMCore

struct PlaybackSettings: View {
    @Environment(AppModel.self) private var app
    @State private var confirmingBlockAI = false
    /// Fixed as the sheet opens, so its buttons don't vanish as turning on dismisses it
    @State private var losslessSheet: LosslessSheetMode?

    var body: some View {
        @Bindable var settings = app.settings
        AudioQualityRow(label: "Audio quality on Wi-Fi", quality: $settings.value.quality)
        AudioQualityRow(label: "Audio quality on mobile data", quality: $settings.value.meteredQuality)
        SettingRow(label: "Lossless", detail: "Lossless FLAC from Monochrome, a third-party service, on Wi-Fi.") {
            HStack(spacing: 12) {
                if settings.value.lossless {
                    PillButton(title: "Details", small: true) { losslessSheet = .details }
                }
                // On only from the sheet's own button, off at once
                Toggle("Lossless", isOn: Binding(get: { settings.value.lossless }, set: { on in
                    if on {
                        losslessSheet = .consent
                    } else {
                        settings.value.lossless = false
                    }
                }))
                .labelsHidden()
            }
        }
        .sheet(item: $losslessSheet) { mode in
            LosslessSheet(turnOn: mode == .details ? nil : { settings.value.lossless = true })
                .sheetTheme(app.theme)
        }
        SettingRow(
            label: "Speed",
            detail: settings.value.keepsPitch
                ? "Faster or slower, keeping the pitch."
                : "Slower and lower, or faster and higher, as a record played at another speed.",
            stacked: true, keywords: "tempo rate"
        ) {
            ChoicePills(choices: Self.speedChoices, selection: $settings.value.speed)
        }
        ToggleRow(
            label: "Keep the pitch", detail: "Off, the pitch of songs moves with the speed. Podcasts always keep theirs.",
            isOn: $settings.value.keepsPitch
        )
        SettingRow(label: "Slowed and sped up", detail: "Sets the speed, pitch and reverb in one go.", keywords: "nightcore pitch") {
            ChoiceMenu(
                label: "Slowed and sped up",
                // A speed of the listener's own is no preset, yet isn't off
                choices: [(nil, settings.value.keepsPitch || settings.value.speed == 1 ? "Off" : "Custom")] + Self.speedPresetChoices,
                selection: $settings.value.speedPreset
            )
        }
        SettingSection(title: "Transitions") {
            ToggleRow(
                label: "Automix",
                detail: "Blends each track into the next as a DJ would: over a fade-out or a quiet intro, on the beat when tempos agree, one bass at a time. Tracks of an album played in order still run straight on.",
                isOn: $settings.value.automix
            )
            AutomixModelsRow()
            // Automix blends in its place
            if !settings.value.automix {
                SettingRow(label: "Crossfade", detail: "Fades each track into the next. Tracks of an album played in order still run straight on.") {
                    HStack(spacing: 12) {
                        if settings.value.crossfade {
                            ChoiceMenu(label: "Crossfade", choices: Self.crossfadeLengthChoices, selection: $settings.value.crossfadeSeconds)
                        }
                        Toggle("Crossfade", isOn: $settings.value.crossfade)
                            .labelsHidden()
                    }
                }
                if settings.value.crossfade {
                    SettingRow(label: "Crossfade curve", detail: "How one song's volume gives way to the next's.") {
                        ChoiceMenu(
                            label: "Crossfade curve", choices: Self.crossfadeCurveChoices,
                            selection: $settings.value.crossfadeCurve
                        )
                    }
                }
            }
            ToggleRow(
                label: "Fade on skip",
                detail: "Blends briefly into the song you skip to, rather than cutting. At 1× speed only.",
                isOn: $settings.value.fadeOnSkip
            )
            ToggleRow(
                label: "Skip silence",
                detail: "Cuts the silence before a song starts and after it ends, never within it.",
                isOn: $settings.value.skipSilence
            )
        }
        SettingSection(title: "Pausing") {
            ToggleRow(
                label: "Pause when unplugged",
                detail: "Pauses when headphones or the device playing are unplugged, rather than carrying on through another.",
                isOn: $settings.value.pauseOnUnplug
            )
            ToggleRow(
                label: "Pause at zero volume",
                detail: "Pauses when the volume is turned all the way down. Press play to carry on.",
                isOn: $settings.value.pauseAtZeroVolume
            )
            ToggleRow(
                label: "Resume on open",
                detail: "Opening Lily plays the last song from where it stopped.",
                isOn: $settings.value.resumeOnOpen
            )
        }
        SkipSegmentRows()
        SettingSection(title: "Queue") {
            ToggleRow(
                label: "Avoid duplicates in the queue",
                detail: "Add to queue skips songs already waiting in the queue, and Play next moves them up rather than adding them twice.",
                isOn: $settings.value.avoidQueueDuplicates
            )
            ToggleRow(
                label: "Tapping a song keeps the queue",
                detail: "A song you tap in a list plays at once, put in after the one playing, and the rest of the queue stays as it was.",
                isOn: $settings.value.tapKeepsQueue
            )
        }
        SettingSection(title: "Radio and autoplay") {
            ToggleRow(
                label: "Autoplay",
                detail: "Keeps playing similar music when the queue ends.",
                isOn: $settings.value.autoplay
            )
            ToggleRow(
                label: "Radio songs only",
                detail: "Radios and autoplay leave out music videos and other videos.",
                isOn: $settings.value.radioSongsOnly
            )
            SettingRow(label: "Longest radio song", detail: "Radios and autoplay leave out songs longer than this.") {
                ChoiceMenu(
                    label: "Longest radio song", choices: Self.radioLengthChoices,
                    selection: $settings.value.radioMaxMinutes
                )
            }
        }
        SettingSection(title: "Blocking") {
            SettingRow(
                label: "Blocked artists and songs",
                detail: "They are left out of what plays unless you pick one yourself. Block an artist or a song from its menu."
            ) {
                PillLink(title: "Manage", page: .blockedArtists)
            }
            if app.isSignedIn {
                ToggleRow(
                    label: "Skip disliked songs",
                    detail: "Songs you've disliked are skipped when they come up, unless you play one yourself.",
                    isOn: $settings.value.skipDisliked
                )
            }
            SettingRow(
                label: "Hidden from Speed dial",
                detail: "Tiles you remove from Speed dial stay off Home until you restore them."
            ) {
                PillLink(title: "Manage", page: .hiddenFromSpeedDial)
            }
            ToggleRow(
                label: "Block AI music",
                detail: "Experimental. Leaves out songs YouTube Music labels as AI, and songs by artists on a community list.",
                // On only once the alert is confirmed, off at once
                isOn: Binding(get: { settings.value.blockAI }, set: { on in
                    if on { confirmingBlockAI = true } else { settings.value.blockAI = false }
                })
            )
            .alert("Block AI music", isPresented: $confirmingBlockAI) {
                Button("Cancel", role: .cancel) {}
                Button("Turn on") { settings.value.blockAI = true }
            } message: {
                Text("This is experimental. Songs YouTube Music labels as made with AI, and songs by artists on a community list of AI-generated music, are left out of queues, radios and shuffles. YouTube's label is checked as each song comes up, so a labelled song may start before it is skipped. The list is matched by name, comes from a third party, not from Lily, and Lily can't check it: it may name real artists, and anyone sharing a listed artist's name is left out too. A song you pick to play still plays.")
            }
            SettingRow(
                label: "Explicit songs",
                detail: "Skip leaves songs YouTube marks explicit out of what plays unless you pick one yourself. Hide takes them off pages too.",
                stacked: true
            ) {
                ChoicePills(choices: Self.explicitChoices, selection: $settings.value.explicitFilter)
            }
        }
    }

    private static let speedChoices = SettingChoices(Settings.speeds.map { ($0, LocalizedStringResource("\($0.formatted() + "×")")) })
    private static let speedPresetChoices: [(value: SpeedPreset?, title: LocalizedStringResource)] = SpeedPreset.allCases.map { ($0, "\($0.name)") }
    private static let crossfadeLengthChoices: [(value: Double, title: LocalizedStringResource)] = Settings.crossfadeLengths.map { ($0, "\($0.formatted()) s") }
    private static let crossfadeCurveChoices: [(value: CrossfadeCurve, title: LocalizedStringResource)] = CrossfadeCurve.allCases.map { ($0, "\($0.name)") }
    private static let radioLengthChoices: [(value: Int, title: LocalizedStringResource)] = Settings.radioLengths.map { ($0, minutes($0)) }
    private static let explicitChoices = SettingChoices<ExplicitFilter>([(.off, "Off"), (.skip, "Skip"), (.hide, "Hide")])

    private static func minutes(_ minutes: Int) -> LocalizedStringResource {
        minutes == 0 ? "No limit" : "\(minutes) min"
    }
}

/// Own view, so Premium status resolving redraws only the quality rows
private struct AudioQualityRow: View {
    let label: LocalizedStringResource
    @Binding var quality: AudioQuality

    @Environment(AppModel.self) private var app

    var body: some View {
        SettingRow(label: label, detail: detail, stacked: true, keywords: "bitrate kbps") {
            ChoicePills(choices: SettingChoices<AudioQuality>.quality, selection: $quality)
        }
    }

    private var detail: LocalizedStringResource {
        switch quality {
        case .low: "About 50 kbps, a third of the data of Normal. For a metered connection."
        case .normal: "About 130 kbps, as YouTube Music plays without Premium."
        case .high: "\(app.player.premiumStatus.summary)"
        }
    }
}

private enum LosslessSheetMode: Identifiable {
    case consent, details

    var id: Self { self }
}
