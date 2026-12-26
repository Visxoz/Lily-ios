import Foundation

extension HTTP {
    /// Allowed with their subdomains.
    private static let domains = [
        "youtube.com",
        "googlevideo.com",
        "ytimg.com",
        "googleusercontent.com",
        "ggpht.com",
        // Built-in artwork, such as Liked music's.
        "gstatic.com",
    ]
    /// Exact hosts only, scrobblers, Discord, Apple Music, Spotify, Deezer, Tidal, the lyrics sites and GitHub's API
    private static let hosts: Set<String> = [
        "ws.audioscrobbler.com", "www.last.fm", "api.listenbrainz.org", "api.github.com",
        "discord.com", "cdn.discordapp.com",
        "music.apple.com", "amp-api.music.apple.com", "mvod.itunes.apple.com",
        "is1-ssl.mzstatic.com", "is2-ssl.mzstatic.com", "is3-ssl.mzstatic.com", "is4-ssl.mzstatic.com", "is5-ssl.mzstatic.com",
        "open.spotify.com", "open.spotifycdn.com", "api-partner.spotify.com", "spclient.wg.spotify.com", "canvaz.scdn.co",
        "api.deezer.com", "api.tidal.com", "resources.tidal.com",
        "lrc.red", "lrclib.net", "mobileservice.kugou.com", "krcs.kugou.com", "lyrics.api.dacubeking.com", "music.163.com",
        Shazam.host,
        // SponsorBlock's parts to skip
        "sponsor.ajay.app",
    ]
    /// Fetched only by callers naming it, never from a response
    static let githubFiles = "raw.githubusercontent.com"

    private static let httpsScheme = Array("https".utf8)
    private static let wssScheme = Array("wss".utf8)
    static let hexDigits = Array("0123456789ABCDEF".utf8)

    private static func matchesASCII(_ text: String, lowercase expected: [UInt8]) -> Bool {
        let utf8 = text.utf8
        guard utf8.count == expected.count else { return false }
        var i = utf8.startIndex
        for target in expected {
            var byte = utf8[i]
            if byte >= 65, byte <= 90 { byte |= 0x20 }
            guard byte == target else { return false }
            utf8.formIndex(after: &i)
        }
        return true
    }

    /// The host of a URL with no userinfo on the default TLS port, as anything else could smuggle a request elsewhere
    private static func plainHost(of url: URL, scheme expected: [UInt8]) -> String? {
        guard let scheme = url.scheme, matchesASCII(scheme, lowercase: expected),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host(), !host.isEmpty
        else { return nil }
        return host
    }

    static func isSameHost(_ lhs: String, _ rhs: String) -> Bool {
        lhs.lowercased() == rhs.lowercased()
    }

    /// `extra` is one more exact host, for this request alone
    static func isAllowed(_ url: URL, allowing extra: String? = nil) -> Bool {
        guard let rawHost = plainHost(of: url, scheme: httpsScheme) else { return false }
        if domains.contains(where: { HostAllowlist.isHost(rawHost, within: $0) }) { return true }
        if let extra, isSameHost(rawHost, extra) { return true }
        let host = rawHost.utf8.allSatisfy({ $0 < 0x80 && !($0 >= 65 && $0 <= 90) }) ? rawHost : rawHost.lowercased()
        return hosts.contains(host)
    }

    /// A stream's own URL, which only Google's video hosts serve
    static func isStream(_ url: URL) -> Bool {
        plainHost(of: url, scheme: httpsScheme).map { HostAllowlist.isHost($0, within: "googlevideo.com") } ?? false
    }

    /// A lossless stream's URL, which Monochrome points at whatever storage it uses: a public DNS name only, never
    /// an IP or a private-network name, nor one of Lily's allowlisted hosts or Google's; where it resolves is checked apart
    static func isLosslessStream(_ url: URL) -> Bool {
        guard let host = plainHost(of: url, scheme: httpsScheme)?.lowercased(), isPublicName(host) else { return false }
        return !isAllowed(url)
    }

    /// Names only private networks or nothing resolve under
    private static let privateSuffixes = [
        "local", "localhost", "internal", "lan", "home", "home.arpa", "intranet", "corp", "test", "invalid", "example", "onion",
    ]

    /// Two or more labels of a–z, 0–9 and inner hyphens under a letters-only TLD, which rules out an IP literal in
    /// any form, a single label and a trailing dot
    static func isPublicName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, let tld = labels.last, tld.utf8.count >= 2,
              tld.utf8.allSatisfy({ (97...122).contains($0) }),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              })
        else { return false }
        return !privateSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Discord's gateway only, over TLS on the standard port, as Jam's relay has its own check below
    static func isAllowedSocket(_ url: URL) -> Bool {
        plainHost(of: url, scheme: wssScheme).map { HostAllowlist.isHost($0, within: "discord.gg") } ?? false
    }

    static func isJamRelay(_ url: URL) -> Bool {
        guard let host = plainHost(of: url, scheme: wssScheme) else { return false }
        return isSameHost(host, JamConfiguration.relayHost)
    }

    /// youtube.com or a subdomain: the only hosts sent or let set the account's cookies.
    static func isYouTube(_ host: String?) -> Bool {
        host.map { HostAllowlist.isHost($0, within: "youtube.com") } ?? false
    }
}

/// The audio engine can't import YTMCore, so the player checks each stream URL, refreshed ones too, here.
public enum HostAllowlist {
    public static func allows(_ url: URL) -> Bool { HTTP.isStream(url) }
    public static func allowsLossless(_ url: URL) -> Bool { HTTP.isLosslessStream(url) }

    /// `host` is `domain` or one of its subdomains, whatever the case of either.
    public static func isHost(_ host: some StringProtocol, within domain: String) -> Bool {
        let hostUTF8 = host.utf8
        let domainUTF8 = domain.utf8
        let hostCount = hostUTF8.count
        let domainCount = domainUTF8.count
        guard domainCount > 0 else { return false }
        func fallback() -> Bool {
            let (hLower, dLower) = (host.lowercased(), domain.lowercased())
            return !hLower.hasPrefix(".") && (hLower == dLower || hLower.hasSuffix("." + dLower))
        }
        guard hostCount >= domainCount else {
            return (hostUTF8.contains(where: { $0 >= 0x80 }) || domainUTF8.contains(where: { $0 >= 0x80 })) ? fallback() : false
        }
        let offset = hostCount - domainCount
        var hostIndex = hostUTF8.startIndex
        if offset > 0 {
            let dotIndex = hostUTF8.index(hostIndex, offsetBy: offset - 1)
            guard dotIndex > hostUTF8.startIndex, hostUTF8[hostUTF8.startIndex] != UInt8(ascii: "."), hostUTF8[dotIndex] == UInt8(ascii: ".") else {
                return (hostUTF8.contains(where: { $0 >= 0x80 }) || domainUTF8.contains(where: { $0 >= 0x80 })) ? fallback() : false
            }
            hostIndex = hostUTF8.index(after: dotIndex)
        }
        var domainIndex = domainUTF8.startIndex
        while domainIndex < domainUTF8.endIndex {
            var h = hostUTF8[hostIndex]
            var d = domainUTF8[domainIndex]
            // Non-ASCII hosts fall back to Unicode lowercasing
            if h >= 0x80 || d >= 0x80 { return fallback() }
            if h >= 65, h <= 90 { h |= 0x20 }
            if d >= 65, d <= 90 { d |= 0x20 }
            guard h == d else { return false }
            hostUTF8.formIndex(after: &hostIndex)
            domainUTF8.formIndex(after: &domainIndex)
        }
        return true
    }
}
