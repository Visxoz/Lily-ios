import SwiftUI
import YTMCore

/// Runs every probe at once, leaving the page cancels them
struct SelfTestScreen: View {
    @Environment(AppModel.self) private var app
    @State private var outcomes: [SelfTest: SelfTest.Outcome] = [:]
    @State private var run = 0

    var body: some View {
        let tests = SelfTest.all
        let done = outcomes.count == tests.count
        let shared = done ? report() : ""
        SettingScreen(title: "Is playback working?") {
            Text("Lily asks YouTube and the lyrics hub as a song would. Share the results with a bug report.")
                .settingNote()
            ForEach(tests, id: \.self) { test in
                SelfTestRow(title: test.title, outcome: outcomes[test])
            }
            HStack(spacing: 12) {
                PillButton(title: "Run again", small: true) {
                    outcomes = [:]
                    run += 1
                }
                ShareLink(item: shared) { PillLabel(title: "Share", small: true) }
                    .buttonStyle(PressScale(scale: 0.96))
            }
            .disabled(!done)
        }
        .task(id: run) {
            let api = app.api
            await withTaskGroup(of: (SelfTest, SelfTest.Outcome).self) { group in
                for test in tests { group.addTask { (test, await api.selfTest(test)) } }
                for await (test, outcome) in group { outcomes[test] = outcome }
            }
        }
    }

    /// Words as shown plus the untranslated detail, which holds no URL or token
    private func report() -> String {
        let header = "Lily \(AppRelease.version ?? "?"), iOS \(UIDevice.current.systemVersion), \(Date.now.ISO8601Format())"
        let lines = SelfTest.all.compactMap { test in
            outcomes[test].map { "\($0.passed ? "PASS" : "FAIL") \(test.title): \($0.words) (\($0.detail))" }
        }
        return ([header] + lines).joined(separator: "\n")
    }
}

private struct SelfTestRow: View {
    let title: String
    let outcome: SelfTest.Outcome?

    @Environment(\.theme) private var theme

    var body: some View {
        let detail: LocalizedStringResource = if let outcome { "\(outcome.words)" } else { "Testing…" }
        SettingRow(label: "\(title)", detail: detail) {
            if let outcome {
                IconView(icon: outcome.passed ? .check : .close, size: 22, colour: outcome.passed ? theme.accent : theme.textSecondary)
                    .accessibilityLabel(outcome.passed ? "Passed" : "Failed")
            } else {
                ProgressView()
                    .tint(theme.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
