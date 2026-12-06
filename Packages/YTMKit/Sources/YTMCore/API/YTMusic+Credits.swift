import Foundation

/// One heading of the song credits in the app language, and the names under it
public struct Credit: Equatable, Sendable {
    public let role: String
    public let names: [String]
}

extension YTMusic {
    /// Empty when YouTube has none, as for every video
    @concurrent
    public func credits(videoId: String) async throws -> [Credit] {
        do {
            return Credit.list(in: try await innerTube.browse("MPTC" + Self.videoId(videoId), authenticated: false))
        } catch let error as YTMError where error.status == 404 {
            // Plain channel videos have no credits page at all
            return []
        }
    }
}

extension Credit {
    /// The dialog's sections, names coming as runs between newline runs
    static func list(in response: JSON) -> [Credit] {
        response["onResponseReceivedActions"].array.flatMap { $0["openPopupAction", "popup", "dismissableDialogRenderer", "sections"].array }
            .compactMap { item in
                let section = item["dismissableDialogContentSectionRenderer"]
                guard let role = section["title"].text?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty else { return nil }
                let names = (section["subtitle"].text ?? "").split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                return names.isEmpty ? nil : Credit(role: role, names: names)
            }
    }
}
