import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import YTMCore

/// Settings to a file and back, on this phone or another
struct BackupRows: View {
    @Environment(AppModel.self) private var app
    @State private var backup: BackupFile?
    @State private var importing = false
    @State private var restoring: Settings?

    var body: some View {
        SettingRow(label: "Back up settings", detail: "Saves your settings to a file. Your sign-ins stay out of it.") {
            PillButton(title: "Back up", small: true) { Task { await backUp() } }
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
        SettingRow(label: "Restore settings", detail: "Applies a backup's settings. Any it doesn't have stay as they are.") {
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
                app.settings.value = app.settings.value.restoring(restored)
                app.showToast("Settings restored")
            }
        } message: { _ in
            Text("Your settings will change to the backup's. Any it doesn't have stay as they are.")
        }
    }

    private func backUp() async {
        do {
            let data = try await offMain { [settings = app.settings.value] in try SettingsBackup.data(of: settings) }
            let day = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
            backup = BackupFile(name: String(localized: "Lily settings \(day).json"), data: data)
        } catch {
            app.showToast("\(sentence(for: error))")
        }
    }

    private func read(_ picked: Result<URL, any Error>) async {
        do {
            // Backups are a few KB, past 1 MB isn't one
            restoring = try await offMain { [settings = app.settings.value] in
                try SettingsBackup.settings(from: PickedFile.data(at: picked.get(), limit: 1_000_000) ?? Data(), over: settings)
            }
        } catch {
            app.showToast("\(sentence(for: error))")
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
