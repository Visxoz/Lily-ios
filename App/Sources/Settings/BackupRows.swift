import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import YTMCore

/// Backing settings up to a file, and restoring them from one, on this phone or another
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
            case .failure(let error): app.showToast(sentence(for: error))
            }
        }
        SettingRow(label: "Restore settings", detail: "Replaces your settings with a backup's.") {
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
                // Merged now, as the session may have changed while the alert was up
                app.settings.value = app.settings.value.restoring(restored)
                app.showToast("Settings restored")
            }
        } message: { _ in
            Text("Your current settings will be replaced with the backup's.")
        }
    }

    private func backUp() async {
        do {
            let data = try await offMain { [settings = app.settings.value] in try SettingsBackup.data(of: settings) }
            let day = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
            backup = BackupFile(name: "Lily settings \(day).json", data: data)
        } catch {
            app.showToast(sentence(for: error))
        }
    }

    private func read(_ picked: Result<URL, any Error>) async {
        do {
            restoring = try await Self.decode(picked.get())
        } catch {
            app.showToast(sentence(for: error))
        }
    }

    @concurrent
    private static func encode(_ settings: Settings) async throws -> Data {
        try SettingsBackup.data(of: settings)
    }

    @concurrent
    private static func decode(_ url: URL) async throws -> Settings {
        // Files outside the app's container are readable only while their security scope is held
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        // A backup is a few KB, so past 1 MB is refused as not one, never read whole
        let data = try file.read(upToCount: 1_000_001) ?? Data()
        return try SettingsBackup.settings(from: data.count > 1_000_000 ? Data() : data)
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
