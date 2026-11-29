import Foundation
import YTMCore

/// Plays taken off History go at once, with Undo on the toast while it shows
extension AppModel {
    func removeFromLocalHistory(_ track: Track) {
        guard let removed = history.remove(track.id) else { return }
        showToast("Removed from history") { [history] in history.putBack(removed.track, at: removed.at) }
    }

    /// The phone's history loses the song too, and as YouTube's has no undo the removal waits for the toast's Undo to
    /// go or History to reload, a refusal bringing the play back to both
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
        // Its own key, as the same row may be taken again once put back, while this one's timer still runs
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

    /// Before History loads or the app leaves the foreground, so YouTube has them all and their Undo goes, sent side
    /// by side so one slow answer holds up no other
    func sendHistoryRemovals() async {
        guard !historyRemovals.isEmpty else { return }
        closeToast(undoing: false)
        let sending = historyRemovals.values.map { send in Task { await send() } }
        historyRemovals.removeAll()
        for task in sending { await task.value }
    }
}
