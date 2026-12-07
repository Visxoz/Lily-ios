import Foundation
import YTMCore

extension AppModel {
    func folder(_ id: UUID) -> PlaylistFolder? {
        folders.first { $0.id == id }
    }

    func folder(of card: Card) -> PlaylistFolder? {
        guard filed.contains(card.id) else { return nil }
        return folders.first { $0.playlists.contains(where: card.matches) }
    }

    /// Out of any other folder
    func file(_ card: Card, in id: UUID) {
        guard let account else { return }
        settings.value.file(card, in: id, for: account)
    }

    /// Filing `card`, else opened empty to fill
    func newFolder(named name: String, filing card: Card?) {
        guard let account, let folder = settings.value.addFolder(named: name, filing: card, for: account) else { return }
        if card == nil { sheet = .fillFolder(folder.id) } else { showToast("Moved to \u{201C}\(folder.name)\u{201D}") }
    }

    /// Untouched unless filed, as `unpin`
    func unfile(_ card: Card) {
        if isFiled(card) { settings.value.unfile(card) }
    }

    func retitleFiled(_ id: String, to title: String) {
        if isFiled(Card(kind: .playlist, id: id, title: title)) { settings.value.retitle(playlist: id, to: title) }
    }

    /// From the settings, not the mirror, so it holds before the account loads
    private func isFiled(_ card: Card) -> Bool {
        settings.value.folders.contains { $0.playlists.contains(where: card.matches) }
    }

    func renameFolder(_ id: UUID, to name: String) {
        settings.value.renameFolder(id, to: name)
    }

    /// Its playlists go back to Library
    func deleteFolder(_ folder: PlaylistFolder) {
        settings.value.removeFolder(folder.id)
        leave(.folder(folder.id))
        showToast("Deleted \u{201C}\(folder.name)\u{201D}")
    }
}

extension PlaylistFolder {
    var countLabel: String { String(localized: "\(playlists.count) playlists") }
}
