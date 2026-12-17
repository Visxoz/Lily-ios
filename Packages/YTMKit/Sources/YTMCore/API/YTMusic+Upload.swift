import Foundation

extension YTMusic {
    /// As ytmusicapi's upload_song checks them, by extension
    public static let uploadTypes = ["mp3", "m4a", "wma", "flac", "ogg"]
    static let uploadLimit = 300 << 20
    /// Characters that would end or change the name in the form body, the rest sent as ytmusicapi sends them
    private static let formSafe = CharacterSet(charactersIn: "%&=+").inverted

    /// Sends a song file to the account's uploads, which list it once YouTube has processed it
    public func upload(_ file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await upload(file, session: HTTP.clips, progress: progress)
    }

    /// ytmusicapi's upload_song, a start answered with where to send the file, then the file in one request
    @concurrent
    func upload(_ file: URL, session: URLSession, progress: @escaping @Sendable (Double) -> Void) async throws {
        let size = try Self.checkUpload(file, size: try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let client = ClientProfile.webRemix
        let identity = await auth.identity
        guard identity.id != nil else {
            throw YTMError(.notSignedIn, String(localized: "Sign in to upload songs."))
        }
        // Uploads take no channel, so they'd land on the login's own one.
        guard identity.page == nil else {
            throw YTMError(.refused, String(localized: "Switch to your own channel to upload songs."))
        }
        guard let origin = client.origin, let account = try await auth.headers(origin: origin, for: identity) else {
            throw YTMError(.notSignedIn, String(localized: "Sign in to upload songs."))
        }
        var parts = URLComponents(string: "https://upload.youtube.com/upload/usermusic/http")
        parts?.queryItems = [URLQueryItem(name: "authuser", value: account["X-Goog-AuthUser"])]
        guard let url = parts?.url else { throw YTMError(.parse, String(localized: "The request couldn't be made.")) }
        // Uploads authenticate with cookies, avoiding a cold visitor_id round trip
        var headers = client.headers(visitorData: await innerTube.cachedVisitorData()).merging(account) { $1 }
        headers["Content-Type"] = "application/x-www-form-urlencoded;charset=utf-8"
        headers["X-Goog-Upload-Command"] = "start"
        headers["X-Goog-Upload-Header-Content-Length"] = String(size)
        headers["X-Goog-Upload-Protocol"] = "resumable"
        var start = URLRequest(url: url)
        start.httpMethod = "POST"
        start.httpBody = Self.uploadForm(file.lastPathComponent)
        start.allHTTPHeaderFields = headers
        let (_, answer) = try await HTTP.data(for: start, session: session)
        guard let link = answer.value(forHTTPHeaderField: "X-Goog-Upload-URL"), let target = URL(string: link) else {
            throw YTMError(.parse, String(localized: "YouTube didn't take the file."))
        }
        // It would carry the account's cookies
        guard HTTP.isYouTube(target.host()) else { throw YTMError.blocked }
        headers["X-Goog-Upload-Command"] = "upload, finalize"
        headers["X-Goog-Upload-Offset"] = "0"
        var send = URLRequest(url: target)
        send.httpMethod = "POST"
        send.allHTTPHeaderFields = headers
        try await HTTP.upload(send, fromFile: file, session: session, progress: progress)
    }

    /// The size, else refused before anything is sent, an unknown one too
    static func checkUpload(_ file: URL, size: Int?) throws -> Int {
        guard uploadTypes.contains(file.pathExtension.lowercased()) else {
            throw YTMError(.refused, String(localized: "YouTube Music takes MP3, M4A, WMA, FLAC and OGG files."))
        }
        guard let size, size > 0, size < uploadLimit else {
            throw YTMError(.refused, String(localized: "YouTube Music takes files under 300 MB."))
        }
        return size
    }

    static func uploadForm(_ name: String) -> Data {
        Data(("filename=" + (name.addingPercentEncoding(withAllowedCharacters: formSafe) ?? name)).utf8)
    }
}
