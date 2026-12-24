import Foundation

/// YouTube decides what to send by the client: the web client gets pages, some apps get plain stream URLs, and the
/// Android app gets timed lyrics.
struct ClientProfile: Sendable, Hashable {
    struct Device: Sendable, Hashable {
        let make: String
        let model: String
        let osName: String
        let osVersion: String
    }

    /// `context.client.clientName`, unless `wireName` is set. Cut-offs and failures go by it, so no two share one
    let name: String
    /// What YouTube calls it, where another version already has that as its `name`
    var wireName: String?
    /// The same client's number, for `X-YouTube-Client-Name`.
    let id: String
    /// Requests send `version`
    let builtVersion: String
    let host: String
    let userAgent: String
    /// Sent as `Origin`; app clients on Android send none.
    let origin: String?
    let device: Device?
    let androidSdkVersion: Int?
    /// It takes the account's cookies and, signed out, the consent cookie a browser that dismissed YouTube's banner
    /// sends.
    let isWeb: Bool

    /// WEB_REMIX's is kept current from music.youtube.com, the rest are as built
    var version: String {
        id == "67" ? RemixVersion.current ?? builtVersion : builtVersion
    }

    func url(_ endpoint: String) -> URL? {
        let isPlainPath = endpoint.utf8.allSatisfy { b in
            (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57)
                || b == UInt8(ascii: "/") || b == UInt8(ascii: "_") || b == UInt8(ascii: "-")
        }
        if isPlainPath {
            return URL(string: "https://\(host)/youtubei/v1/\(endpoint)?prettyPrint=false")
        }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.path = "/youtubei/v1/" + endpoint
        parts.queryItems = [URLQueryItem(name: "prettyPrint", value: "false")]
        return parts.url
    }

    func context(hl: String, gl: String? = nil, visitorData: String?) -> [String: Any] {
        var client: [String: Any] = ["clientName": wireName ?? name, "clientVersion": version, "hl": hl]
        if let gl { client["gl"] = gl }
        if let visitorData { client["visitorData"] = visitorData }
        if let device {
            client["deviceMake"] = device.make
            client["deviceModel"] = device.model
            client["osName"] = device.osName
            client["osVersion"] = device.osVersion
            client["userAgent"] = userAgent
        }
        if let androidSdkVersion { client["androidSdkVersion"] = androidSdkVersion }
        return client
    }

    func headers(visitorData: String?) -> [String: String] {
        var headers = [
            "Content-Type": "application/json",
            "User-Agent": userAgent,
            "X-YouTube-Client-Name": id,
            "X-YouTube-Client-Version": version,
        ]
        if let origin {
            headers["Origin"] = origin
            if isWeb { headers["Referer"] = origin + "/" }
        }
        if let visitorData { headers["X-Goog-Visitor-Id"] = visitorData }
        return headers
    }
}

extension ClientProfile {
    static let browserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36"

    /// Every page, the library and, with Premium, the 256 kbps formats. The version is the site's own of November 2026.
    static let webRemix = ClientProfile(
        name: "WEB_REMIX", id: "67", builtVersion: "1.20261110.04.00", host: "music.youtube.com",
        userAgent: browserUserAgent, origin: "https://music.youtube.com", device: nil,
        androidSdkVersion: nil, isWeb: true
    )

    /// YouTube Studio, the second web client the Premium path tries.
    static let webCreator = ClientProfile(
        name: "WEB_CREATOR", id: "62", builtVersion: "1.20260708.06.00", host: "www.youtube.com",
        userAgent: browserUserAgent, origin: "https://www.youtube.com", device: nil,
        androidSdkVersion: nil, isWeb: true
    )

    /// YouTube's own website, whose guide holds the account's current picture. The version is the site's own of
    /// November 2026.
    static let web = ClientProfile(
        name: "WEB", id: "1", builtVersion: "2.20261112.10.00", host: "www.youtube.com",
        userAgent: browserUserAgent, origin: "https://www.youtube.com", device: nil,
        androidSdkVersion: nil, isWeb: true
    )

    /// Given lyrics line by line with their timings, and the only client `/next` tells AI songs to, from 9.40 on.
    static let androidMusic = ClientProfile(
        name: "ANDROID_MUSIC", id: "21", builtVersion: "9.46.51", host: "music.youtube.com",
        userAgent: "com.google.android.apps.youtube.music/9.46.51 (Linux; U; Android 14) gzip",
        origin: nil, device: nil, androidSdkVersion: 34, isWeb: false
    )

    /// The free stream path's first choice, YouTube hands it plain URLs and music.youtube.com reuses browse's connection
    static let visionOS = ClientProfile(
        name: "VISIONOS", id: "101", builtVersion: "1.02", host: "music.youtube.com",
        userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        origin: "https://music.youtube.com",
        device: Device(make: "Apple", model: "RealityDevice17,1", osName: "visionOS", osVersion: "26.5.23O471"),
        androidSdkVersion: nil, isWeb: false
    )

    /// Plays whole songs for most visitor IDs `visionOS` is cut off on, in the same formats. Behind it, as YouTube turns
    /// some IDs away from this one with a 400
    static let olderVisionOS = ClientProfile(
        name: "VISIONOS 0.1", wireName: "VISIONOS", id: "101", builtVersion: "0.1", host: "music.youtube.com",
        userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_6) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15",
        origin: "https://music.youtube.com",
        device: Device(make: "Apple", model: "RealityDevice14,1", osName: "VISION_OS", osVersion: "1.3"),
        androidSdkVersion: nil, isWeb: false
    )

    /// YouTube's producer app for iPhone, AAC only but whole songs without a PO token, kept on www.youtube.com so
    /// the fallback has its own host
    static let iOSProducer = ClientProfile(
        name: "IOS_PRODUCER", id: "92", builtVersion: "0.147.945", host: "www.youtube.com",
        userAgent: "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        origin: "https://www.youtube.com",
        device: Device(make: "Apple", model: "iPhone16,2", osName: "iPhone", osVersion: "18.3.2.22D82"),
        androidSdkVersion: nil, isWeb: false
    )

    /// Clients googlevideo serves past the first megabyte without a PO token, more than one as YouTube tends to change
    /// one at a time
    static let plainStreamClients: [ClientProfile] = [.visionOS, .olderVisionOS, .iOSProducer]

    /// Asked after the token path, as their AAC is below the Opus it and visionOS give
    static let lesserStreamClients: [ClientProfile] = [.iOSProducer]
}

/// The browser the sign-in page and Spotify's requests pass as.
public enum Browser {
    /// Mac Safari: Google's desktop sign-in goes straight to YouTube Music, and both sites refuse bare clients.
    public static let userAgent: String = {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/\(os.majorVersion).\(os.minorVersion) Safari/605.1.15"
    }()

    /// This device's own Safari: BotGuard runs in WebKit, and a token minted under another browser's name is refused.
    static let safari: String = {
        #if os(iOS)
            let os = ProcessInfo.processInfo.operatingSystemVersion
            return "Mozilla/5.0 (iPhone; CPU iPhone OS \(os.majorVersion)_\(os.minorVersion) like Mac OS X) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/\(os.majorVersion).\(os.minorVersion) Mobile/15E148 Safari/604.1"
        #else
            return userAgent
        #endif
    }()
}
