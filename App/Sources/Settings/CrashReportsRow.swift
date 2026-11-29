import SwiftUI

/// Shown once iOS has reported a crash or freeze, so the reports can be handed to a developer
struct CrashReportsRow: View {
    @Binding var files: [URL]

    var body: some View {
        SettingRow(label: "Crash and freeze reports", detail: detail) {
            HStack(spacing: 12) {
                ShareLink(items: files) { PillLabel(title: "Share", small: true) }
                    .buttonStyle(PressScale(scale: 0.96))
                PillButton(title: "Clear", small: true) {
                    Task {
                        await CrashReports.clear()
                        files = []
                    }
                }
            }
        }
    }

    private var detail: String {
        let count = files.count == 1 ? "One report" : "\(files.count) reports"
        return "\(count) from iOS of times Lily crashed or froze. Share them with a developer to help fix it."
    }
}
