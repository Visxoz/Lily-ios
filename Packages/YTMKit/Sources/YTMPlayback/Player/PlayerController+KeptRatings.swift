import Foundation
import YTMCore

/// A rating made with no connection, or cut off by an account switch, waiting to be sent
struct KeptRating: Codable, Sendable {
    let account: String
    let track: Track
    let rating: Rating
}

extension PlayerController {
    /// Any made before the file is read go after its own
    func loadKeptRatings() async {
        await keptRatingsLoader.load { [store] in
            await store.readUnlessLocked(from: .ratings, or: [KeptRating]())
        } apply: { [weak self] saved in
            guard let self else { return }
            let early = keptRatings
            keptRatings = saved
            early.forEach(keep)
        }
    }

    /// In place of any the song has waiting, as only the last counts
    func keep(_ kept: KeptRating) {
        keptRatings.removeAll { $0.track.id == kept.track.id && $0.account == kept.account }
        keptRatings.append(kept)
        saveKeptRatings()
    }

    func dropKeptRating(of id: String, account: String) {
        let count = keptRatings.count
        keptRatings.removeAll { $0.track.id == id && $0.account == account }
        if keptRatings.count != count { saveKeptRatings() }
    }

    private func saveKeptRatings() {
        if keptRatingsLoader.loaded { store.save(keptRatings, to: .ratings) }
    }

    func keptRating(of id: String) -> Rating? {
        keptRatings.first { $0.track.id == id && $0.account == account }?.rating
    }

    /// After a launch, a switch, or once the login's name is known
    public func followRatingAccount() async {
        account = await music.accountID
        // One rated since is newer
        for kept in keptRatings where kept.account == account && settings.ratings[kept.track.id] == nil {
            settings.setRating(kept.rating, for: kept.track.id)
            if kept.track.id == current?.id, rating != kept.rating { rating = kept.rating }
        }
        sendKeptRatings()
    }

    /// Sent once online, in tap order and ahead of any rating made meanwhile, stopping where the connection does
    func sendKeptRatings() {
        guard let account, downloads.online != false, !(keptRatingsLoader.loaded && keptRatings.isEmpty) else { return }
        let (music, previous) = (music, lastRating)
        lastRating = Task { [weak self] in
            _ = await previous?.value
            await self?.loadKeptRatings()
            for kept in self?.keptRatings ?? [] where kept.account == account {
                do {
                    try await music.rate(videoId: kept.track.id, kept.rating, as: account)
                    self?.rated(kept.track, kept.rating, by: account)
                } catch {
                    // Cancelled once signed in as someone else, so it waits for its own account
                    guard let error = error as? YTMError, !error.mayPass else { return nil }
                    self?.putBackRating(.none, over: kept.rating, of: kept.track.id)
                    self?.say(String(localized: "Couldn't rate the song: \(sentence(for: error))"))
                }
                self?.dropKeptRating(of: kept.track.id, account: account)
            }
            return nil
        }
    }
}

private extension YTMError {
    /// The same rating may be taken later, unlike one refused for the song itself
    var mayPass: Bool {
        switch kind {
        case .network, .notSignedIn: true
        case .http: status.map { $0 == 401 || $0 == 403 || $0 == 429 || $0 >= 500 } ?? true
        default: false
        }
    }
}
