import Foundation

public enum YouTubeLocale: Sendable {
    public static let contentLanguages: [String] = [
        "en", "de", "es-419", "fr", "it", "ja", "ko", "pt", "ru", "tr", "zh-Hans", "zh-Hant",
    ]

    public static let contentRegions: [String] = [
        "AE", "AR", "AT", "AU", "BE", "BO", "BR", "CA", "CH", "CL", "CO", "CR", "CZ", "DE", "DK", "DO",
        "EC", "EE", "EG", "ES", "FI", "FR", "GB", "GT", "HK", "HN", "HU", "ID", "IE", "IL", "IN", "IS",
        "IT", "JP", "KE", "KR", "LU", "MX", "MY", "NG", "NI", "NL", "NO", "NZ", "PA", "PE", "PH", "PL",
        "PT", "PY", "RO", "RS", "RU", "SA", "SE", "SG", "SV", "TH", "TR", "TW", "TZ", "UA", "UG", "US",
        "UY", "VN", "ZA", "ZW",
    ]

    struct CompactNumberRule: Sendable {
        let decimal: Character
        let units: [String: Int]
    }

    private struct RelativeUnit: Sendable {
        let component: Calendar.Component
        let field: Date.RelativeFormatStyle.Field
    }

    private struct RelativeRule: Sendable {
        let languages: [String]
        let prefix: String?
        let suffix: String?
        let units: [String: RelativeUnit]

        init(
            _ languages: [String], prefix: String? = nil, suffix: String? = nil,
            h: [String], d: [String], w: [String], mo: [String], y: [String]
        ) {
            self.languages = languages
            self.prefix = prefix
            self.suffix = suffix
            self.units = YouTubeLocale.index([
                (RelativeUnit(component: .hour, field: .hour), h),
                (RelativeUnit(component: .day, field: .day), d),
                (RelativeUnit(component: .weekOfYear, field: .week), w),
                (RelativeUnit(component: .month, field: .month), mo),
                (RelativeUnit(component: .year, field: .year), y),
            ])
        }
    }

    private static let validLanguages = Set(contentLanguages)
    private static let validRegions = Set(contentRegions)
    private static let turkishLocale = Locale(identifier: "tr")

    static func isValidLanguage(_ code: String) -> Bool { validLanguages.contains(code) }
    static func isValidRegion(_ code: String) -> Bool { validRegions.contains(code) }

    private static func index<V>(_ groups: [(V, [String])]) -> [String: V] {
        var result: [String: V] = [:]
        for (value, keys) in groups {
            for key in keys { result[key] = value }
        }
        return result
    }

    private static let albumTypes: [String: AlbumType] = index([
        (.album, [
            "album", "albums", "アルバム", "앨범", "专辑", "專輯", "alben", "álbum", "álbumes", "álbuns",
            "альбом", "альбомы", "albüm", "albümler",
        ]),
        (.ep, ["ep", "eps", "ep'ler"]),
        (.single, [
            "single", "singles", "シングル", "싱글", "单曲", "單曲", "sencillo", "sencillos", "singolo",
            "singoli", "сингл", "синглы", "single'lar",
        ]),
        (.audiobook, [
            "audiobook", "audiobooks", "オーディオブック", "오디오북", "有声书", "有聲書", "hörbuch", "hörbücher",
            "audiolibro", "audiolibros", "livre audio", "livres audio", "audiolibri", "audiolivro", "audiolivros",
            "аудиокнига", "аудиокниги", "sesli kitap", "sesli kitaplar",
        ]),
        (.show, [
            "show", "shows", "番組", "프로그램", "节目", "節目", "sendung", "programa", "émission",
            "programma", "шоу", "program",
        ]),
    ])

    private static let englishAlbumTypes: [String: AlbumType] = [
        "album": .album, "albums": .album, "ep": .ep, "single": .single, "singles": .single, "audiobook": .audiobook, "show": .show,
    ]

