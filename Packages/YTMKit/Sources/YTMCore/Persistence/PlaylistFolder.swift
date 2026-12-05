import Foundation

/// Library's playlists grouped on the phone, as YouTube Music has no folders
public struct PlaylistFolder: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    /// First filed first
    public var playlists: [Card]

    init(name: String, playlists: [Card]) {
        id = UUID()
        self.name = name
        self.playlists = playlists
    }

    /// A playlist that won't read loses only itself
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        id = try file.decode(UUID.self, forKey: .id)
        name = try file.decode(String.self, forKey: .name)
        playlists = file.readEach(.playlists) ?? []
    }
}
