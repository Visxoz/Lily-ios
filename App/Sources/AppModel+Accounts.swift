import Foundation
import YTMCore

extension AppModel {
    /// Paused first, so the old account's song doesn't play on into the new one.
    func switchAccount(to id: UUID) async {
        player.leaveJam()
        player.setPaused(true)
        await sendHeldEdits()
        guard await api.auth.activate(id) else { return }
        await accountChanged()
    }

    /// The active login by default, which signs out of it with the next one taking over.
    func removeAccount(_ id: UUID? = nil) async {
        let auth = api.auth
        if let id, await auth.activeID != id {
            await auth.remove(id)
            return
        }
        await signOut()
    }

    /// Once per login, shared by Settings and its search copy, as a login's channels don't change with the one picked
    func loadChannels(for login: UUID) {
        guard channels?.login != login else { return }
        channelsLoad?.cancel()
        channels = (login: login, list: [])
        channelsLoad = Task {
            let found = try? await api.channels()
            // Not the generation, which the switch that asked for these bumps after asking
            let still = await api.auth.activeID == login
            guard !Task.isCancelled else { return }
            // A failure, or a switch meanwhile making these another login's, is fetched again next time
            channels = still ? found.map { (login: login, list: $0) } : nil
        }
    }

    /// `page` nil is the login's own channel.
    func chooseChannel(_ page: String?) async {
        player.leaveJam()
        player.setPaused(true)
        await sendHeldEdits()
        guard await api.auth.choose(page: page) else { return }
        await accountChanged()
    }
}
