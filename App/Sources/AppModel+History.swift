import Foundation
import UIKit
import YTMCore

/// Plays taken off History go at once, undone from the toast
extension AppModel {
    func removeFromLocalHistory(_ track: Track) {
        guard let removed = history.remove(track.id) else { return }
        showToast("Removed from history") { [history] in history.putBack(removed.track, at: removed.at) }
    }

    /// Off the phone's history too, YouTube's waits out the Undo as it has none
    func removeFromYouTubeHistory(_ track: Track, in model: PageModel) {
        guard let token = track.historyToken,
              let taken = editPage(.history, shown: model, { $0.takeHistoryRow(token) })
        else { return }
        let local = history.remove(track.id)
        let generation = accountGeneration
        let putBack: () -> Void = { [self] in
            if let local { history.putBack(local.track, at: local.at) }
            guard generation == accountGeneration else { return }
            editPage(.history, shown: model) { $0.putHistoryRow(taken.track, at: taken.at) }
        }
        // A fresh key, the row may be taken again while this timer runs
        let key = UUID()
        historyRemovals[key] = { [self, api] in
            guard generation == accountGeneration else { return }
            do {
                try await api.removeFromHistory(token: token)
            } catch {
                guard generation == accountGeneration else { return }
                putBack()
                showToast("Couldn't remove \u{201C}\(track.title)\u{201D}: \(sentence(for: error))")
            }
        }
        Task {
            // A second past the toast, so its Undo never comes after the request
            try? await Task.sleep(for: Self.toastFor + .seconds(1))
            await historyRemovals.removeValue(forKey: key)?()
        }
        showToast("Removed from history") { [self] in
            if historyRemovals.removeValue(forKey: key) != nil { putBack() }
        }
    }

    /// Before History loads or the app backgrounds, so YouTube has every removal
    func sendHistoryRemovals() async {
        guard !historyRemovals.isEmpty else { return }
        closeToast(undoing: false)
        let sending = historyRemovals.values.map { send in Task { await send() } }
        historyRemovals.removeAll()
        // Given back on expiry, as iOS ends an app still holding on
        if historyTime == .invalid {
            historyTime = UIApplication.shared.beginBackgroundTask(withName: "History") { [weak self] in
                self?.endHistoryTime()
            }
        }
        defer { endHistoryTime() }
        for task in sending { await task.value }
    }

    private func endHistoryTime() {
        guard historyTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(historyTime)
        historyTime = .invalid
    }
}
