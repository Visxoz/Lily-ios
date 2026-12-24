import Foundation
import os

/// YouTube offers Premium formats (256 kbps) only to signed-in web clients, whose URLs its player script scrambles.
struct PremiumResolver: Sendable {
    let innerTube: InnerTube
    let player: PlayerScript

    /// Formats only Premium accounts get, 256 kbps Opus and AAC
    static let premiumItags = [774, 141]
    /// Web clients that skip PO tokens for Premium accounts, in order of trial
    static let clients: [ClientProfile] = [.webRemix, .webCreator]

    enum Choice: Equatable {
        case play(Format)
        case noAudio
        /// Signed in without `anyFormat`, and no Premium format plays.
        case notPremium
    }

    /// With `anyFormat`, a known Premium account or last resort takes the web client's best within `maxKbps`
    func resolve(
        videoId: String, signedIn: Bool, anyFormat: Bool, maxKbps: Int?, wantTracking: Bool = true
    ) async throws -> PremiumOutcome {
        let clock = ContinuousClock()
        let started = clock.now
        var errors: [any Error] = []
        // one client at a time, so a signed-in account only sends a second player request when the first fails
        for client in Self.clients {
            let response: PlayerResponse
            do {
                // Read either side of the request, so an account switched meanwhile keeps nothing
                let login = if wantTracking && client == .webRemix { await PlayReport.login(innerTube.auth) } else { Int?.none }
                let json = try await request(videoId: videoId, as: client, wantTracking: wantTracking)
                response = try PlayerResponse(json: json)
                if let login, await PlayReport.login(innerTube.auth) == login {
                    PlayTrackings.shared.withLock { $0.keep(json, videoId: videoId, login: login, at: .now) }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as YTMError where error.kind == .network {
                // A dead network won't answer the second client either, fail fast instead of waiting twice
                errors.append(error)
                break
            } catch {
                Logger.premium.info("\(videoId, privacy: .private), \(client.name, privacy: .public) failed, \(String(describing: error), privacy: .private)")
                errors.append(error)
                continue
            }
            let requested = clock.now
            let itags = response.formats.map(\.itag)
            switch Self.choose(response.formats, signedIn: signedIn, anyFormat: anyFormat, maxKbps: maxKbps) {
            case .notPremium:
                Logger.premium.info("\(videoId, privacy: .private), \(client.name, privacy: .public) has no Premium version (\(itags, privacy: .public)), playing the free stream")
                return .noPremiumFormats
            case .noAudio:
                errors.append(StreamResolver.noAudio)
            case .play(let format):
                let url = try await Self.unscramble(format, with: player)
                Logger.premium.info("""
                    \(videoId, privacy: .private), \(client.name, privacy: .public) itag \(format.itag) \
                    (\(format.bitrate / 1000) kbps) of \(itags, privacy: .public), request \(requested - started, privacy: .public), \
                    unscramble \(clock.now - requested, privacy: .public)
                    """)
                var stream = makeStream(
                    format, url: url, userAgent: ClientProfile.browserUserAgent, response: response,
                    isPremium: Self.premiumItags.contains(format.itag)
                )
                stream.webClient = client.name
                return .stream(stream)
            }
        }
        // Reversed so the last client's answer wins
        throw StreamResolver.failure(errors.reversed())
    }

    /// Quotes the player's signature timestamp so the URLs match its scrambling, the token path asks signed out
    func request(
        videoId: String, as client: ClientProfile, authenticated: Bool = true, visitorData: String? = nil,
        wantTracking: Bool = true
    ) async throws -> JSON {
        Solver.warm(player.code)
        // Not retried because the next client is the retry, and never paused or watched so a song never waits 40 s
        let mask = if !authenticated {
            PlayerResponse.sabrFieldMask
        } else if client == .webRemix && wantTracking {
            PlayerResponse.premiumFieldMask
        } else {
            PlayerResponse.premiumFormatMask
        }
        return try await innerTube.post("player", body: [
            "playbackContext": [
                "contentPlaybackContext": [
                    "html5Preference": "HTML5_PREF_WANTS",
                    "signatureTimestamp": player.signatureTimestamp,
                ],
            ],
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true,
        ], client: client, authenticated: authenticated, visitorData: visitorData, retries: 0, watchesSession: false,
           fieldMask: mask, locale: .english)
    }

    /// Premium formats come first, a bitrate cap goes to the rest, and a Premium dub never beats the free original
    static func choose(_ formats: [Format], signedIn: Bool, anyFormat: Bool, maxKbps: Int?) -> Choice {
        if signedIn, maxKbps == nil, let format = bestAudio(formats, maxKbps: nil, keep: { premiumItags.contains($0.itag) }) {
            return .play(format)
        }
        if signedIn, !anyFormat { return .notPremium }
        return bestAudio(formats, maxKbps: maxKbps).map(Choice.play) ?? .noAudio
    }

    static func unscramble(_ format: Format, with player: PlayerScript) async throws -> URL {
        var signature: (value: String, parameter: String)?
        let address: String?
        if let url = format.url {
            address = url
        } else if let cipher = format.signatureCipher {
            let fields = formFields(cipher)
            guard let value = fields["s"] else { throw unreadable }
            address = fields["url"]
            signature = (value, fields["sp"] ?? "signature")
        } else {
            address = nil
        }
        guard let address else { throw unreadable }
        return try await unscramble(address: address, signature: signature, with: player)
    }

    /// Also SABR's address, whose `n` is scrambled as a format's is
    static func unscramble(
        address: String, signature: (value: String, parameter: String)?, with player: PlayerScript
    ) async throws -> URL {
        guard var parts = URLComponents(string: address) else { throw unreadable }
        // Reject disallowed hosts before running JavaScriptCore on the query parameters
        let initial = try allowed(parts.url)
        var query = parts.percentEncodedQueryItems ?? []
        let n = query.firstIndex { $0.name == "n" }
        let challenge = n.flatMap { query[$0].value?.removingPercentEncoding }
        guard challenge != nil || signature != nil else { return initial }
        let solved = try await player.solve(n: challenge, signature: signature?.value)
        if let n, let value = solved.n {
            query[n].value = encoded(value)
        }
        if let signature, let value = solved.signature {
            query.append(URLQueryItem(name: encoded(signature.parameter), value: encoded(value)))
        }
        parts.percentEncodedQueryItems = query
        return try allowed(parts.url)
    }

    private static func allowed(_ url: URL?) throws -> URL {
        guard let url, HTTP.isStream(url) else { throw unreadable }
        return url
    }

    /// `application/x-www-form-urlencoded` pairs, decoded.
    static func formFields(_ form: String) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in form.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ part: Substring) -> String? {
                (part.contains("+") ? part.replacing("+", with: " ") : part).removingPercentEncoding
            }
            guard let name = parts.first.flatMap(decode) else { continue }
            fields[name] = parts.count > 1 ? decode(parts[1]) : ""
        }
        return fields
    }

    /// All but unreserved characters, so a value is safe anywhere in a query.
    private static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static let unreadable = YTMError(.unplayable, String(localized: "YouTube's stream address couldn't be read."))
}
