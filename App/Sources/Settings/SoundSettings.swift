import SwiftUI
import YTMCore

struct SoundSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        SettingRow(
            label: "Normalise volume", detail: Self.normaliseDetail(settings.value.normalise), detailRoom: Self.normaliseRoom,
            stacked: true
        ) {
            ChoicePills(choices: [(Normalise.off, "Off"), (.quiet, "Quiet"), (.normal, "Normal")], selection: $settings.value.normalise)
        }
        SettingRow(label: "Equaliser", detail: EqualiserScreen.summary(settings.value)) {
            NavigationLink(value: SettingsPage.equaliser) {
                PillLabel(title: "Adjust", small: true)
            }
            .buttonStyle(PressScale(scale: 0.96))
        }
        SettingRow(label: "Headphone correction", detail: HeadphoneScreen.summary(settings.value, on: app.player.output)) {
            NavigationLink(value: SettingsPage.headphones) {
                PillLabel(title: "Choose", small: true)
            }
            .buttonStyle(PressScale(scale: 0.96))
        }
        ToggleRow(
            label: "Crossfeed",
            detail: "For headphones: blends a little of each side into the other, as speakers do.",
            isOn: $settings.value.crossfeed
        )
        ToggleRow(
            label: "Wide stereo", detail: "Spreads the sound further out to each side, keeping the bass centred.",
            isOn: $settings.value.widen
        )
        ToggleRow(label: "Mono", detail: "Both sides in each ear, for listening with one earbud.", isOn: $settings.value.mono)
        let balance = Self.balanceDetail(settings.value.balance)
        SettingRow(label: "Balance", detail: "\(balance)") {
            BarSlider(value: Double(settings.value.balance + 1) / 2, valueText: balance, changed: setBalance, committed: setBalance)
                .frame(width: 160)
                .accessibilityLabel("Balance")
        }
        SettingRow(label: "Reverb", detail: "Plays the music as if in a room, a hall or a cathedral.") {
            ChoiceMenu(label: "Reverb", choices: Reverb.allCases.map { ($0, "\($0.name)") }, selection: $settings.value.reverb)
        }
    }

    /// Whole percents, snapping to centre near the middle. A drag reports every move, most within the same
    /// percent, which change nothing.
    private func setBalance(_ fraction: Double) {
        let balance = ((Float(fraction) * 2 - 1) * 100).rounded() / 100
        let snapped: Float = abs(balance) < 0.05 ? 0 : balance
        guard app.settings.value.balance != snapped else { return }
        app.settings.value.balance = snapped
    }

    private static func balanceDetail(_ balance: Float) -> String {
        guard balance != 0 else { return String(localized: "Centre") }
        let percent = Double(abs(balance)).formatted(.percent.precision(.fractionLength(0)))
        return balance < 0 ? String(localized: "Left \(percent)") : String(localized: "Right \(percent)")
    }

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
