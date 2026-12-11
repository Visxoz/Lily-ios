import SwiftUI
import YTMCore

/// Any two days up to today, either way round
struct ReplayRangeSheet: View {
    let pick: (ReplayDays) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var from = Date.now
    @State private var through = Date.now

    var body: some View {
        let now = Date.now
        // Nothing older is kept, and the bound keeps building the range to a few dozen months
        let kept = ReplayStats.oldestKept(now: now, calendar: .autoupdatingCurrent)...now
        NavigationStack {
            Form {
                DatePicker("From", selection: $from, in: kept, displayedComponents: .date)
                DatePicker("To", selection: $through, in: kept, displayedComponents: .date)
            }
            .scrollContentBackground(.hidden)
            .sheetChrome("Choose dates", dismiss: dismiss, theme: theme)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Show") {
                        if let days = ReplayDays(from: from, through: through, calendar: .autoupdatingCurrent) { pick(days) }
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