    private static let englishTypeLabels: Set<String> = [
        "Song", "Video", "Episode", "Podcast", "Album", "Single", "EP", "Playlist", "Artist", "Profile",
    ]

    private static let typeLabels: Set<String> = Set(albumTypes.keys).union([
        "song", "video", "episode", "podcast", "playlist", "artist", "profile",
        "曲", "動画", "エピソード", "ポッドキャスト", "プレイリスト", "アーティスト", "プロフィール",
        "노래", "동영상", "에피소드", "팟캐스트", "재생목록", "아티스트", "프로필",
        "歌曲", "视频", "分集", "播客", "播放列表", "音乐人", "个人资料",
        "影片", "單集", "播放清單", "藝人", "個人檔案",
        "titel", "folge", "künstler", "profil", "canción", "episodio", "lista", "artista", "perfil",
        "titre", "chanson", "vidéo", "épisode", "artiste", "brano", "profilo", "música", "vídeo", "episódio",
        "трек", "песня", "видео", "выпуск", "подкаст", "плейлист", "исполнитель", "профиль",
        "şarkı", "parça", "bölüm", "oynatma listesi", "sanatçı",
    ])

    private static let variousArtists: Set<String> = [
        "various artists", "群星", "オムニバス", "ヴァリアス・アーティスト", "varios artistas",
        "artistes divers", "artisti vari", "vários artistas", "разные исполнители", "çeşitli sanatçılar",
    ]

    private static let otherVersionsTitles: Set<String> = [
        "other versions", "他のバージョン", "다른 버전", "其他版本", "weitere versionen", "otras versiones",
        "autres versions", "altre versioni", "outras versões", "другие версии", "diğer versiyonlar",
    ]

    private static let singlesShelfFragments: [String] = [
        "single", "シングル", "싱글", "单曲", "單曲", "sencillo", "singol", "сингл",
    ]

    private static let homeShelfTitles: [String: String] = index([
        ("Speed dial", [
            "listen again", "speed dial", "もう一度聴く", "クイックアクセス", "다시 듣기", "스피드 다이얼",
            "바로 듣기", "再听一遍", "再次收听", "快速拨号", "快捷播放", "再聽一遍", "再次收聽", "快速撥號",
            "nochmal anhören", "noch einmal anhören", "wieder anhören", "kurzwahl", "schnellzugriff",
            "volver a escuchar", "escuchar de nuevo", "acceso rápido", "réécouter", "écouter à nouveau",
            "accès rapide", "riascolta", "selezione rapida", "accesso rapido", "ouvir de novo", "acesso rápido",
            "послушать снова", "быстрый доступ", "tekrar dinle", "hızlı erişim",
        ]),
        ("Song mixes", [
            "song mixes", "quick picks", "start radio from a song", "曲のミックス", "クイックピック",
            "曲からラジオを開始", "노래 믹스", "빠른 선곡", "歌曲合辑", "快速点播", "歌曲合輯", "快速點播",
            "titel-mixe", "song-mixe", "kurzauswahl", "mixes de canciones", "selección rápida", "mix de morceaux",
            "sélection rapide", "mix di brani", "scelte rapide", "mixes de músicas", "escolhas rápidas",
            "миксы песен", "быстрые подборки", "parça mixleri", "hızlı seçimler",
        ]),
        ("Forgotten favorites", [
            "forgotten favorites", "懐かしのお気に入り", "久しぶりのお気に入り", "忘れかけていたお気に入り",
            "懐かしいお気に入り", "잊고 있던 애청곡", "잊고 있던 즐겨찾기", "久违的最爱", "遗忘的挚爱",
            "曾经的最爱", "久違的最愛", "遺忘的摯愛", "曾經的最愛", "vergessene favoriten", "alte favoriten",
            "favoritos olvidados", "favoris oubliés", "preferiti dimenticati", "favoritos esquecidos",
            "давно не слушали", "забытые треки", "unutulan favoriler",
        ]),
        ("Trending songs for you", [
            "trending songs for you", "おすすめの話題の曲", "あなた向けの急上昇の曲", "맞춤 인기 급상승 노래",
            "为你推荐的流行歌曲", "為你推薦的熱門歌曲", "angesagte titel für dich",
            "canciones en tendencia para ti", "titres tendance pour vous", "brani di tendenza per te",
            "músicas em alta para você", "песни в тренде для вас", "size özel trend parçalar",
        ]),
        ("Mixed for you", [
            "mixed for you", "おすすめのミックス", "あなたへのおすすめミックス", "맞춤 믹스", "为你打造的合辑",
            "為你打造的合輯", "für dich gemixt", "mixes para ti", "mixé pour vous", "mix per te",
            "mixes para você", "миксы для вас", "size özel mixler",
        ]),
        ("Fresh finds, old favorites", [
            "fresh finds, old favorites", "新しい発見とお気に入り", "新着と定番", "새로운 발견, 오랜 애청곡",
            "新发现，老最爱", "新發現，老最愛", "neue funde, alte favoriten", "nuevos hallazgos, viejos favoritos",
            "découvertes et favoris", "nuove scoperte, vecchi preferiti", "novas descobertas, velhos favoritos",
            "новое и любимое", "yeni keşifler, eski favoriler",
        ]),
    ])

