import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import YTMCore
import YTMPlayback

/// Settings to a file and back, on this phone or another
struct BackupRows: View {
    @Environment(AppModel.self) private var app
    @State private var backup: BackupFile?
    @State private var backingUp = false
    @State private var importing = false
    @State private var restoring: (settings: Settings, extra: BackupData?)?
    /// Ticked for this backup alone, none at first so it holds settings as before
    @State private var sections: Set<BackupSection> = []

    var body: some View {
        SettingRow(label: "Back up settings", detail: "Saves your settings, and anything you tick, to a file. Your sign-ins stay out of it.", keywords: "export") {
            Menu {
                ForEach(BackupSection.allCases, id: \.self) { section in
                    Toggle(isOn: Binding(
                        get: { sections.contains(section) },
                        set: { if $0 { sections.insert(section) } else { sections.remove(section) } }
                    )) {
                        Text(plain: section.title)
                    }
                    // Stays open so several can be ticked
                    .menuActionDismissBehavior(.disabled)
                }
                Divider()
                Button("Back up") { Task { await backUp() } }
                    .disabled(backingUp)
            } label: {
                PillLabel(title: "Back up", small: true)
            }
        }
        .fileExporter(
            isPresented: Binding(get: { backup != nil }, set: { if !$0 { backup = nil } }),
            item: backup,
            contentTypes: [.json],
            defaultFilename: backup?.name
        ) { result in
            switch result {
            case .success: app.showToast("Settings backed up")
            case .failure(let error): app.showToast("\(sentence(for: error))")
            }
        }
        SettingRow(label: "Restore settings", detail: "Applies a backup's settings. Any it doesn't have stay as they are.", keywords: "import") {
            PillButton(title: "Restore", small: true) { importing = true }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            Task { await read(result) }
        }
        .alert(
            "Restore settings",
            isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }),
            presenting: restoring
        ) { restored in
            Button("Cancel", role: .cancel) {}
            Button("Restore") {
                // What restoring keeps is the session's now, the rest the backup lacks is as when picked
                app.settings.value = app.settings.value.restoring(restored.settings)
                restored.extra?.restore(player: app.player, locals: app.locals)
                app.offerPlaylistsToSiri()
                app.showToast("Settings restored")
            }
        } message: { restored in
            let replaced = restored.extra?.sections.map { String(localized: $0.title) } ?? []
            if replaced.isEmpty {
                Text("Your settings will change to the backup's. Any it doesn't have stay as they are.")
            } else {
                Text("Your settings will change to the backup's. Any it doesn't have stay as they are. Replaced with the backup's too: \(replaced.formatted(.list(type: .and))).")
            }
        }
    }

    private func backUp() async {
        guard !backingUp else { return }
        backingUp = true
        defer { backingUp = false }
        do {
            let extra = await sections.isEmpty ? nil : BackupData(sections, player: app.player, locals: app.locals)
            let data = try await offMain { [settings = app.settings.value] in try SettingsBackup.data(of: settings, with: extra) }
            let day = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
            backup = BackupFile(name: String(localized: "Lily settings \(day).json"), data: data)
        } catch {
            app.showToast("\(sentence(for: error))")
        }
    }

    private func read(_ picked: Result<URL, any Error>) async {
        do {
            // Settings alone are a few KB, Replay's stats can run to megabytes
            restoring = try await offMain { [settings = app.settings.value] in
                let url = try picked.get()
                guard let data = try PickedFile.data(at: url, limit: 50_000_000) else {
                    throw YTMError(.refused, String(localized: "\u{201C}\(url.lastPathComponent)\u{201D} is too big to read."))
                }
                return try SettingsBackup.read(data, over: settings, with: BackupData.self)
            }
        } catch {
            app.showToast("\(sentence(for: error))")
        }
    }
}

extension BackupSection {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .locals: "Playlists on this phone"
        case .replay: "Replay stats"
        case .lyrics: "Lyrics picked by hand"
        case .versions: "Versions picked by hand"
        case .episodes: "Where episodes were left"
        }
    }
}

/// Nonisolated, as the exporter reads it off the main actor
nonisolated private struct BackupFile: Transferable {
    let name: String
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
    }
}
