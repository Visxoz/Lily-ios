import Foundation
import Testing
@testable import YTMCore

@Suite struct FormattingTests {
    @Test func formatsNumbersAndDurations() {
        let en = { Formatting.compact($0, locale: Locale(identifier: "en")) }
        #expect(en(999) == "999")
        #expect(en(1_000) == "1K")
        #expect(en(1_260_000) == "1.3M")
        #expect(en(312_000) == "312K")
        #expect(en(2_500_000_000) == "2.5B")
        #expect(en(55_300_000) == "55.3M")
        #expect(en(999_600) == "1M")
        let ja = { Formatting.compact($0, locale: Locale(identifier: "ja")) }
        #expect(ja(1_234_567) == "123万")
        #expect(ja(150_000_000) == "1.5億")
        #expect(Formatting.duration(59) == "0:59")
        #expect(Formatting.duration(225) == "3:45")
        #expect(Formatting.duration(3725) == "1:02:05")
    }

    @Test func rewordsEpisodeDatesAndLengths() {
        let de = { Formatting.episodeText($0, locale: Locale(identifier: "de")) }
        #expect(de("24 min") == "24 Min.")
        #expect(de("1 hr 5 min") == "1 Std. 5 Min.")
        #expect(de("2d ago") == "vor 2 Tagen")
        #expect(de("Nov 25") == "25. Nov.")
        #expect(de("Nov 14, 2025") == "14. Nov. 2025")
        #expect(de("1 hr") == "1 Std.")
        #expect(de("4w ago") == "vor 4 Wochen")
        #expect(de("3mo ago") == "vor 3\u{A0}Monaten")
        #expect(de("Feb 29") == "29. Feb.")
        #expect(de("-5 min") == "-5 min")
        #expect(de("Nov 31") == "Nov 31")
        #expect(de("5h ago") == "vor 5 Std.")
        #expect(de("2y ago") == "vor 2 Jahren")
        #expect(Formatting.episodeText("Nov 25", locale: Locale(identifier: "es-419")) == "25 nov")
        #expect(de("5m ago") == "5m ago")
        #expect(de("Live") == "Live")
        #expect(Formatting.episodeText("2d ago", locale: Locale(identifier: "en")) == "2d ago")
    }

    @Test func totalsRunningTime() {
        let t = { (d: Int) in Track(id: "x", title: "x", duration: d) }
        #expect(Formatting.totalTime(seconds: Formatting.length(of: [t(1500), t(2401)])) == "1 hr 6 min")
        #expect(Formatting.totalTime(seconds: 61) == "2 min")
        #expect(Formatting.totalTime(seconds: Formatting.length(of: [])) == nil)
        #expect(Formatting.playlistMeta(count: 120, tracks: [t(61)]) == "120 songs • 2 min")
        #expect(Formatting.playlistMeta(count: nil, tracks: [Track(id: "x", title: "x"), Track(id: "y", title: "y")]) == "2 songs")
    }

    @Test func readsYouTubesText() {
        #expect(Formatting.seconds("3:45") == 225)
        #expect(Formatting.seconds("1:02:05") == 3725)
        #expect(Formatting.seconds("3.2M plays") == nil)
        #expect(Formatting.seconds("3:4") == nil)
        #expect(Formatting.seconds("999999999999999999:00") == nil, "too long for a clock")
        #expect(Formatting.count("1.66K subscribers") == 1660)
        #expect(Formatting.count("3.2M plays") == 3_200_000)
        #expect(Formatting.count("12,345 views") == 12345)
        #expect(Formatting.count("1B views") == 1_000_000_000)
        #expect(Formatting.count("Artist") == nil)
        #expect(Formatting.number("49 songs") == 49)
        #expect(Formatting.number("2,024 tracks") == 2024)
    }
}

@Suite struct ThumbnailTests {
    private let thumbs = JSON([
        ["url": "a", "width": 60], ["url": "b", "width": 226], ["url": "c", "width": 544],
    ])

    @Test func picksSmallestSufficientThumbnail() {
        #expect(Thumbnail.pick(thumbs, edge: 120) == "b")
        #expect(Thumbnail.pick(thumbs, edge: 1000) == "c")
        #expect(Thumbnail.pick(JSON([Any]()), edge: 120) == nil)
    }

    @Test func resizesGoogleusercontentThumbnails() {
        #expect(Thumbnail.resized("https://lh3.googleusercontent.com/abc=w60-h60-l90-rj", edge: 360)
            == "https://lh3.googleusercontent.com/abc=w360-h360-l90-rj")
        let ytimg = "https://i.ytimg.com/vi/x/hqdefault.jpg"
        #expect(Thumbnail.resized(ytimg, edge: 360) == ytimg)
        #expect(Thumbnail.resized("//lh3.googleusercontent.com/abc=w60-h60", edge: 90)
            == "https://lh3.googleusercontent.com/abc=w90-h90-l90-rj")
    }
}
