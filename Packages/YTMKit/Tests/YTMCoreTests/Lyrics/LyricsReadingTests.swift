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
        #expect(LyricsReading.translatable(lines) == ["Line one", "Line two", "Same here"])
        #expect(LyricsReading.translations(["Un", "Deux", "Same here "], for: lines) == ["Un", "", "", "Deux", "Un", ""])
        #expect(LyricsReading.translations(["Un"], for: lines) == nil)
    }
}
