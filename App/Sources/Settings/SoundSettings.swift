import SwiftUI
import YTMCore

struct SoundSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        SettingRow(
            label: "Normalise volume", detail: Self.normaliseDetail(settings.value.normalise), detailRoom: Self.normaliseRoom,
            stacked: true, keywords: "loudness level normalize"
        ) {
            ChoicePills(choices: Self.normaliseChoices, selection: $settings.value.normalise)
        }
        SettingRow(label: "Equaliser", detail: EqualiserScreen.summary(settings.value), keywords: "EQ equalizer bass treble") {
            PillLink(title: "Adjust", page: .equaliser)
        }
        HeadphoneCorrectionRow()
        SettingRow(label: "Reverb", detail: "Plays the music as if in a room, a hall or a cathedral.") {
            ChoiceMenu(label: "Reverb", choices: Self.reverbChoices, selection: $settings.value.reverb)
        }
        if settings.value.reverb != .off {
            ReverbMixRow()
        }
        SettingSection(title: "Stereo") {
            BalanceRow()
            ToggleRow(
                label: "Wide stereo", detail: "Spreads the sound further out to each side, keeping the bass centred.",
                isOn: $settings.value.widen
            )
            SettingRow(label: "Crossfeed", detail: "For headphones: blends a little of each side into the other, as speakers do.") {
                ChoiceMenu(label: "Crossfeed", choices: Self.crossfeedChoices, selection: $settings.value.crossfeed)
            }
            ToggleRow(label: "Mono", detail: "Both sides in each ear, for listening with one earbud.", isOn: $settings.value.mono)
        }
    }

    static func balanceDetail(_ balance: Float) -> String {
        guard balance != 0 else { return String(localized: "Centre") }
        let percent = Double(abs(balance)).formatted(.percent.precision(.fractionLength(0)))
        return balance < 0 ? String(localized: "Left \(percent)") : String(localized: "Right \(percent)")
    }

    private static let normaliseChoices = SettingChoices<Normalise>([(.off, "Off"), (.quiet, "Quiet"), (.normal, "Normal")])
    private static let reverbChoices: [(value: Reverb, title: LocalizedStringResource)] = Reverb.allCases.map { ($0, "\($0.name)") }
    private static let crossfeedChoices: [(value: Crossfeed, title: LocalizedStringResource)] = Crossfeed.allCases.map { ($0, "\($0.name)") }

    /// Longest in this language, keeps the row's height
    private static let normaliseRoom = Normalise.allCases.map { normaliseDetail($0) }.max {
        String(localized: $0).count < String(localized: $1).count
    }

    private static func normaliseDetail(_ normalise: Normalise) -> LocalizedStringResource {
        switch normalise {
        case .off: "Plays every track as it was mastered, leaving loud ones loud and quiet ones quiet."
        case .quiet: "Plays every track at a similar loudness, a little quieter than Normal."
        case .normal: "Plays every track at a similar loudness, turning quiet ones up and loud ones down."
        }
    }
}

/// Own view, so connecting or unplugging headphones redraws only this row
private struct HeadphoneCorrectionRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingRow(
            label: "Headphone correction",
            detail: HeadphoneScreen.summary(app.settings.value, on: app.player.output),
            keywords: "AutoEq earphones"
        ) {
            PillLink(title: "Choose", page: .headphones)
        }
    }
}

/// Own view with a drag draft, so sliding sends straight to audio and saves to Settings once let go
private struct ReverbMixRow: View {
    @Environment(AppModel.self) private var app
    @State private var draft: Float?

    var body: some View {
        let value = draft ?? app.settings.value.reverbMix
        let mix = Double(value).formatted(.percent.precision(.fractionLength(0)))
        SettingRow(label: "Reverb mix", detail: "\(mix)") {
            BarSlider(value: Double(value), valueText: mix, changed: preview, committed: commit)
                .frame(width: 160)
                .accessibilityLabel("Reverb mix")
        }
        .onDisappear { flushDraft() }
    }

    private func preview(_ fraction: Double) {
        let mix = Self.quantised(fraction)
        guard (draft ?? app.settings.value.reverbMix) != mix else { return }
        draft = mix
        app.audio.reverbMix = mix
    }

    private func commit(_ fraction: Double) {
        let mix = Self.quantised(fraction)
        draft = nil
        app.audio.reverbMix = mix
        if app.settings.value.reverbMix != mix { app.settings.value.reverbMix = mix }
    }

    private func flushDraft() {
        guard let pending = draft else { return }
        draft = nil
        if app.settings.value.reverbMix != pending { app.settings.value.reverbMix = pending }
    }

    /// Whole percents, as for the balance
    private static func quantised(_ fraction: Double) -> Float {
        (Float(fraction) * 100).rounded() / 100
    }
}

/// Own view with a drag draft, so sliding sends straight to audio and saves to Settings once let go
private struct BalanceRow: View {
    @Environment(AppModel.self) private var app
    @State private var draft: Float?

    var body: some View {
        let value = draft ?? app.settings.value.balance
        let balance = SoundSettings.balanceDetail(value)
        SettingRow(label: "Balance", detail: "\(balance)", keywords: "left right pan") {
            BarSlider(value: Double(value + 1) / 2, valueText: balance, changed: preview, committed: commit)
                .frame(width: 160)
                .accessibilityLabel("Balance")
        }
        .onDisappear { flushDraft() }
    }

    private func preview(_ fraction: Double) {
        let snapped = Self.quantised(fraction)
        guard (draft ?? app.settings.value.balance) != snapped else { return }
        draft = snapped
        app.audio.balance = snapped
    }

    private func commit(_ fraction: Double) {
        let snapped = Self.quantised(fraction)
        draft = nil
        app.audio.balance = snapped
        if app.settings.value.balance != snapped { app.settings.value.balance = snapped }
    }

    private func flushDraft() {
        guard let pending = draft else { return }
        draft = nil
        if app.settings.value.balance != pending { app.settings.value.balance = pending }
    }

    /// Whole percents, snapping to centre near the middle
    private static func quantised(_ fraction: Double) -> Float {
        let balance = ((Float(fraction) * 2 - 1) * 100).rounded() / 100
        return abs(balance) < 0.05 ? 0 : balance
    }
}
