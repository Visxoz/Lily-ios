import Foundation
import Network
import os

/// The user's own HTTP or SOCKS5 proxy, or none at all, kept in the Keychain as its address may hold a password.
/// Without a choice, every session follows the proxy set in iOS.
public enum Proxy: Sendable {
    /// What the user picks, a custom address is the one typed to save, and the one shown, without any password.
    public enum Choice: Equatable, Sendable {
        case system, direct
        case custom(String)
    }

    enum Mode: Equatable, Sendable {
        case system, direct
        case custom(Address)

        var choice: Choice {
            switch self {
            case .system: .system
            case .direct: .direct
            case .custom(let proxy): .custom(proxy.shown)
            }
        }

        func apply(to config: URLSessionConfiguration) {
            switch self {
            case .system: break
            // Empty rather than nil, which is what skips iOS's proxy
            case .direct: config.connectionProxyDictionary = [:]
            case .custom(let proxy): config.proxyConfigurations = [Proxy.configuration(for: proxy)]
            }
        }
    }

    struct Address: Equatable, Sendable {
        let scheme: String
        /// Without an IPv6 address's brackets.
        let host: String
        let port: UInt16
        let user: String?
        let password: String?

        /// Scheme, host and port, leaving out any user name and password.
        var shown: String {
            "\(scheme)://\(host.contains(":") ? "[\(host)]" : host):\(port)"
        }
    }

    static let keychainKey = "proxy"
    /// Saved for no proxy at all, which older builds refuse as an address and so follow iOS, as Windows does.
    static let direct = "direct://"
    private static let log = Logger(subsystem: "Lily", category: "proxy")

    /// Read once, by the first session made, as each takes it then: a new one applies from the next start.
    static let inUse: Mode = {
        do throws(YTMError) {
            let mode = try read(Keychain.data(for: keychainKey))
            switch mode {
            case .system: break
            case .direct: log.info("connecting without a proxy")
            case .custom(let proxy): log.info("connecting through the proxy at \(proxy.shown, privacy: .private)")
            }
            return mode
        } catch {
            log.warning("ignoring the saved proxy: \(error.message, privacy: .public)")
            return .system
        }
    }()

    static func read(_ saved: Data?) throws(YTMError) -> Mode {
        guard let saved else { return .system }
        let text = String(decoding: saved, as: UTF8.self)
        return try text == direct ? .direct : .custom(parse(text, saved: true))
    }

    /// A custom proxy looks names up itself, so the phone's own answers say nothing of where it connects
    static var resolvesNames: Bool {
        if case .custom = inUse { true } else { false }
    }

    /// For every session. The first call touches the Keychain, so never on the main actor.
    public static func apply(to config: URLSessionConfiguration) {
        inUse.apply(to: config)
    }

    /// For the main actor's web views, which can't go direct, so follow iOS but for a custom proxy.
    @concurrent
    public static func loadConfigurations() async -> [ProxyConfiguration] {
        if case .custom(let proxy) = inUse { [configuration(for: proxy)] } else { [] }
    }

    /// The choice saved, and whether it waits for the next start.
    @concurrent
    public static func saved() async -> (choice: Choice, pending: Bool) {
        let mode = (try? read(Keychain.data(for: keychainKey))) ?? .system
        return (mode.choice, mode != inUse)
    }

    /// For the next start. Returns it as shown, and whether it differs from the one in use, credentials included.
    @concurrent
    public static func save(_ choice: Choice) async throws(YTMError) -> (choice: Choice, pending: Bool) {
        let mode: Mode
        let saved: Data?
        switch choice {
        case .system: (mode, saved) = (.system, nil)
        case .direct: (mode, saved) = (.direct, Data(direct.utf8))
        case .custom(let text): (mode, saved) = (.custom(try parse(text)), Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        }
        guard Keychain.set(saved, for: keychainKey) else {
            throw saved == nil
                ? YTMError(.refused, String(localized: "Couldn't clear the saved proxy."))
                : YTMError(.refused, String(localized: "Couldn't save the proxy."))
        }
        return (mode.choice, mode != inUse)
    }

    /// HTTP, HTTPS or SOCKS5, with a host and a port. Without a scheme, HTTP.
    /// One already `saved` may have a path or a bare host, as older versions took both and it must still apply.
    static func parse(_ text: String, saved: Bool = false) throws(YTMError) -> Address {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A sign-in's @, # or / otherwise end the user name or password early.
        let notAnAddress: LocalizedStringResource = text.contains("@")
            ? "That isn't a proxy address. Write @, # or / in a user name or password as %40, %23 or %2F."
            : "That isn't a proxy address, like http://127.0.0.1:8080."
        let bare = !text.contains("://")
        // As on Windows, a sign-in's spaces and stray @ are encoded, and a host outside ASCII becomes punycode.
        guard let parts = URLComponents(string: bare ? "http://" + text : text),
              let scheme = parts.scheme?.lowercased() else { throw YTMError(.refused, String(localized: notAnAddress)) }
        var host = parts.encodedHost ?? ""
        // Windows' parser refuses an empty host outright, but for a bare socks5:// or socks5h://.
        if host.isEmpty, parts.port != nil || parts.user != nil || ["http", "https", "ftp", "ws", "wss"].contains(scheme) {
            throw YTMError(.refused, String(localized: notAnAddress))
        }
        guard ["http", "https", "socks5", "socks5h"].contains(scheme) else {
            throw YTMError(.refused, String(localized: "Use an http:// or socks5:// address."))
        }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty else { throw YTMError(.refused, String(localized: "The address needs a host.")) }
        // A host with a space or the like is typed words, not an address missing its port, as on Windows.
        let isBareAddress = ["", "/"].contains(parts.percentEncodedPath) && parts.query == nil && parts.fragment == nil
        guard saved || isBareAddress,
              !(parts.host ?? "").unicodeScalars.contains(where: { $0.isASCII && !CharacterSet.urlHostAllowed.contains($0) }) else {
            throw YTMError(.refused, String(localized: notAnAddress))
        }
        // SOCKS has no port to assume, nor does a bare address, as ftp:/x would read as host ftp on port 80.
        guard let port = bare && !saved ? parts.port : parts.port ?? ["http": 80, "https": 443][scheme], port > 0 else {
            throw YTMError(.refused, String(localized: "The address needs a port, like :1080."))
        }
        // A URI can't hold a percent-encoded host, and only http and https turn one outside ASCII into punycode.
        guard let port = UInt16(exactly: port), !host.contains("%"), scheme.hasPrefix("http") || parts.host == parts.encodedHost else {
            throw YTMError(.refused, String(localized: notAnAddress))
        }
        return Address(scheme: scheme, host: host.lowercased(), port: port, user: parts.user, password: parts.password)
    }

    /// Every request is HTTPS, so an HTTP proxy is asked to CONNECT. SOCKS5 resolves names through the proxy either
    /// way, so socks5 and socks5h behave alike.
    static func configuration(for proxy: Address) -> ProxyConfiguration {
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(proxy.host), port: NWEndpoint.Port(integerLiteral: proxy.port))
        let configuration = proxy.scheme.hasPrefix("socks5")
            ? ProxyConfiguration(socksv5Proxy: endpoint)
            : ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: proxy.scheme == "https" ? NWProtocolTLS.Options() : nil)
        if let user = proxy.user, !user.isEmpty {
            configuration.applyCredential(username: user, password: proxy.password ?? "")
        }
        return configuration
    }
}
