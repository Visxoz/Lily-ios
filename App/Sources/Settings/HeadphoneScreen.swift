import SwiftUI
import YTMCore
import YTMPlayback

/// AutoEq's correction, kept per device
struct HeadphoneScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    /// Nil while AutoEq's list loads
    @State private var models: [AutoEq.Model]?
    @State private var failure = ""
    @State private var attempt = 0
    @State private var query = ""
    @State private var found: (query: String, models: [AutoEq.Model]) = ("", [])
    /// Model whose correction is loading
    @State private var fetching: AutoEq.Model?
    @State private var pickFailure = ""

    static func summary(_ settings: Settings, on output: OutputDevice?) -> LocalizedStringResource {
        guard let profile = settings.headphoneProfile(for: output?.uid), profile.on else { return "Off" }
        return "\(profile.name)"
    }

    var body: some View {
        SettingScreen(title: "Headphone correction") {
            if let output = app.player.output, output.isHeadphones {
                correction(for: output)
            } else {
                Text("Connect headphones to correct their sound.")
                    .settingNote()
            }
            Text("Corrections come from AutoEq, which works them out from published measurements of each model.")
                .settingNote()
        }
        .scrollDismissesKeyboard(.immediately)
    }

    @ViewBuilder
    private func correction(for output: OutputDevice) -> some View {
        let profile = app.settings.value.headphoneProfile(for: output.uid)
        let detail: LocalizedStringResource = profile.map { "\($0.name)" } ?? "Find your headphones below to correct their sound."
        let shown: LocalizedStringResource = pickFailure.isEmpty ? detail : "\(pickFailure)"
        SettingRow(label: "\(output.name)", detail: shown, detailRoom: detail) {
            if let profile {
                HStack(spacing: 12) {
                    PillButton(title: "Remove", small: true) { app.settings.value.removeHeadphoneProfile(for: profile.device) }
                        .accessibilityLabel("Remove \(profile.name)")
                        // A loading correction would bring it back
                        .disabled(fetching != nil)
                    Toggle("Headphone correction", isOn: Binding {
                        profile.on
                    } set: { on in
                        var changed = profile
                        changed.on = on
                        app.settings.value.saveHeadphoneProfile(changed)
                    })
                    .labelsHidden()
                }
            }
        }
        if output.isWired {
            Text("Headphones plugged in through the same adapter or socket share one correction.")
                .settingNote()
        }
        TextField("Find your headphones", text: $query)
            .settingField()
            .task(id: attempt) { await load() }
            .task(id: models == nil ? nil : query) { await search() }
            .onChange(of: query) { pickFailure = "" }
            .onChange(of: output.uid) { pickFailure = "" }
        results(for: output.uid)
    }

    @ViewBuilder
    private func results(for device: String) -> some View {
        if models != nil {
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, found.query == query, found.models.isEmpty {
                Text("No headphones match “\(trimmed)”.")
                    .settingNote()
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(trimmed.isEmpty ? [] : found.models, id: \.self) { model in
                    Button { pick(model, for: device) } label: {
                        HStack(spacing: 12) {
                            Text(model.name)
                                .scaledFont(15)
                                .foregroundStyle(theme.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if fetching == model { Spinner(size: 20) }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(fetching != nil)
                }
            }
        } else if failure.isEmpty {
            Spinner(size: 32)
        } else {
            Text(failure)
                .settingNote()
            PillButton(title: "Try again", small: true) {
                failure = ""
                attempt += 1
            }
        }
    }

    /// Once a visit, though a route change restarts its task
    private func load() async {
        guard models == nil else { return }
        do {
            models = try await AutoEq.models()
        } catch {
            guard !Task.isCancelled else { return }
            failure = sentence(for: error)
        }
    }

    /// Waits first, so only a pause in typing runs a full pass
    private func search() async {
        guard let models else { return }
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        let hits = await AutoEq.search(query, in: models)
        guard !Task.isCancelled else { return }
        found = (query, hits)
    }

    /// For the device at pick time, should the route change while loading
    private func pick(_ model: AutoEq.Model, for device: String) {
        fetching = model
        pickFailure = ""
        let typed = query
        Task {
            defer { fetching = nil }
            do {
                let gains = try await AutoEq.gains(of: model)
                app.settings.value.saveHeadphoneProfile(HeadphoneProfile(device: device, name: model.name, gains: gains))
                // Unless typed over meanwhile
                if query == typed { query = "" }
            } catch {
                pickFailure = sentence(for: error)
            }
        }
    }
}
