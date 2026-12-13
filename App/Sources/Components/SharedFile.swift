import Foundation

extension URL {
    private nonisolated static let trimChars = CharacterSet(charactersIn: ". ")

    /// A new file named for `title` in a tmp folder of its own, which `LyricVideo.discard` removes once shared
    nonisolated static func sharedFile(named title: String, extension ext: String) throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // AirDrop and Files show the name, a leading dot would hide it and a long one fails the writer
        let name = title.replacing(/[\/:]/, with: "-").trimmingCharacters(in: trimChars)
        return folder.appending(path: "\(name.isEmpty ? "Lily" : String(name.prefix(60))).\(ext)")
    }
}
