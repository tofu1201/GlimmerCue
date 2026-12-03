import Foundation

enum LyricsMatch {
    // Credits may move between the title and artist fields across services.
    // Remove only a marked guest credit. Keep subtitles and recording qualifiers.
    private static let featured = try! NSRegularExpression(
        pattern: #"(?i)[(\[]\s*(?:feat(?:uring)?\.?|ft\.?)\s+([^()\[\]]+)[)\]]|\s+(?:feat(?:uring)?\.?|ft\.?)\s+([^()\[\]]+?)(?=\s+[–—-]\s+|\s*(?:\(|\[)|$)"#
    )
    private static let artistSeparator = try! NSRegularExpression(
        pattern: #"(?i)\s*(?:,|;|、|，|；)\s*|\s+(?:&|×|x|/|and|feat(?:uring)?\.?|ft\.?)\s+"#
    )
    private static let performanceWord = try! NSRegularExpression(
        pattern: #"(?i)\b(?:live|remix|mix|acoustic|instrumental|karaoke|demo|remaster(?:ed)?|edit|version|unplugged|sped up|slowed)\b|現場|现场|伴奏|純音樂|纯音乐|不插電|不插电"#
    )
    private static let liveAlbum = try! NSRegularExpression(
        pattern: #"(?i)(?:\blive\s+(?:at|in|from|on)\b|\bMTV\s+unplugged\b|演唱會現場|演唱会现场)"#
    )

    static func searchTitle(_ title: String) -> String { titleParts(title).title }
    static func searchArtist(_ artist: String) -> String {
        artistParts(artist).first ?? artist.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func score(title: String, artist: String, album: String, duration: Double,
                      candidateTitle: String, candidateArtist: String, candidateAlbum: String?,
                      candidateDuration: Double) -> Int? {
        guard duration.isFinite, candidateDuration.isFinite, duration > 0, candidateDuration > 0 else { return nil }
        let difference = abs(duration - candidateDuration)
        guard difference <= 3 else { return nil }

        let wanted = titleParts(title), found = titleParts(candidateTitle)
        let titleKey = key(wanted.title)
        guard !titleKey.isEmpty, titleKey == key(found.title) else { return nil }
        let albumKey = key(album)
        let sameAlbum = !albumKey.isEmpty && albumKey == key(candidateAlbum ?? "")
        if let candidateAlbum, !albumKey.isEmpty, !key(candidateAlbum).isEmpty, !sameAlbum,
           contains(liveAlbum, album) != contains(liveAlbum, candidateAlbum) { return nil }

        let artists = artistParts(artist).map(key).filter { !$0.isEmpty }
        let otherArtists = artistParts(candidateArtist).map(key).filter { !$0.isEmpty }
        guard let primary = artists.first, let otherPrimary = otherArtists.first else { return nil }
        let credits = Set(artists).union(wanted.guests)
        let otherCredits = Set(otherArtists).union(found.guests)
        let sameCredits = credits == otherCredits
        guard difference <= 2 || (sameAlbum && sameCredits) else { return nil }

        let confidence: Int
        if sameCredits {
            // Changing only the order of the same performers is common.
            confidence = 40
        } else {
            // Accept omitted guests, never two explicitly conflicting lineups.
            guard credits.isSubset(of: otherCredits) || otherCredits.isSubset(of: credits),
                  primary == otherPrimary else { return nil }
            let primaryOnlySide = credits.count == 1 || otherCredits.count == 1
            guard primaryOnlySide, sameAlbum, difference <= 1.5 else { return nil }
            confidence = 25
        }

        let albumBonus = sameAlbum ? 12 : 0
        let timeBonus = 6 - Int((2 * difference).rounded())
        return confidence + albumBonus + timeBonus
    }

    private static func key(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
        // Join punctuation and whitespace consistently, e.g. "Don't" and "Don’t".
        let letters = folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return letters.isEmpty ? folded.trimmingCharacters(in: .whitespacesAndNewlines) : String(letters)
    }

    private static func contains(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func artistParts(_ text: String) -> [String] {
        let parts = artistSeparator.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                           withTemplate: "\n")
        return parts.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func titleParts(_ text: String) -> (title: String, guests: Set<String>) {
        let text = text.precomposedStringWithCompatibilityMapping
        let matches = featured.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let base = NSMutableString(string: text)
        var guests = Set<String>()
        for match in matches.reversed() {
            let range = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
            let credit = (text as NSString).substring(with: range)
            guard !contains(performanceWord, credit) else { continue }
            guests.formUnion(artistParts(credit).map(key).filter { !$0.isEmpty })
            base.replaceCharacters(in: match.range, with: " ")
        }
        let stripped = (base as String).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (stripped.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : stripped, guests)
    }
}