    private static let songCountExactWords: Set<String> = [
        "song", "songs", "track", "tracks", "titel", "canción", "canciones",
        "titre", "titres", "brano", "brani", "música", "músicas", "şarkı", "parça",
    ]
    private static let songCountSubstrings: [String] = ["曲", "곡", "首歌", "трек", "композиц"]
    private static let viewCountExactWords: Set<String> = ["view", "views", "vista", "vistas", "vue", "vues"]
    private static let viewCountSubstrings: [String] = [
        "回視聴", "조회수", "次观看", "觀看次數", "aufruf", "visualizza", "visualizaç", "просмотр", "görüntüleme",
    ]

    private static let defaultCompactNumberRule = CompactNumberRule(
        decimal: ".", units: ["k": 3, "m": 6, "b": 9]
    )

    private static let compactNumberRules: [String: CompactNumberRule] = {
        let base = defaultCompactNumberRule.units
        func dot(_ extra: [String: Int]) -> CompactNumberRule {
            CompactNumberRule(decimal: ".", units: base.merging(extra) { _, new in new })
        }
        func comma(_ units: [String: Int]) -> CompactNumberRule {
            CompactNumberRule(decimal: ",", units: units)
        }
        return [
            "ja": dot(["万": 4, "億": 8]),
            "ko": dot(["천": 3, "만": 4, "억": 8]),
            "zh-Hans": dot(["万": 4, "亿": 8]),
            "zh-Hant": dot(["萬": 4, "億": 8]),
            "es-419": dot(["mil": 3]),
            "de": comma(["tsd": 3, "mio": 6, "mrd": 9, "k": 3, "m": 6]),
            "fr": comma(["k": 3, "m": 6, "md": 9]),
            "it": comma(["k": 3, "mln": 6, "mld": 9, "mrd": 9]),
            "pt": comma(["mil": 3, "mi": 6, "bi": 9]),
            "ru": comma(["тыс": 3, "млн": 6, "млрд": 9]),
            "tr": comma(["b": 3, "mn": 6, "mr": 9]),
        ]
    }()

