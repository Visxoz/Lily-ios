import Foundation
import Testing
@testable import YTMCore

@Suite struct LinkDestinationTests {
    private let song = LinkDestination.song("dQw4w9WgXcQ")

    @Test func songsFromEverySite() {
        for text in [
            "https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=RDAMVMdQw4w9WgXcQ&si=x",
            "http://www.youtube.com/watch?feature=share&v=dQw4w9WgXcQ",
            "m.youtube.com/watch?v=dQw4w9WgXcQ",
            " https://youtu.be/dQw4w9WgXcQ?si=abc\n",
            "lily://watch?v=dQw4w9WgXcQ",
        ] {
            #expect(LinkDestination(text) == song, "\(text)")
        }
    }

    @Test func pages() {
        #expect(LinkDestination("https://music.youtube.com/playlist?list=PLabc_-123") == .page(.playlist("PLabc_-123")))
        #expect(LinkDestination("music.youtube.com/browse/MPREb_K8qWMWVqXGi") == .page(.album("MPREb_K8qWMWVqXGi")))
        #expect(LinkDestination("https://music.youtube.com/browse/VLPLabc") == .page(.playlist("PLabc")))
        #expect(LinkDestination("https://music.youtube.com/browse/MPSPPLshow") == .page(.podcast("PLshow")))
        #expect(LinkDestination("https://www.youtube.com/channel/UCabc") == .page(.artist("UCabc")))
        #expect(LinkDestination("lily://browse/UCabc") == .page(.artist("UCabc")))
        #expect(LinkDestination("lily://playlist?list=PLabc") == .page(.playlist("PLabc")))
    }

    @Test func linksRoundTrip() {
        let upload = "FEmusic_library_privately_owned_release_detailb_po_CICr2crg7OWpchIQSGFyYm91ciBMaWdodHMaDFRoZSBMYW50ZXJucyIDZ3BtIGRlbHV4ZQ"
        for route in [Route.album("MPREb_x"), .album(upload), .playlist("PLx"), .artist("UCx"), .artist("FEmusic_library_privately_owned_artist_detaila_po_x")] {
            #expect(route.link.flatMap(LinkDestination.init) == .page(route), "\(route)")
        }
        #expect(LinkDestination(Track(id: "dQw4w9WgXcQ", title: "").link) == song)
    }

    @Test func openWrapsALink() {
        let inner = "https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=PLx"
        let encoded = inner.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        #expect(LinkDestination("lily://open?url=\(encoded)") == song)
        #expect(LinkDestination("lily://open?url=lily%3A%2F%2Fwatch%3Fv%3DdQw4w9WgXcQ") == nil, "never nested")
    }

    @Test func startTimes() {
        for (text, start) in [
            ("https://youtu.be/dQw4w9WgXcQ?t=90", 90),
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1m30s", 90),
            (" https://music.youtube.com/watch?v=dQw4w9WgXcQ&t=1h0m5s ", 3_605),
            ("https://youtu.be/dQw4w9WgXcQ?t=90s", 90),
            ("https://youtu.be/dQw4w9WgXcQ?t=1m30", 90),
            ("https://youtu.be/dQw4w9WgXcQ?t=junk", 0),
            ("https://youtu.be/dQw4w9WgXcQ?t=m", 0),
            ("https://youtu.be/dQw4w9WgXcQ?t=99999999999", 0),
            ("lily://open?url=https://youtu.be/dQw4w9WgXcQ&t=90", 90),
            ("lily://open?url=https://youtu.be/dQw4w9WgXcQ%3Ft%3D30&t=90", 30),
            ("lily://open?url=https://youtu.be/dQw4w9WgXcQ&t=junk", 0),
            ("lily://play/dQw4w9WgXcQ?t=90", 90),
        ] {
            #expect(LinkDestination(text) == .song("dQw4w9WgXcQ", start: start), "\(text)")
        }
    }

    @Test func playLinks() {
        #expect(LinkDestination("lily://play/dQw4w9WgXcQ") == song)
        #expect(LinkDestination("lily://play/dQw4w9WgXcQ/") == song)
        for text in ["https://music.youtube.com/play/dQw4w9WgXcQ", "lily://play/dQw4w9WgXcQ/x", "lily://play/dQw4w9WgXc", "lily://play"] {
            #expect(LinkDestination(text) == nil, "\(text)")
        }
    }

    @Test func rejectsEverythingElse() {
        for text in [
            "", "never gonna give you up", "dQw4w9WgXcQ", "music.youtube.com", "https://music.youtube.com/watch",
            "https://music.youtube.com/watch?v=short", "https://music.youtube.com/watch?v=dQw4w9WgXc%3F",
            "https://youtu.be/dQw4w9WgXcQ/extra", "https://evil.com/watch?v=dQw4w9WgXcQ",
            "https://music.youtube.com.evil.com/watch?v=dQw4w9WgXcQ", "ftp://music.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://music.youtube.com/browse/FEmusic_home", "https://music.youtube.com/browse/VL",
            "https://music.youtube.com/channel/notachannel", "https://music.youtube.com/playlist?list=PL%20x",
            "lily://open?url=https%3A%2F%2Fevil.com", "lily://settings",
        ] {
            #expect(LinkDestination(text) == nil, "\(text)")
        }
    }
}
