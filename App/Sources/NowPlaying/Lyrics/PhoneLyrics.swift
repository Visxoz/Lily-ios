import SwiftUI
import Translation
import YTMCore

/// The phone's translations and readings, kept out of `Lyrics` so never saved or shared
@Observable
final class PhoneLyrics {
    struct Pair {
        let languages: TranslationSession.Configuration
        /// The lines in it, each once
        let asked: [String]
        var isDone = false
    }

    struct Made {
        let id: String
        /// Its lines, as a pick can swap a song's lyrics
        let lines: [String]
        /// One per language sung that the phone can translate
        var pairs: [Pair]
        let romaniser: LyricsReading.Romaniser?
        /// Per line, empty for a break or until made
        var translations: [String] = []
        var romanised: [String] = []
        /// Asked for in turn, as a session has one language
        var next: Pair? { pairs.first { !$0.isDone } }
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

    /// Even when the lyrics have their own, as another source may not
    func find(for lyrics: Lyrics, id: String) async {
        if var kept = Self.kept[id], kept.lines == lyrics.lines {
            kept.pairs.removeAll { !$0.isDone && Self.refused.contains(Self.key($0.languages)) }
            found = kept
            return
        }
        let lines = lyrics.lines
        let (foreign, romaniser) = await offMain { [target = Self.target] in
            let main = LyricsReading.language(of: lines)
            let foreign = target.map { LyricsReading.foreign(in: lines, main: main, to: $0) } ?? []
            return (foreign, LyricsReading.romaniser(for: lines, in: main))
        }
        var pairs: [Pair] = []
        for (language, asked) in foreign {
            guard let target = Self.target else { break }
            let wanted = TranslationSession.Configuration(source: language, target: target)
            if !Self.refused.contains(Self.key(wanted)), await Self.translates(from: language, to: target) {
                pairs.append(Pair(languages: wanted, asked: asked))
            }
        }
        guard !Task.isCancelled else { return }
        keep(Made(id: id, lines: lines, pairs: pairs, romaniser: romaniser))
    }

    /// Every line's reading, once its pill is first on
    func romanise() async {
        guard let made = found, let romaniser = made.romaniser, made.romanised.isEmpty else { return }
        let romanised = await offMain { [lines = made.lines] in LyricsReading.romanised(lines, by: romaniser) }
        update(made.lines) { $0.romanised = romanised }
    }

    /// Nil answers when they can't be matched to the lines
    func translated(_ translations: [String]?, by pair: Pair, for lines: [String]) {
        update(lines) { made in
            if let translations {
                made.translations =
                    made.translations.isEmpty ? translations : zip(made.translations, translations).map { $0.isEmpty ? $1 : $0 }
            }
            for index in made.pairs.indices where made.pairs[index].languages == pair.languages { made.pairs[index].isDone = true }
        }
    }

    func refuse(_ pair: Pair, for lines: [String]) {
        Self.refused.insert(Self.key(pair.languages))
        update(lines) { $0.pairs.removeAll { $0.languages == pair.languages } }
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
        let pair = translating && !lyrics.hasTranslations ? made?.next : nil
        // Only once something could show it
        let wanted = showsOptions || translating || romanising
        return task(id: wanted ? lines : nil) { if let id, wanted { await phone.find(for: lyrics, id: id) } }
        .task(id: romanise) { if romanise { await phone.romanise() } }
        // Nil once made or off, as a session outliving its configuration traps
        .translationTask(pair?.languages) { @Sendable session in
            guard let pair else { return }
            let requests = pair.asked.map { TranslationSession.Request(sourceText: $0, clientIdentifier: nil) }
            let answers: [String]
            do {
                answers = try await session.translations(from: requests).map(\.targetText)
            } catch {
                if !(error is CancellationError), !Task.isCancelled { await phone.refuse(pair, for: lines) }
                return
            }
            await phone.translated(LyricsReading.translations(answers, to: pair.asked, for: lines), by: pair, for: lines)
        }
    }
}
