import SwiftUI
import Translation
import YTMCore

/// The phone's translations and readings, kept out of `Lyrics` so never saved or shared
@Observable
final class PhoneLyrics {
    struct Made {
        let id: String
        /// Its lines, as a pick can swap a song's lyrics
        let lines: [String]
        /// Nil where the phone can't translate them
        var pair: TranslationSession.Configuration?
        let romaniser: LyricsReading.Romaniser?
        /// Per line, empty for a break or until made
        var translations: [String] = []
        var romanised: [String] = []
    }

    /// The phone's language
    private static let target = Locale.preferredLanguages.first.map(Locale.Language.init(identifier:))
    /// Per song this session, emptied when full like the lyrics cache
    private static var kept: [String: Made] = [:]
    /// Pairs whose download was refused or failed, not asked again this launch
    private static var refused: Set<String> = []

    private var found: Made?

    /// Nil unless made for these lines
    func made(for lines: [String]) -> Made? {
        found.flatMap { $0.lines == lines ? $0 : nil }
    }

    /// Once per song even when the lyrics have their own, as another source may not
    func find(for lyrics: Lyrics, id: String) async {
        if var kept = Self.kept[id], kept.lines == lyrics.lines {
            if let pair = kept.pair, Self.refused.contains(Self.key(pair)) { kept.pair = nil }
            found = kept
            return
        }
        let lines = lyrics.lines
        let (language, romaniser) = await offMain {
            let read = LyricsReading.language(of: lines)
            return (read, LyricsReading.romaniser(for: lines, in: read))
        }
        var pair: TranslationSession.Configuration?
        if let language, let target = Self.target, language.languageCode != target.languageCode {
            let wanted = TranslationSession.Configuration(source: language, target: target)
            if !Self.refused.contains(Self.key(wanted)), await Self.translates(from: language, to: target) { pair = wanted }
        }
        guard !Task.isCancelled else { return }
        keep(Made(id: id, lines: lines, pair: pair, romaniser: romaniser))
    }

    /// Every line's reading, once its pill is first on
    func romanise() async {
        guard let made = found, let romaniser = made.romaniser, made.romanised.isEmpty else { return }
        let romanised = await offMain { [lines = made.lines] in LyricsReading.romanised(lines, by: romaniser) }
        update(made.lines) { $0.romanised = romanised }
    }

    func translated(_ translations: [String], for lines: [String]) {
        update(lines) { $0.translations = translations }
    }

    func refuse(_ lines: [String]) {
        guard let pair = made(for: lines)?.pair else { return }
        Self.refused.insert(Self.key(pair))
        update(lines) { $0.pair = nil }
    }

    private func update(_ lines: [String], _ change: (inout Made) -> Void) {
        guard var made = made(for: lines) else { return }
        change(&made)
        keep(made)
    }

    private func keep(_ made: Made) {
        found = made
        if Self.kept.count >= 32, Self.kept[made.id] == nil { Self.kept.removeAll() }
        Self.kept[made.id] = made
    }

    private static func key(_ pair: TranslationSession.Configuration) -> String {
        "\(pair.source?.minimalIdentifier ?? "")-\(pair.target?.minimalIdentifier ?? "")"
    }

    @concurrent
    private static func translates(from source: Locale.Language, to target: Locale.Language) async -> Bool {
        await LanguageAvailability().status(from: source, to: target) != .unsupported
    }
}

extension Lyrics {
    /// Their own, else the phone's
    func romanised(or made: PhoneLyrics.Made?) -> [String] { isRomanised ? romanised : made?.romanised ?? [] }
    func translations(or made: PhoneLyrics.Made?) -> [String] { hasTranslations ? translations : made?.translations ?? [] }
}

extension View {
    /// What the phone can add, each made once its pill is on
    func phoneLyrics(
        _ phone: PhoneLyrics, made: PhoneLyrics.Made?, for lyrics: Lyrics, id: String?, showsOptions: Bool, translating: Bool,
        romanising: Bool
    ) -> some View {
        let lines = lyrics.lines
        let romanise = romanising && !lyrics.isRomanised && made?.romaniser != nil
        let translate = translating && !lyrics.hasTranslations && made?.translations.isEmpty == true
        // Only once something could show it
        let wanted = showsOptions || translating || romanising
        return task(id: wanted ? lines : nil) { if let id, wanted { await phone.find(for: lyrics, id: id) } }
        .task(id: romanise) { if romanise { await phone.romanise() } }
        // Nil once made or while off, as a session used after its configuration changes traps
        .translationTask(translate ? made?.pair : nil) { @Sendable session in
            let requests = LyricsReading.translatable(lines).map { TranslationSession.Request(sourceText: $0, clientIdentifier: nil) }
            let answers: [String]
            do {
                answers = try await session.translations(from: requests).map(\.targetText)
            } catch {
                if !(error is CancellationError), !Task.isCancelled { await phone.refuse(lines) }
                return
            }
            if let translations = LyricsReading.translations(answers, for: lines) { await phone.translated(translations, for: lines) }
        }
    }
}
