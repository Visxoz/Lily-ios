import Foundation
import UIKit
import YTMCore

/// Plays taken off History go at once, undone from the toast, as do the edits held behind it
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
        holdEdit(
            "Removed from history", touches: [.history],
            failure: { "Couldn't remove \u{201C}\(track.title)\u{201D}: \($0)" },
            send: { [api] in try await api.removeFromHistory(token: token) },
            putBack: { [self] _ in editPage(.history, shown: model) { $0.putHistoryRow(taken.track, at: taken.at) } },
            putBackLocal: { [history] in if let local { history.putBack(local.track, at: local.at) } }
        )
    }

    /// Shown at once and sent as its toast goes, so Undo never needs YouTube
    func holdEdit(
        _ message: LocalizedStringResource, touches routes: Set<Route>, failure: @escaping (String) -> LocalizedStringResource,
        send request: @escaping () async throws -> Void, putBack: @escaping (_ refused: Bool) -> Void,
        putBackLocal: @escaping () -> Void = {}, applied: @escaping () -> Void = {}
    ) {
        let generation = accountGeneration
        // A fresh key, the same thing may be taken again while this timer runs
        let key = UUID()
        heldEdits[key] = (routes, { [self] in
            guard generation == accountGeneration else { return }
            await settleEdit(request, of: generation, failure: failure, held: true, undo: {
                putBackLocal()
                putBack(true)
            }, applied: applied)
        })
        Task {
            // A second past the toast, so its Undo never comes after the request
            try? await Task.sleep(for: Self.toastFor + .seconds(1))
            startSend(key)
        }
        showToast(message) { [self] in
            guard heldEdits.removeValue(forKey: key) != nil else { return }
            putBackLocal()
            if generation == accountGeneration { putBack(false) }
        }
        toastEdit = key
    }

    /// Before a page they touch loads, the account changes or the app backgrounds, so YouTube has every held edit
    func sendHeldEdits(touching route: Route? = nil) async {
        let touched = { (routes: Set<Route>) in route.map { routes.contains($0) } ?? true }
        let due = heldEdits.filter { touched($0.value.routes) }.keys
        // Only when its Undo is one going, a held edit not due keeps its toast
        if let shown = toastEdit, due.contains(shown) { closeToast(undoing: false) }
        due.forEach(startSend)
        // Ones the timer already sent count too, as they're just as unanswered
        let sending = editSends.values.filter { touched($0.routes) }.map(\.task)
        guard !sending.isEmpty else { return }
        // An account change waits them out, as each retry signs with the cookie of the moment
        guard route != nil else {
            for task in sending { await task.value }
            return
        }
        // A page waits a while at most, the sends carrying on
        let (waited, wake) = AsyncStream<Void>.makeStream()
        Task {
            for task in sending { await task.value }
            wake.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: .seconds(3))
            wake.finish()
        }
        for await _ in waited {}
        timer.cancel()
    }

    /// Moves a held edit to the sending ones, whatever sent it
    private func startSend(_ key: UUID) {
        guard let held = heldEdits.removeValue(forKey: key) else { return }
        // Given back once the last send is answered, or on expiry, as iOS ends an app still holding on
        if heldTime == .invalid {
            heldTime = UIApplication.shared.beginBackgroundTask(withName: "Edits") { [weak self] in
                self?.endHeldTime()
            }
        }
        editSends[key] = (held.routes, Task {
            await held.send()
            editSends[key] = nil
            if editSends.isEmpty { endHeldTime() }
        })
    }

    private func endHeldTime() {
        guard heldTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(heldTime)
        heldTime = .invalid
    }
}