    private static let allRelativeRules: [RelativeRule] = [
        RelativeRule(["en"], suffix: " ago", h: ["h", "hr", "hrs", "hour", "hours"], d: ["d", "day", "days"], w: ["w", "wk", "wks", "week", "weeks"], mo: ["mo", "mos", "month", "months"], y: ["y", "yr", "yrs", "year", "years"]),
        RelativeRule(["ja", "zh-Hans", "zh-Hant"], suffix: "前", h: ["時間", "小时", "小時"], d: ["日", "天"], w: ["週間", "周", "週"], mo: ["か月", "ヶ月", "カ月", "箇月", "个月", "個月"], y: ["年"]),
        RelativeRule(["ko"], suffix: "전", h: ["시간"], d: ["일"], w: ["주", "주일"], mo: ["개월"], y: ["년"]),
        RelativeRule(["de"], prefix: "vor ", h: ["std", "stunde", "stunden"], d: ["tg", "tag", "tage", "tagen"], w: ["wo", "woche", "wochen"], mo: ["mon", "monat", "monate", "monaten"], y: ["j", "jahr", "jahre", "jahren"]),
        RelativeRule(["es-419"], prefix: "hace ", h: ["h", "hora", "horas"], d: ["d", "día", "días"], w: ["sem", "semana", "semanas"], mo: ["mes", "meses"], y: ["año", "años"]),
        RelativeRule(["fr"], prefix: "il y a ", h: ["h", "heure", "heures"], d: ["j", "jour", "jours"], w: ["sem", "semaine", "semaines"], mo: ["mois"], y: ["an", "ans"]),
        RelativeRule(["it"], suffix: " fa", h: ["h", "ora", "ore"], d: ["g", "gg", "giorno", "giorni"], w: ["sett", "settimana", "settimane"], mo: ["mese", "mesi"], y: ["anno", "anni"]),
        RelativeRule(["pt"], prefix: "há ", h: ["h", "hora", "horas"], d: ["d", "dia", "dias"], w: ["sem", "semana", "semanas"], mo: ["mês", "meses"], y: ["ano", "anos"]),
        RelativeRule(["ru"], suffix: " назад", h: ["ч", "час", "часа", "часов"], d: ["дн", "день", "дня", "дней"], w: ["нед", "неделя", "неделю", "недели", "недель"], mo: ["мес", "месяц", "месяца", "месяцев"], y: ["г", "год", "года", "лет"]),
        RelativeRule(["tr"], suffix: " önce", h: ["sa", "saat"], d: ["gün"], w: ["hf", "hafta"], mo: ["ay"], y: ["yıl", "sene"]),
    ]

    private static let relativeRules = index(allRelativeRules.map { ($0, $0.languages) })

    static func albumType(for label: String, language: String) -> AlbumType? {
        language == InnerTube.english
            ? englishAlbumTypes[label.trimmingCharacters(in: .whitespaces).lowercased()]
            : albumTypes[normalized(label)]
    }

    static func isTypeLabel(_ text: String, language: String) -> Bool {
        language == InnerTube.english ? englishTypeLabels.contains(text) : typeLabels.contains(normalized(text))
    }
    static func isVariousArtists(_ name: String) -> Bool { variousArtists.contains(normalized(name)) }
    static func isOtherVersions(_ title: String) -> Bool { otherVersionsTitles.contains(normalized(title)) }
    static func homeShelfTitle(for title: String) -> String? { homeShelfTitles[normalized(title)] }
    static func compactNumberRule(for language: String) -> CompactNumberRule {
        compactNumberRules[language] ?? defaultCompactNumberRule
    }

    static func isSinglesShelf(_ title: String) -> Bool {
        let lowered = normalized(title)
        return singlesShelfFragments.contains { lowered.contains($0) }
    }

    static func isSongCount(_ text: String) -> Bool {
        guard text.contains(where: \.isASCIIDigit) else { return false }
        let lowered = normalized(text)
        guard matchesCount(lowered, exactWords: songCountExactWords, substrings: songCountSubstrings) else {
            return false
        }
        return !matchesCount(lowered, exactWords: viewCountExactWords, substrings: viewCountSubstrings, exactAfterDigit: true)
    }

    static func isViewCount(_ text: String) -> Bool {
        guard text.contains(where: \.isASCIIDigit) else { return false }
        return matchesCount(normalized(text), exactWords: viewCountExactWords, substrings: viewCountSubstrings, exactAfterDigit: true)
    }

