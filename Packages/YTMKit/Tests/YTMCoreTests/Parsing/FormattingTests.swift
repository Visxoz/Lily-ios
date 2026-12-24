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
        #expect(Formatting.playlistMeta(count: 120, tracks: [t(61)], whole: false) == "120 songs", "a part's time beside the whole count would mislead")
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

    @Test func parsesCountsAcrossAllLanguages() {
        #expect(Formatting.count("1B", language: "en") == 1_000_000_000)

        #expect(Formatting.count("750万", language: "ja") == 7_500_000)
        #expect(Formatting.count("1.5億", language: "ja") == 150_000_000)
        #expect(Formatting.count("4.2万回視聴", language: "ja") == 42_000)
        #expect(Formatting.count("月間視聴者数: 311万 人", language: "ja") == 3_110_000)

        #expect(Formatting.count("750만", language: "ko") == 7_500_000)
        #expect(Formatting.count("1.5억", language: "ko") == 150_000_000)
        #expect(Formatting.count("조회수 4.2만회", language: "ko") == 42_000)
        #expect(Formatting.count("2.5천", language: "ko") == 2_500)

        #expect(Formatting.count("750万", language: "zh-Hans") == 7_500_000)
        #expect(Formatting.count("1.5亿", language: "zh-Hans") == 150_000_000)

        #expect(Formatting.count("750萬", language: "zh-Hant") == 7_500_000)
        #expect(Formatting.count("1.5億", language: "zh-Hant") == 150_000_000)

        #expect(Formatting.count("7,5\u{00A0}Mio.", language: "de") == 7_500_000)
        #expect(Formatting.count("1,2\u{00A0}Mrd.", language: "de") == 1_200_000_000)
        #expect(Formatting.count("35.400 Abonnenten", language: "de") == 35_400)

        #expect(Formatting.count("35,4\u{00A0}k\u{00A0}abonnés", language: "fr") == 35_400)
        #expect(Formatting.count("7,5\u{00A0}M", language: "fr") == 7_500_000)
        #expect(Formatting.count("1,2\u{00A0}Md", language: "fr") == 1_200_000_000)

        #expect(Formatting.count("7,5\u{00A0}Mln", language: "it") == 7_500_000)
        #expect(Formatting.count("35,4K iscritti", language: "it") == 35_400)

        #expect(Formatting.count("7,5\u{00A0}mi", language: "pt") == 7_500_000)
        #expect(Formatting.count("117\u{00A0}mil visualizações", language: "pt") == 117_000)

        #expect(Formatting.count("7,5\u{00A0}млн", language: "ru") == 7_500_000)
        #expect(Formatting.count("42\u{00A0}тыс. просмотров", language: "ru") == 42_000)
        #expect(Formatting.count("1,2\u{00A0}млрд", language: "ru") == 1_200_000_000)

        #expect(Formatting.count("7,5\u{00A0}Mn", language: "tr") == 7_500_000)
        #expect(Formatting.count("42\u{00A0}B görüntüleme", language: "tr") == 42_000)
        #expect(Formatting.count("1,2\u{00A0}Mr", language: "tr") == 1_200_000_000)
        #expect(Formatting.count("1B", language: "tr") == 1_000)

        #expect(Formatting.count("42\u{00A0}k vistas", language: "es-419") == 42_000)
        #expect(Formatting.count("7.5\u{00A0}M", language: "es-419") == 7_500_000)
    }

    @Test func movesTheSongCountACardShows() {
        let songs: (Int) -> String = Formatting.songs
        #expect(Formatting.recountSongs("Playlist • \(songs(0))", by: 2) == "Playlist • \(songs(2))")
        #expect(Formatting.recountSongs("Auto playlist • \(songs(3))", by: -1) == "Auto playlist • \(songs(2))")
        #expect(Formatting.recountSongs("Playlist • Band 7 • \(songs(12))", by: 1) == "Playlist • Band 7 • \(songs(13))", "a number in a name isn't the count")
        #expect(Formatting.recountSongs("Playlist • \(songs(0))", by: -1) == "Playlist • \(songs(0))", "never below none")
        #expect(Formatting.recountSongs("Auto playlist", by: 1) == nil)
        #expect(Formatting.recountSongs("Playlist • 12 views", by: 1) == nil)
    }

    @Test func parsesGroupedNumbersAndYears() {
        #expect(Formatting.number("1.204 Titel") == 1204)
        #expect(Formatting.number("1\u{00A0}204 titres") == 1204)
        #expect(Formatting.number("1,204 曲") == 1204)
        #expect(Formatting.number("12곡") == 12)

        #expect(Formatting.year("2026") == 2026 && Formatting.year("2026年") == 2026 && Formatting.year("2026년") == 2026)
        #expect(Formatting.year("20260") == nil && Formatting.year("Album") == nil)
    }

    @Test func parsesLocalisedEpisodeDatesAndPassesThroughNonEnglishText() throws {
        let now = try #require(gmtCalendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 15)))
        let dec8 = try #require(gmtCalendar.date(from: DateComponents(year: 2026, month: 12, day: 8)))
        let dec7 = try #require(gmtCalendar.date(from: DateComponents(year: 2026, month: 12, day: 7)))
        let dec6 = try #require(gmtCalendar.date(from: DateComponents(year: 2026, month: 12, day: 6)))
        let dec4 = try #require(gmtCalendar.date(from: DateComponents(year: 2026, month: 12, day: 4)))

        #expect(Formatting.episodeDay("2026/12/08", language: "ja", now: now) == dec8)
        #expect(Formatting.episodeDay("4 日前", language: "ja", now: now) == dec4)
        #expect(Formatting.episodeDay("2026. 12. 8.", language: "ko", now: now) == dec8)
        #expect(Formatting.episodeDay("1일 전", language: "ko", now: now) == dec7)
        #expect(Formatting.episodeDay("2026年12月8日", language: "zh-Hans", now: now) == dec8)
        #expect(Formatting.episodeDay("7小时前", language: "zh-Hans", now: now) == dec8)
        #expect(Formatting.episodeDay("08.12.2026", language: "de", now: now) == dec8)
        #expect(Formatting.episodeDay("vor 2 Tagen", language: "de", now: now) == dec6)
        #expect(Formatting.episodeDay("8 déc. 2026", language: "fr", now: now) == dec8)
        #expect(Formatting.episodeDay("il y a 1 j", language: "fr", now: now) == dec7)
        #expect(Formatting.episodeDay("8 дек. 2026\u{202F}г.", language: "ru", now: now) == dec8)
        #expect(Formatting.episodeDay("1 дн. назад", language: "ru", now: now) == dec7)
        #expect(Formatting.episodeDay("8 Ara 2026", language: "tr", now: now) == dec8)
        #expect(Formatting.episodeDay("1 gün önce", language: "tr", now: now) == dec7)
        #expect(Formatting.episodeDay("8 dic 2026", language: "es-419", now: now) == dec8)
        #expect(Formatting.episodeDay("hace 1 día", language: "es-419", now: now) == dec7)
        #expect(Formatting.episodeDay("8 dic 2026", language: "it", now: now) == dec8)
        #expect(Formatting.episodeDay("1 g fa", language: "it", now: now) == dec7)
        #expect(Formatting.episodeDay("8 de dez. de 2026", language: "pt", now: now) == dec8)
        #expect(Formatting.episodeDay("há 1 dia", language: "pt", now: now) == dec7)

        let de = Locale(identifier: "de")
        #expect(Formatting.episodeText("4 日前", language: "ja", locale: de) == "4 日前")
        #expect(Formatting.episodeText("24 min", language: "ja", locale: de) == "24 min")
    }

    @Test func handlesDateEdgeCasesAndStrictNumberRejections() throws {
        let nov14 = try #require(gmtCalendar.date(from: DateComponents(year: 2025, month: 11, day: 14)))
        let dec8 = try #require(gmtCalendar.date(from: DateComponents(year: 2026, month: 12, day: 8)))
        #expect(Formatting.episodeDay("2025年11月14日", language: "ja") == nov14)
        #expect(Formatting.episodeDay("14. Nov. 2025", language: "de") == nov14)
        #expect(Formatting.episodeDay("8 дек. 2026 г.", language: "ru") == dec8)
        #expect(Formatting.episodeDay("14 nov. 2025", language: "es-419") == nov14)

        let jan2025 = try #require(gmtCalendar.date(from: DateComponents(year: 2025, month: 1, day: 15, hour: 12)))
        let feb29 = try #require(gmtCalendar.date(from: DateComponents(year: 2024, month: 2, day: 29)))
        #expect(Formatting.episodeDay("Feb 29", language: "en", now: jan2025) == feb29)
        #expect(Formatting.episodeDay("2月29日", language: "ja", now: jan2025) == feb29)

        let dec31 = try #require(gmtCalendar.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 23)))
        let jan1 = try #require(gmtCalendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        #expect(Formatting.episodeDay("Jan 1", language: "en", now: dec31) == jan1)

        #expect(Formatting.number("-5") == nil)
        #expect(Formatting.number("1.2M") == nil)
        #expect(Formatting.number("1.25") == nil)
        #expect(Formatting.count("-5K") == nil)
        #expect(Formatting.count("1.2M", language: "de") == nil)
        #expect(Formatting.count("1,23", language: "en") == nil)
        #expect(Formatting.count("12 345 abonnés", language: "fr") == 12_345)

        let refNow = try #require(gmtCalendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 15)))
        let fiveYearsAgo = try #require(gmtCalendar.date(from: DateComponents(year: 2021, month: 12, day: 8)))
        #expect(Formatting.episodeDay("5 YIL ÖNCE", language: "tr", now: refNow) == fiveYearsAgo)
        #expect(YouTubeLocale.isOtherVersions("DİĞER VERSİYONLAR"))

        #expect(!YouTubeLocale.isSongCount("Soundtrack 2024"))
        #expect(!YouTubeLocale.isSongCount("Songbird 2"))
        #expect(!YouTubeLocale.isViewCount("Preview"))
        #expect(!YouTubeLocale.isViewCount("Buena Vista 1"))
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

    @Test func resizesGoogleusercontentAndGgphtThumbnails() {
        #expect(Thumbnail.resized("https://lh3.googleusercontent.com/abc=w60-h60-l90-rj", edge: 360)
            == "https://lh3.googleusercontent.com/abc=w360-h360-l80-rj")
        #expect(Thumbnail.resized("https://lh3.googleusercontent.com/abc=w60-h60-l90-rj", edge: 544)
            == "https://lh3.googleusercontent.com/abc=w544-h544-l80-rj")
        #expect(Thumbnail.resized("https://lh3.googleusercontent.com/abc=w60-h60-l90-rj", edge: 800)
            == "https://lh3.googleusercontent.com/abc=w800-h800-l80-rj")
        #expect(Thumbnail.resized("https://yt3.ggpht.com/xyz=w60-h60-l90-rj", edge: 384)
            == "https://yt3.ggpht.com/xyz=w384-h384-l80-rj")
        // Square `=s` avatars preserve `-c` across initial and repeated resizes
        let avatar = Thumbnail.resized("https://yt3.ggpht.com/xyz=s800-c-k-c0x00ffffff-no-rj", edge: 128)
        #expect(avatar == "https://yt3.ggpht.com/xyz=w128-h128-c-l80-rj")
        #expect(Thumbnail.resized(avatar, edge: 384) == "https://yt3.ggpht.com/xyz=w384-h384-c-l80-rj")
        #expect(Thumbnail.resized("https://lh3.googleusercontent.com/a/avatar=s800", edge: 128)
            == "https://lh3.googleusercontent.com/a/avatar=w128-h128-c-l80-rj")
        let ytimg = "https://i.ytimg.com/vi/x/hqdefault.jpg"
        #expect(Thumbnail.resized(ytimg, edge: 360) == ytimg)
        #expect(Thumbnail.resized("//lh3.googleusercontent.com/abc=w60-h60", edge: 90)
            == "https://lh3.googleusercontent.com/abc=w90-h90-l80-rj")
        #expect(Thumbnail.resized("https://example.com/googleusercontent.com/abc=w60-h60", edge: 128)
            == "https://example.com/googleusercontent.com/abc=w60-h60")
        // Square portraits preserve `-p` smart crops, and wide banners become square smart crops
        #expect(Thumbnail.resized("https://lh3.googleusercontent.com/p=w240-h240-p-l80-rj", edge: 384)
            == "https://lh3.googleusercontent.com/p=w384-h384-p-l80-rj")
        #expect(ImagePipeline.requestURL("https://lh3.googleusercontent.com/p=w240-h240-p-l80-rj", edge: ImagePipeline.cardEdge)?.absoluteString
            == "https://lh3.googleusercontent.com/p=w384-h384-p-l80-rw")
        #expect(Thumbnail.portrait("https://lh3.googleusercontent.com/b=w1440-h600-p-l90-rj")
            == "https://lh3.googleusercontent.com/b=w240-h240-p-l80-rj")
        #expect(Thumbnail.portrait("https://yt3.ggpht.com/a=s800-c-k-no-rj")
            == "https://yt3.ggpht.com/a=w240-h240-c-l80-rj")
        #expect(Thumbnail.allowedPortrait("https://evil.example/avatar.jpg") == nil)
    }

    @Test func cropsBannersAndBuildsCanonicalKeys() {
        #expect(ImagePipeline.requestURL("https://lh3.googleusercontent.com/abc=w1440-h600-p-l90-rj", edge: 896, maxWidth: 1152)?.absoluteString
            == "https://lh3.googleusercontent.com/abc=w1152-h896-p-l80-rj")
        #expect(ImagePipeline.requestURL("https://yt3.ggpht.com/xyz=s800-c-k-no-rj", edge: 512, maxWidth: 768)?.absoluteString
            == "https://yt3.ggpht.com/xyz=w768-h512-p-l80-rj")
        #expect(ImagePipeline.requestURL("https://i.ytimg.com/vi/x/hqdefault.jpg", edge: 512, maxWidth: 768)?.absoluteString
            == "https://i.ytimg.com/vi/x/hqdefault.jpg")

        let expected = "https://lh3.googleusercontent.com/abc"
        for variant in [
            "https://lh3.googleusercontent.com/abc=w120-h120-l90-rj",
            "https://lh3.googleusercontent.com/abc=w240-h240-l80-rj",
            "https://lh3.googleusercontent.com/abc=w544-h544-l90-rj",
            "//lh3.googleusercontent.com/abc=s800-c-k-c0x00ffffff-no-rj",
        ] {
            #expect(Thumbnail.canonicalKey(variant) == expected)
        }
        #expect(Thumbnail.canonicalKey("https://yt3.ggpht.com/xyz=s88-c-k-no-rj") == "https://yt3.ggpht.com/xyz")
        #expect(Thumbnail.canonicalKey("//i.ytimg.com/vi/x/hqdefault.jpg") == "https://i.ytimg.com/vi/x/hqdefault.jpg")
        #expect(Thumbnail.canonicalKey("https://lh3.googleusercontent.com/upload?id=1")
            == "https://lh3.googleusercontent.com/upload?id=1")
    }
}
