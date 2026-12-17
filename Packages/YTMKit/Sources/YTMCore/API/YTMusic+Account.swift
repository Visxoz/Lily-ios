import Foundation
import os

extension YTMusic {
    /// Nil when signed out, or when YouTube no longer takes the session. The picture comes from the guide, as the
    /// menu has been seen to keep serving the one before a change.
    @concurrent
    public func account() async throws -> Account? {
        let identity = await auth.identity
        guard identity.id != nil else { return nil }
        return try await apiCache.accounts.value(for: identity) { [innerTube] in
            async let guide = try? innerTube.post(
                "guide", client: .web, watchesSession: false, fieldMask: Account.guideFieldMask, identity: identity
            )
            let menu = try await innerTube.post("account/account_menu", fieldMask: Account.menuFieldMask, identity: identity)
            return Account(menu: menu, guidePhoto: Account.photo(await guide?["userProfile", "accountPhoto", "thumbnails"] ?? .missing))
        }
    }

    /// The channels the signed-in Google account can act as, from the list YouTube's own account switcher asks for.
    @concurrent
    public func channels() async throws -> [AccountChannel] {
        guard await auth.isSignedIn else { return [] }
        let list = try await innerTube.post(
            "account/accounts_list",
            body: ["requestType": "ACCOUNTS_LIST_REQUEST_TYPE_CHANNEL_SWITCHER", "callCircumstance": "SWITCHING_USERS_FULL"],
            client: .web, watchesSession: false, fieldMask: FieldMasks.accountsList
        )
        return AccountChannel.list(in: list)
    }

    /// Asks Google for fresh session cookies, as an open YouTube tab does every few minutes: nothing else renews the
    /// app's own session. Does nothing signed out; a failure is only logged.
    @concurrent
    public func renewSignIn() async {
        guard let cookie = await auth.sessionCookie, let url = URL(string: "https://accounts.youtube.com/RotateCookies") else {
            return
        }
        // Before the request, so a refused one still waits the hour and the renewal loop never spins.
        await auth.noteRenewal()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.assumesHTTP3Capable = true
        // YouTube calls it from a frame on accounts.youtube.com.
        request.allHTTPHeaderFields = [
            "User-Agent": ClientProfile.browserUserAgent, "Origin": "https://accounts.youtube.com",
            "Content-Type": "application/json", "Cookie": cookie,
        ]
        request.httpBody = Data(#"[000,"-0000000000000000000"]"#.utf8)
        do {
            let (_, response) = try await HTTP.data(for: request)
            await auth.take(response, sent: cookie)
        } catch {
            GoogleAuth.log.warning("Couldn't renew the sign-in: \(sentence(for: error), privacy: .public)")
        }
    }

    /// Checks the stored cookie with YouTube via a masked account menu call, nil when signed out or unreachable
    @concurrent
    public func isSessionValid() async -> Bool? {
        guard await auth.isSignedIn else { return nil }
        return await Self.sessionValidity {
            try await innerTube.post(
                "account/account_menu",
                body: [:],
                authenticated: true,
                watchesSession: false,
                fieldMask: Account.sessionFieldMask
            )
        }
    }

    static func sessionValidity(fetch: () async throws -> JSON) async -> Bool? {
        do {
            return Account.isSignedIn(menu: try await fetch())
        } catch let error as YTMError where error.status == 401 {
            return false
        } catch {
            GoogleAuth.log.warning("Couldn't check the sign-in: \(sentence(for: error), privacy: .public)")
            return nil
        }
    }
}

extension Account {
    static let guideFieldMask = "userProfile.accountPhoto.thumbnails(url,width)"
    private static let accountHeaderMask =
        "actions.openPopupAction.popup.multiPageMenuRenderer.header.activeAccountHeaderRenderer"
    static let menuFieldMask =
        "\(accountHeaderMask)(accountName,channelHandle,accountPhoto.thumbnails(url,width)),\(FieldMasks.signedInOnly)"
    static let sessionFieldMask =
        "\(accountHeaderMask).accountName,\(FieldMasks.signedInOnly)"

    /// Nil when the menu is a signed-out one.
    init?(menu: JSON, guidePhoto: String?) {
        let header = Self.header(in: menu)
        guard let name = header["accountName"].text, !name.isEmpty else { return nil }
        self.init(
            name: name,
            handle: header["channelHandle"].text.flatMap { $0.isEmpty ? nil : $0 },
            photo: guidePhoto ?? Self.photo(header["accountPhoto", "thumbnails"])
        )
    }

    /// True when the account menu answers signed in with a non-empty account name
    static func isSignedIn(menu: JSON) -> Bool {
        guard !Renderers.answeredSignedOut(menu) else { return false }
        let name = header(in: menu)["accountName"].text
        return name?.isEmpty == false
    }

    private static func header(in menu: JSON) -> JSON {
        for action in menu["actions"].array {
            let header = action["openPopupAction", "popup", "multiPageMenuRenderer", "header", "activeAccountHeaderRenderer"]
            if header.exists { return header }
        }
        return .missing
    }

    /// As a JPEG: an animated picture otherwise comes as a GIF, which artwork isn't decoded from.
    static func photo(_ thumbnails: JSON) -> String? {
        let largest = thumbnails.array.max { ($0["width"].int ?? 0) < ($1["width"].int ?? 0) }
        guard let url = largest?["url"].string else { return nil }
        return url.contains("=") && !url.hasSuffix("-rj") ? url + "-rj" : url
    }
}

extension AccountChannel {
    /// `actions[].getMultiPageMenuAction.menu.multiPageMenuRenderer.sections[]` down to each `accountItem`, disabled
    /// ones and any with an odd page ID are left out.
    static func list(in response: JSON) -> [AccountChannel] {
        let items = response["actions"].array
            .flatMap { $0["getMultiPageMenuAction", "menu", "multiPageMenuRenderer", "sections"].array }
            .flatMap { $0["accountSectionListRenderer", "contents"].array }
            .flatMap { $0["accountItemSectionRenderer", "contents"].array }
            .map { $0["accountItem"] }
        return items.compactMap { item in
            guard item["isDisabled"].bool != true, let name = item["accountName"].text, !name.isEmpty else { return nil }
            let tokens = item["serviceEndpoint", "selectActiveIdentityEndpoint", "supportedTokens"].array
            let page = tokens.lazy.compactMap { $0["pageIdToken", "pageId"].string }.first
            if let page, !GoogleAuth.isPageID(page) { return nil }
            let account = Account(
                name: name,
                handle: item["channelHandle"].text.flatMap { $0.isEmpty ? nil : $0 },
                photo: Account.photo(item["accountPhoto", "thumbnails"])
            )
            return AccountChannel(account: account, page: page)
        }
    }
}
