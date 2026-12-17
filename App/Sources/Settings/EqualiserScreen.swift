import SwiftUI
import YTMAudio
import YTMCore

struct EqualiserScreen: View {
    @Environment(AppModel.self) private var app
    @State private var naming = false
    @State private var presetName = ""
    /// Buffered while dragging so sliders feed audio straight away and save to Settings once let go
    @State private var draftGains: [Float]?

    private static let builtIn = EqualiserBands.presets.map { EqualiserPreset(name: $0.name, gains: $0.gains) }

    static func summary(_ settings: Settings) -> LocalizedStringResource {
        settings.equaliserEnabled ? title(of: settings.equaliserGains, in: builtIn + settings.equaliserPresets) : "Off"
    }

    private static func title(of gains: [Float], in presets: [EqualiserPreset]) -> LocalizedStringResource {
        guard let name = presets.first(where: { $0.gains == gains })?.name else { return "Custom" }
        return "\(name)"
    }

    var body: some View {
        @Bindable var settings = app.settings
        let gains = draftGains ?? settings.value.equaliserGains
        let own = settings.value.equaliserPresets
        let presets = Self.builtIn + own
        // Scrolling only where ten bands outgrow the screen, as on iPhone Duo's inner display held landscape.
        SettingScreen(title: "Equaliser") {
            SettingRow(label: "Preset", detail: "A starting point; the bands below fine-tune it.") {
                HStack(spacing: 12) {
                    Menu {
                        ForEach(presets.indices, id: \.self) { index in
                            Button(presets[index].name) { choose(presets[index].gains) }
                        }
                        Divider()
                        Button("Save as preset") {
                            presetName = ""
                            naming = true
                        }
                        if !own.isEmpty {
                            Menu("Delete preset") {
                                ForEach(own.indices, id: \.self) { index in
                                    Button(own[index].name, role: .destructive) {
                                        app.settings.value.removeEqualiserPreset(named: own[index].name)
                                    }
                                }
                            }
                        }
                    } label: {
                        PillLabel(title: Self.title(of: gains, in: presets), small: true)
                    }
                    Toggle("Equaliser", isOn: $settings.value.equaliserEnabled)
                        .labelsHidden()
                }
            }
            // Tighter than other rows, so ten bands fit
            VStack(spacing: 8) {
                ForEach(EqualiserBands.frequencies.indices, id: \.self) { band in
                    BandRow(
                        label: Self.labels[band],
                        gain: gains.indices.contains(band) ? gains[band] : 0,
                        enabled: settings.value.equaliserEnabled,
                        changed: { preview(band, to: $0) },
                        committed: { commit(band, to: $0) }
                    )
                    .equatable()
                }
            }
        }
        .onDisappear { flushDraft() }
        .alert("Save preset", isPresented: $naming) {
            TextField("Name", text: $presetName)
            Button("Cancel", role: .cancel) {}
            Button("Save", action: save)
                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Saves the bands as they are. A preset of the same name is replaced.")
        }
    }

    /// A preset turns the equaliser on too, in one change.
    private func choose(_ gains: [Float]) {
        draftGains = nil
        var value = app.settings.value
        value.equaliserEnabled = true
        value.equaliserGains = gains
        app.settings.value = value
    }

    private func save() {
        flushDraft()
        if !app.settings.value.saveEqualiserPreset(named: presetName) {
            app.showToast("You can keep \(Settings.maxEqualiserPresets) presets. Delete one to save another.")
        }
    }

    /// A drag reports every move, most within the same dB, which change nothing.
    private func preview(_ band: Int, to fraction: Double) {
        let gain = Self.quantised(fraction)
        var next = draftGains ?? app.settings.value.equaliserGains
        guard next.indices.contains(band), next[band] != gain else { return }
        next[band] = gain
        draftGains = next
        applyAudio(next)
    }

    private func commit(_ band: Int, to fraction: Double) {
        let gain = Self.quantised(fraction)
        var next = draftGains ?? app.settings.value.equaliserGains
        if next.indices.contains(band) { next[band] = gain }
        let previous = draftGains
        draftGains = nil
        if previous != next { applyAudio(next) }
        if app.settings.value.equaliserGains != next { app.settings.value.equaliserGains = next }
    }

    /// Combines the dragged bands with any active AutoEq headphone profile for the current output
    private func applyAudio(_ gains: [Float]) {
        var preview = app.settings.value
        preview.equaliserGains = gains
        app.audio.equaliser = preview.equaliser(on: app.player.output?.uid)
    }

    private func flushDraft() {
        guard let pending = draftGains else { return }
        draftGains = nil
        if app.settings.value.equaliserGains != pending { app.settings.value.equaliserGains = pending }
    }

    /// Whole decibels, adding 0 to turn the -0 just left of centre into 0.
    private static func quantised(_ fraction: Double) -> Float {
        ((Float(fraction) * 2 - 1) * EqualiserBands.maxGain).rounded() + 0
    }

    /// Built once, as every drag redraws the rows
    private static let labels = EqualiserBands.frequencies.map { hz in
        let frequency = Measurement(value: Double(hz), unit: UnitFrequency.hertz)
        return frequency.converted(to: hz >= 1_000 ? .kilohertz : .hertz).formatted(.measurement(width: .abbreviated, usage: .asProvided))
    }
}

private struct BandRow: View, Equatable {
    let label: String
    let gain: Float
    let enabled: Bool
    let changed: (Double) -> Void
    let committed: (Double) -> Void

    @Environment(\.theme) private var theme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.label == rhs.label && lhs.gain == rhs.gain && lhs.enabled == rhs.enabled
    }

    var body: some View {
        let decibels = String(localized: "\(Int(gain.rounded()).formatted(.number.sign(strategy: .always(includingZero: false)))) dB")
        HStack(spacing: 16) {
            Text(label)
                .foregroundStyle(theme.textSecondary)
                .frame(width: 64, alignment: .leading)
            BarSlider(value: Double(gain / EqualiserBands.maxGain + 1) / 2, valueText: decibels, changed: changed, committed: committed)
                .disabled(!enabled)
                .accessibilityLabel(label)
            // The slider reads it out
            Text(decibels)
                .accessibilityHidden(true)
                .monospacedDigit()
                .foregroundStyle(enabled ? theme.text : theme.textDim)
                .frame(width: 48, alignment: .trailing)
        }
        .scaledFont(13)
        // The fixed columns keep the sliders lined up, so larger text shrinks to fit them.
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}
