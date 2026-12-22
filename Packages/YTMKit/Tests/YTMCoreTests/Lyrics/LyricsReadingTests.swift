import Foundation
import Testing
import YTMCore

@Suite struct LyricsReadingTests {
    @Test func tellsTheLanguageFromTheSungLines() {
        let russian = ["Я иду домой по тихой улице", "Над рекой горит зелёный свет"]
        let breaks = Array(repeating: String(repeating: "♪", count: 40), count: 40)
        #expect(LyricsReading.language(of: breaks + russian)?.languageCode?.identifier == "ru", "breaks left out of the sample")
        #expect(LyricsReading.language(of: ["きょうはあめがふる", "あしたはそらがあおい"])?.languageCode?.identifier == "ja")
        #expect(LyricsReading.language(of: ["♪", ""]) == nil)
    }

    @Test func findsEachForeignLanguageInAMixedSong() {
        func foreign(_ lines: [String], to reader: String) -> [String: [String]] {
            let found = LyricsReading.foreign(
                in: lines, main: LyricsReading.language(of: lines), to: Locale.Language(identifier: reader))
            return Dictionary(uniqueKeysWithValues: found.map { ($0.language.languageCode?.identifier ?? "", $0.lines) })
        }
        let english = ["Walking home tonight, the rain is falling down", "I keep the light on, waiting by the window"]
        let korean = ["오늘 밤 집으로 걸어가요", "Waiting for you 비가 내려요"]
        let japanese = ["きょうは雨がふる", "窓のそばで待っている"]
        let mixed = english + korean + ["♪"] + japanese + english + korean
        #expect(LyricsReading.language(of: mixed)?.languageCode?.identifier == "en")
        #expect(foreign(mixed, to: "en-GB") == ["ko": korean, "ja": japanese], "English left as sung")
        #expect(foreign(mixed, to: "de") == ["en": english, "ko": korean, "ja": japanese])
        #expect(foreign(mixed, to: "ko") == ["en": english + korean.suffix(1), "ja": japanese], "a line partly in Korean")
        #expect(foreign(korean + korean.map { $0 + " 정말" } + ["La la la"], to: "en").keys.sorted() == ["ko"], "no language of its own")
        #expect(foreign(["作词 : Jane Doe", "作曲：Jane Doe"] + english + ["Don ʼt go, café"], to: "en").isEmpty, "credits")
        let russian = ["Я иду домой по тихой улице", "Он сказал: «Прощай»"]
        #expect(foreign(russian, to: "en") == ["ru": russian], "a colon once singing starts")
        let duet = ["男：我在山上等你回来", "女：月光照着回家的路"]
        #expect(foreign(duet, to: "en") == ["zh": duet])
    }

    @Test func readsByTheScriptsInAnyLine() {
        let chinese = Locale.Language(identifier: "zh-Hans")
        #expect(LyricsReading.romaniser(for: ["Walking home tonight", "Под дождём"], in: nil) == .transliterated)
        #expect(LyricsReading.romaniser(for: ["山の上", "そらへ"], in: nil) == .japanese, "kana makes it Japanese")
        #expect(LyricsReading.romaniser(for: ["山上"], in: Locale.Language(identifier: "ja")) == .japanese)
        #expect(LyricsReading.romaniser(for: ["山上的风"], in: nil) == .transliterated)
        #expect(LyricsReading.romaniser(for: ["山上的风", "月光下的あ"], in: chinese) == .transliterated, "a stray kana")
        #expect(LyricsReading.romaniser(for: ["山上・风ー"], in: nil) == .transliterated, "marks Chinese borrows")
        #expect(LyricsReading.romaniser(for: ["Walking home tonight"], in: nil) == nil)
        #expect(LyricsReading.romaniser(for: ["على الطريق"], in: nil) == nil, "written without most vowels")
    }

    @Test func romanisesOnlyWhatIsntLatin() {
        #expect(LyricsReading.romanised(["мир", "Walking home", "♪", ""], by: .transliterated) == ["mir", "", "", ""])
        #expect(LyricsReading.romanised(["山"], by: .transliterated) == ["shān"])
        #expect(LyricsReading.romanised(["山と川"], by: .japanese) == ["yama to kawa"], "kanji read as Japanese")
        #expect(LyricsReading.romanised(["Hey! 山と川, ok"], by: .japanese) == ["Hey! yama to kawa, ok"], "the rest as written")
        #expect(
            LyricsReading.romanised(["Walking home (oh-oh, yeah)", "мир"], by: .japanese) == ["", "mir"],
            "other scripts in a Japanese song")
        let ascii = "Walking home (oh-oh, yeah) at 2:45! \"Why?\" #1 & 100% ok."
        #expect(ascii.applyingTransform(.toLatin, reverse: false) == ascii, "so ASCII lines are safely skipped")
    }

    @Test func translatesEachSungLineOnce() {
        let lines = ["Line one", "", "♪", "Line two", "Line one", "Same here"]
        let asked = LyricsReading.translatable(lines)
        #expect(asked == ["Line one", "Line two", "Same here"])
        #expect(LyricsReading.translations(["Un", "Deux", "Same here "], to: asked, for: lines) == ["Un", "", "", "Deux", "Un", ""])
        #expect(LyricsReading.translations(["Un"], to: asked, for: lines) == nil)
    }
}
