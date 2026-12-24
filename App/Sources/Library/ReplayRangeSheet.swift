import SwiftUI
import YTMCore

/// Any two days up to today, either way round
struct ReplayRangeSheet: View {
    let pick: (ReplayDays) -> Void
    private let kept: ClosedRange<Date>

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var from: Date
    @State private var through: Date

    init(pick: @escaping (ReplayDays) -> Void) {
        self.pick = pick
        let now = Date.now
        // Nothing older is kept, and the bound keeps building the range to a few dozen months
        kept = ReplayStats.oldestKept(now: now, calendar: .autoupdatingCurrent)...now
        _from = State(initialValue: now)
        _through = State(initialValue: now)
    }

    var body: some View {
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
        .cappedTypeSize()
    }
}
