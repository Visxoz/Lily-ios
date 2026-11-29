import SwiftUI
import YTMAudio
import YTMCore

struct EqualiserScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var naming = false
    @State private var presetName = ""

    private static let builtIn = EqualiserBands.presets.map { EqualiserPreset(name: $0.name, gains: $0.gains) }

    static func summary(_ settings: Settings) -> String {
        settings.equaliserEnabled ? title(of: settings.equaliserGains, in: builtIn + settings.equaliserPresets) : "Off"
    }

    private static func title(of gains: [Float], in presets: [EqualiserPreset]) -> String {
        presets.first { $0.gains == gains }?.name ?? "Custom"
    }

    var body: some View {
        @Bindable var settings = app.settings
        let gains = settings.value.equaliserGains
        let own = settings.value.equaliserPresets
        let presets = Self.builtIn + own
        // Scrolling only where ten bands outgrow the screen, as on iPhone Duo's inner display held landscape.
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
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
                // Closer together than the screen's rows, so ten bands fit.
                VStack(spacing: 8) {
                    ForEach(EqualiserBands.frequencies.indices, id: \.self) { band in
                        BandRow(
                            label: Self.label(EqualiserBands.frequencies[band]),
                            gain: gains.indices.contains(band) ? gains[band] : 0,
                            enabled: settings.value.equaliserEnabled
                        ) { set(band, to: $0) }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(theme.menu)
        .navigationTitle("Equaliser")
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
        var value = app.settings.value
        value.equaliserEnabled = true
        value.equaliserGains = gains
        app.settings.value = value
    }

    private func save() {
        if !app.settings.value.saveEqualiserPreset(named: presetName),
           app.settings.value.equaliserPresets.count >= Settings.maxEqualiserPresets {
            app.showToast("You can keep \(Settings.maxEqualiserPresets) presets. Delete one to save another.")
        }
    }

    /// A drag reports every move, most within the same dB, which change nothing.
    private func set(_ band: Int, to fraction: Double) {
        // Adding 0 turns the -0 just left of centre into 0.
        let gain = ((Float(fraction) * 2 - 1) * EqualiserBands.maxGain).rounded() + 0
        guard app.settings.value.equaliserGains.indices.contains(band),
              app.settings.value.equaliserGains[band] != gain else { return }
        app.settings.value.equaliserGains[band] = gain
    }

    private static func label(_ hz: Float) -> String {
        hz >= 1_000 ? "\((hz / 1_000).formatted()) kHz" : "\(hz.formatted()) Hz"
    }
}

private struct BandRow: View {
    let label: String
    let gain: Float
    let enabled: Bool
    let set: (Double) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 16) {
            Text(label)
                .foregroundStyle(theme.textSecondary)
                .frame(width: 64, alignment: .leading)
            BarSlider(value: Double(gain / EqualiserBands.maxGain + 1) / 2, changed: set, committed: set)
                .disabled(!enabled)
                .accessibilityLabel(label)
            Text("\(gain > 0 ? "+" : "")\(Int(gain.rounded())) dB")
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
