import Foundation

/// Another account's pins and folders, set aside while a different one is signed in
struct ParkedPins: Codable, Equatable, Sendable {
    let account: Account
    let pinned: [Card]
    let folders: [PlaylistFolder]

    init(account: Account, pinned: [Card], folders: [PlaylistFolder]) {
        (self.account, self.pinned, self.folders) = (account, pinned, folders)
    }

    /// A pin or folder that won't read loses only itself
    init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        account = try file.decode(Account.self, forKey: .account)
        pinned = file.readEach(.pinned) ?? []
        folders = file.readEach(.folders) ?? []
    }
}
