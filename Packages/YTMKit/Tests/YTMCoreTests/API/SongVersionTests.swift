import Testing
@testable import YTMCore

private func track(_ id: String, _ title: String, _ artists: [(id: String, name: String)], isVideo: Bool = false) -> Track {
    Track(id: id, title: title, artists: artists.map { ArtistRef(id: $0.id.isEmpty ? nil : $0.id, name: $0.name) }, isVideo: isVideo)
}

@Suite struct SongVersionTests {
    @Test func matchesAMusicVideoToItsSong() {
        let video = track("mqEZcXdtAUA", "Fever", [("UCbuck", "Buckshot"), ("UCfake", "fakemink")])
        let song = track("FDzYuXpyUTI", "Fever", [("UCbuck", "Buckshot"), ("UCfake", "fakemink")])
        #expect(YTMusic.isSongVersion(of: video, song))
        let byName = track("x", "fever ", [("", "FAKEMINK")])
        #expect(YTMusic.isSongVersion(of: video, byName))
        #expect(YTMusic.isSongVersion(of: track("x", "Halo", [("", "BEYONCÉ")]), track("y", "Halo", [("", "Beyoncé")])))
    }

    @Test func keepsEditsAndNamesakes() {
        let video = track("mqEZcXdtAUA", "Fever", [("UCbuck", "Buckshot")])
        #expect(!YTMusic.isSongVersion(of: video, track("f61jlvSDYRc", "Fever (Solo)", [("UCbuck", "Buckshot")])))
        #expect(!YTMusic.isSongVersion(of: video, track("x", "Fever", [("UCpeggy", "Peggy Lee")])))
        let upload = track(
            "STX02ldQjJ4", "Cult Member - U Weren't Here I Really Miss You (ORIGINAL SONG + BEST PART + SLOWED)",
            [("UCupload", "some uploader")]
        )
        #expect(!YTMusic.isSongVersion(of: upload, track("x", "U Weren't Here I Really Miss You", [("UCcult", "Cult Member")])))
    }

    @Test func dropsAVideosLabelsAndLeadingArtist() {
        let song = track("s", "Song", [("UCart", "Artist")])
        for title in ["Artist - Song (Official Video)", "Artist - Song (Official Audio)", "Song (Lyric Video)"] {
            #expect(YTMusic.isSongVersion(of: track("v", title, [("UCart", "Artist")], isVideo: true), song))
        }
    }

    @Test func keepsVersionsApart() {
        let song = track("s", "Song", [("UCart", "Artist")])
        for title in ["Song (Live)", "Song (Remix)", "Song (Slowed)", "Song ft. X - Live"] {
            #expect(!YTMusic.isSongVersion(of: track("v", title, [("UCart", "Artist")], isVideo: true), song))
        }
        let live = track("v", "Song (Live)", [("UCart", "Artist")], isVideo: true)
        #expect(YTMusic.isSongVersion(of: live, track("s", "Song (Live)", [("UCart", "Artist")])))
        let visualiser = track("v", "Artist - Song (Slowed) (Visualizer)", [("UCart", "Artist")], isVideo: true)
        #expect(!YTMusic.isSongVersion(of: visualiser, track("s", "Song (Sped Up)", [("UCart", "Artist")])))
    }

    @Test func keepsWhatFollowsABareCredit() {
        let song = track("s", "Song", [("UCart", "Artist")])
        for tail in ["Stripped", "Lofi", "Reverb", "8D Audio", "Bass Boosted", "Part II"] {
            #expect(!YTMusic.isSongVersion(of: track("v", "Song ft. X - \(tail)", [("UCart", "Artist")], isVideo: true), song))
        }
        #expect(!YTMusic.isSongVersion(of: track("v", "Song ft. X (Official Video) Stripped", [("UCart", "Artist")], isVideo: true), song))
        let stripped = track("v", "Song ft. X - Stripped", [("UCart", "Artist")], isVideo: true)
        #expect(YTMusic.isSongVersion(of: stripped, track("s", "Song ft. X - Stripped", [("UCart", "Artist")])))
        for title in ["Artist - Song ft. X (Official Video)", "Song (feat. X)", "Song ft. Jay-Z", "Song ft. X - Official Video"] {
            #expect(YTMusic.isSongVersion(of: track("v", title, [("UCart", "Artist")], isVideo: true), song))
        }
    }
}
