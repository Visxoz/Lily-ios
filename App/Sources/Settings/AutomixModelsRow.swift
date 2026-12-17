import SwiftUI
import YTMCore

/// Keep progress updates in this row. Installed models can still be removed with Automix off.
struct AutomixModelsRow: View {
    @Environment(AppModel.self) private var app
    @State private var confirming = false

    var body: some View {
        let player = app.player
        let models = player.automixModels
        if app.settings.value.automix || !models.isEmpty || player.modelProgress != nil {
            SettingRow(
                label: "Automix models", detail: detail(models), stacked: !models.isEmpty && !models.isComplete,
                keywords: "Beat detection"
            ) {
                HStack(spacing: 12) {
                    if let fraction = player.modelProgress {
                        ProgressView(value: fraction)
                            .frame(width: 44)
                            .accessibilityLabel("Downloading")
                        PillButton(title: "Cancel", small: true) { player.cancelModelInstall() }
                    } else {
                        if !models.isComplete {
                            PillButton(title: models.isEmpty ? "Download" : "Update", small: true) { player.installAutomixModels() }
                        }
                        if !models.isEmpty {
                            PillButton(title: "Remove", small: true) { confirming = true }
                        }
                    }
                }
            }
            .confirmationDialog("Remove Automix models?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { player.removeAutomixModels() }
            }
        }
    }

    private func detail(_ models: AutomixModels) -> LocalizedStringResource {
        if models.isComplete { return "Detects beats, bars and vocals on this device." }
        let size = Formatting.fileSize(models.downloadBytes)
        if models.isEmpty { return "Detects beats, bars and vocals on this device. \(size) download." }
        return "Update available (\(size)). Keeps your installed models."
    }
}
