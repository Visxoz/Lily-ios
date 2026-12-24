import Foundation
import Testing
@testable import YTMCore

struct JamLinkTests {
    private let invite = JamInvite(hostKey: Data(repeating: 7, count: 32))

    @Test func acceptsOnlyNativeAndPinnedHTTPSInvites() {
        #expect(invite.shareLink == "https://visxoz.github.io/Lily-ios/jam/#" + invite.code)
        #expect(invite.appLink == "lily://jam/" + invite.code)
        for text in [invite.appLink, invite.shareLink, "HTTPS://VISXOZ.GITHUB.IO/Lily-ios/jam/#" + invite.code] {
            #expect(LinkDestination(text) == .jam(invite))
            #expect(JamInvite.isPrivateText(text))
        }
    }

    @Test func otherOriginsAndMistypedPathsStayPrivate() {
        let host = JamConfiguration.pageHost
        let path = "/Lily-ios/jam/#" + invite.code
        for text in [
            "lily://jam/" + invite.code + "?play=1", invite.appLink + "/",
            "https://\(host):444" + path, "http://\(host)" + path,
            "https://\(host).invalid" + path, "https://me@\(host)" + path,
            "https://\(host)/jam#" + invite.code, "https://\(host)/Lily-ios/jam#" + invite.code,
            "https://\(host)/lily-ios/jam/#" + invite.code, "https://\(host)/Other/jam/#" + invite.code,
            "https://\(host)/Lily-ios/jam/?code=" + invite.code, "https://\(host)/Lily-ios/jam/index.html#" + invite.code,
            "lily://jam/" + invite.code.dropLast(), invite.shareLink + "=", "LILY://JAM/garbage",
        ] {
            #expect(LinkDestination(text) == nil)
            #expect(JamInvite.isPrivateText(text))
            #expect(RecentSearches(queries: [text]).queries.isEmpty)
        }
    }

    @Test func privateTextSkipsSuggestionsAndSearch() async throws {
        for text in [
            invite.code, " " + invite.code, "lily://jam", "https://\(JamConfiguration.pageHost)/jam",
            "https://visxoz.github.io/Lily-ios/jam/", " \n" + invite.appLink, "join " + invite.shareLink,
        ] {
            #expect(JamInvite.isPrivateText(text))
            #expect(RecentSearches(queries: [text]).queries.isEmpty)
        }
        let site: LyricsSearch.Site = { _, _ in
            Issue.record("An invite was sent to a lyrics site")
            return []
        }
        for (title, artist) in [("song", invite.appLink), (invite.appLink, "band")] {
            #expect(try await LyricsSearch.results(title: title, artist: artist, from: [site]).isEmpty)
        }
        #expect(!JamInvite.isPrivateText("Pearl Jam"))
        #expect(!JamInvite.isPrivateText("https://visxoz.github.io/Lily-ios/"))
        #expect(!JamInvite.isPrivateText("lily://watch?v=dQw4w9WgXcQ"))
        let settings = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(["jamName": invite.appLink]))
        #expect(settings.jamName == "Guest")
    }

    @Test func wrappedInvitesStayOutOfPlaybackAndSearch() throws {
        let encoded = try #require(invite.shareLink.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let wrapped = try #require(encoded.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        for text in [
            "Here’s the code (\(invite.code))", "lily%3A%2F%2Fjam%2Fbroken", encoded, wrapped,
            "100% ready \(wrapped)", "100% lily%3A%2F%2Fjam%2Fbroken", "abc\(invite.code)123",
            "https://music.youtube.com/watch?v=dQw4w9WgXcQ&invite=\(encoded)",
            "lily://play/dQw4w9WgXcQ#\(invite.appLink)", "lily://open?url=\(encoded)"
        ] {
            #expect(JamInvite.isPrivateText(text))
            #expect(LinkDestination(text) == nil)
            #expect(RecentSearches(queries: [text]).queries.isEmpty)
        }
        #expect(!JamInvite.isPrivateText("100% Pearl Jam / live"))
    }
}