    static func relativeUnit(
        in text: String, language: String
    ) -> (amount: Int, component: Calendar.Component, field: Date.RelativeFormatStyle.Field)? {
        guard let rule = relativeRules[language], text.contains(where: \.isASCIIDigit) else { return nil }
        let trimmed = trimmedSubstring(text)
        guard !trimmed.isEmpty else { return nil }
        var lowered = language == "tr"
            ? trimmed.lowercased(with: turkishLocale)
            : foldCombiningDot(trimmed.lowercased())
        if lowered.unicodeScalars.contains(where: { $0 == "\u{00A0}" || $0 == "\u{202F}" }) {
            var scalars = String.UnicodeScalarView()
            scalars.reserveCapacity(lowered.unicodeScalars.count)
            for scalar in lowered.unicodeScalars {
                scalars.append(scalar == "\u{00A0}" || scalar == "\u{202F}" ? " " : scalar)
            }
            lowered = String(scalars)
        }
        return matchRelative(lowered, using: rule)
    }

    private static func matchRelative(
        _ lowered: String, using rule: RelativeRule
    ) -> (amount: Int, component: Calendar.Component, field: Date.RelativeFormatStyle.Field)? {
        var rest: Substring = lowered[...]
        if let prefix = rule.prefix {
            guard rest.hasPrefix(prefix) else { return nil }
            rest = rest.dropFirst(prefix.count)
        }
        if let suffix = rule.suffix {
            guard rest.hasSuffix(suffix) else { return nil }
            rest = rest.dropLast(suffix.count)
        }
        while rest.first == " " { rest = rest.dropFirst() }
        while rest.last == " " { rest = rest.dropLast() }
        let digits = rest.prefix(while: \.isASCIIDigit)
        guard !digits.isEmpty, digits.count <= 4, let amount = Int(digits) else { return nil }
        var unit = rest.dropFirst(digits.count)
        while unit.first == " " { unit = unit.dropFirst() }
        while let last = unit.last, last == " " || last == "." { unit = unit.dropLast() }
        guard let matched = rule.units[String(unit)] else { return nil }
        return (amount, matched.component, matched.field)
    }

    private static func matchesCount(
        _ lowered: String, exactWords: Set<String>, substrings: [String], exactAfterDigit: Bool = false
    ) -> Bool {
        let firstDigit = exactAfterDigit ? lowered.firstIndex(where: \.isASCIIDigit) : nil
        var index = lowered.startIndex
        while index < lowered.endIndex {
            if lowered[index].isLetter {
                let start = index
                repeat {
                    lowered.formIndex(after: &index)
                } while index < lowered.endIndex && lowered[index].isLetter
                if !exactAfterDigit || firstDigit.map({ $0 < start }) == true,
                   exactWords.contains(String(lowered[start..<index])) {
                    return true
                }
            } else {
                lowered.formIndex(after: &index)
            }
        }
        return substrings.contains { lowered.contains($0) }
    }

    private static func normalized(_ text: String) -> String {
        let trimmed = trimmedSubstring(text)
        guard !trimmed.isEmpty else { return "" }
        return foldCombiningDot(trimmed.lowercased())
    }

    private static func trimmedSubstring(_ text: String) -> Substring {
        var start = text.startIndex
        var end = text.endIndex
        while start < end, text[start].isWhitespace || text[start].isNewline {
            text.formIndex(after: &start)
        }
        while end > start {
            let prev = text.index(before: end)
            guard text[prev].isWhitespace || text[prev].isNewline else { break }
            end = prev
        }
        return text[start..<end]
    }

    private static func foldCombiningDot(_ lowered: String) -> String {
        guard lowered.unicodeScalars.contains("\u{0307}") else { return lowered }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(lowered.unicodeScalars.count)
        var prevIsI = false
        for scalar in lowered.unicodeScalars {
            if scalar == "\u{0307}", prevIsI {
                prevIsI = false
                continue
            }
            scalars.append(scalar)
            prevIsI = scalar == "i"
        }
        return String(scalars)
    }
}
