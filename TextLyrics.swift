import Foundation

@MainActor
final class TextLyrics {
    private(set) var state = "waiting"
    private enum Endpoint { case exact, search(title: String, artist: String) }
    private enum Outcome { case ready(Data, plainWords: String?), instrumental, noMatch, rejected, limited }

    private struct Track: Hashable {
        let id: String, title: String, artist: String, album: String
        let duration: Double
        init?(_ clock: [String: Any]?) {
            guard let clock, let id = clock["trackID"] as? String, !id.isEmpty,
                  let title = clock["title"] as? String, !title.isEmpty,
                  let artist = clock["artist"] as? String, !artist.isEmpty,
                  let seconds = clock["duration"] as? Double, seconds.isFinite,
                  seconds > 0, seconds <= Double(Int32.max) else { return nil }
            self.id = id
            self.title = title
            self.artist = artist
            album = clock["album"] as? String ?? ""
            duration = seconds
        }

        func request(_ endpoint: Endpoint) -> URLRequest {
            var components = URLComponents()
            components.scheme = "https"
            components.host = "lrclib.net"
            switch endpoint {
            case .exact:
                components.path = "/api/get"
                var items = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
                if !album.isEmpty { items.append(URLQueryItem(name: "album_name", value: album)) }
                items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
                components.queryItems = items
            case .search(let title, let artist):
                components.path = "/api/search"
                components.queryItems = [URLQueryItem(name: "track_name", value: title),
                                         URLQueryItem(name: "artist_name", value: artist)]
            }
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 8
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
            request.setValue("MacHelper-Lyrics/\(version) (local macOS application; local.tofu.MacHelper)", forHTTPHeaderField: "User-Agent")
            return request
        }
    }

    private struct Entry {
        let state: String
        let data: Data?
        let expires: Date
        let failures: Int
        let revision: String
        var used: Int
    }
    private let session: URLSession
    private let supplemental: LyricsProviders
    var contentRevision: String? {
        guard let current, state == "ready" else { return nil }
        return cache[current]?.revision
    }
    private var cache: [Track: Entry] = [:]
    private var useCount = 0
    private var current: Track?
    private var pending: Task<Void, Never>?
    private var generation = UUID()
    private var limitedUntil = Date.distantPast

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 12
        session = URLSession(configuration: configuration, delegate: LyricsRedirectPolicy(), delegateQueue: nil)
        supplemental = LyricsProviders(configuration: configuration)
    }

    func update(_ clock: [String: Any]?, fetch: Bool) {
        let next = Track(clock)
        if next != current || (!fetch && pending != nil) { cancelRequest() }
        current = next
        guard let track = next else { state = "waiting"; return }
        let now = Date()
        if let entry = cache[track], entry.expires > now {
            useCount += 1
            cache[track]?.used = useCount
            state = entry.state
            return
        }
        guard fetch else { state = "waiting"; return }
        guard pending == nil else { return }
        state = "loading"
        let ticket = generation
        pending = Task { [weak self] in
            guard let self else { return }
            defer { if generation == ticket { pending = nil } }
            do {
                let result = try await resolve(track, ticket: ticket)
                guard generation == ticket else { return }
                switch result {
                case .ready(let data, let plainWords): store(track, "ready", data: data, ttl: plainWords == nil ? 7 * 86400 : 300)
                case .instrumental: store(track, "instrumental", ttl: 7 * 86400)
                case .noMatch, .rejected: store(track, "unavailable", ttl: 3600)
                case .limited:
                    let retries = [limitedUntil, supplemental.nextRetry].filter { $0 > Date() }
                    store(track, "limited", ttl: max(1, min(60, retries.min()?.timeIntervalSinceNow ?? 60)))
                }
            } catch {
                guard generation == ticket else { return }
                transientFailure(track)
            }
        }
    }

    private func resolve(_ track: Track, ticket: UUID) async throws -> Outcome {
        var outcome: Outcome = .noMatch
        var failed = false
        do {
            outcome = try await lookup(track, via: .exact, ticket: ticket)
            switch outcome {
            case .noMatch, .rejected: outcome = try await search(track, ticket: ticket)
            case .ready(_, let words?):
                if let timed = try? await search(track, ticket: ticket, timedWords: words),
                   case .ready(_, nil) = timed { outcome = timed }
            default: break
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            failed = true
        }
        try Task.checkCancellation()
        guard generation == ticket else { throw CancellationError() }
        switch outcome {
        case .ready(_, nil), .instrumental: return outcome
        default: break
        }
        let extra = try await supplemental.lookup(title: track.title, artist: track.artist, album: track.album, duration: track.duration)
        guard generation == ticket else { throw CancellationError() }
        if let lyrics = extra.lyrics {
            let lines = Self.parse(lyrics.text)
            let timed = lines.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if timed || !Self.isReady(outcome) {
                let plain = timed ? lines.map(\.text).joined(separator: "\n") : lyrics.text
                let payload = Payload(trackID: track.id, lines: timed ? lines : [], plain: plain, source: lyrics.source)
                return .ready(try JSONEncoder().encode(payload), plainWords: timed ? nil : plain)
            }
        }
        if Self.isReady(outcome) { return outcome }
        if case .limited = outcome { return .limited }
        if extra.limited { return .limited }
        if failed || extra.failed { throw URLError(.cannotConnectToHost) }
        return outcome
    }

    private static func isReady(_ outcome: Outcome) -> Bool {
        if case .ready = outcome { return true }
        return false
    }

    static func hasTimedLines(_ text: String) -> Bool {
        parse(text).contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func search(_ track: Track, ticket: UUID, timedWords: String? = nil) async throws -> Outcome {
        var plainFallback: Outcome?
        var referenceWords = timedWords
        for query in LyricsMatch.searchQueries(title: track.title, artist: track.artist) {
            let outcome: Outcome
            do {
                outcome = try await lookup(track, via: .search(title: query.title, artist: query.artist),
                                           ticket: ticket, timedWords: referenceWords)
            } catch {
                if let plainFallback { return plainFallback }
                throw error
            }
            switch outcome {
            case .noMatch: continue
            case .ready(_, let words?):
                plainFallback = outcome
                referenceWords = words
            case .limited, .rejected: return plainFallback ?? outcome
            default: return outcome
            }
        }
        return plainFallback ?? .noMatch
    }

    private func lookup(_ track: Track, via endpoint: Endpoint, ticket: UUID, timedWords: String? = nil) async throws -> Outcome {
        try Task.checkCancellation()
        guard generation == ticket else { throw CancellationError() }
        guard limitedUntil <= Date() else { return .limited }
        let (body, response) = try await session.data(for: track.request(endpoint))
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 429 {
            // A service-wide limit still applies after a song change.
            let delay = Self.retryDelay(http.value(forHTTPHeaderField: "Retry-After"))
            limitedUntil = max(limitedUntil, Date().addingTimeInterval(delay + Double.random(in: 0.25...1.5)))
            return .limited
        }
        guard generation == ticket else { throw CancellationError() }
        switch http.statusCode {
        case 404: return .noMatch
        case 400, 422: return .rejected
        case 200:
            return try await Task.detached(priority: .utility) {
                try Self.decode(body, for: track, via: endpoint, timedWords: timedWords)
            }.value
        default: throw URLError(.badServerResponse)
        }
    }

    func payload(for trackID: String) -> Data? {
        guard let current, current.id == trackID, state == "ready" else { return nil }
        return cache[current]?.data
    }

    func stop() {
        cancelRequest()
        current = nil
        state = "waiting"
    }

    private func cancelRequest() {
        generation = UUID()
        pending?.cancel()
        pending = nil
    }

    private func transientFailure(_ track: Track) {
        let attempts = min((cache[track]?.failures ?? 0) + 1, 6)
        let delay = min(900, 25 * pow(2.0, Double(attempts - 1))) + Double.random(in: 0...5)
        store(track, "offline", ttl: delay, failures: attempts)
    }

    private func store(_ track: Track, _ status: String, data: Data? = nil, ttl: TimeInterval, failures: Int = 0) {
        useCount += 1
        cache[track] = Entry(state: status, data: data, expires: Date().addingTimeInterval(ttl), failures: failures, revision: UUID().uuidString, used: useCount)
        while cache.count > 100 || cache.values.reduce(0, { $0 + ($1.data?.count ?? 0) }) > 8 * 1024 * 1024 {
            guard let oldest = cache.min(by: { $0.value.used < $1.value.used })?.key else { break }
            cache.removeValue(forKey: oldest)
        }
        state = status
    }

    static func retryDelay(_ header: String?) -> TimeInterval {
        guard let header else { return 60 }
        if let seconds = Double(header), seconds.isFinite { return max(1, seconds) }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return fmt.date(from: header).map { max(1, $0.timeIntervalSinceNow) } ?? 60
    }

    private struct Record: Decodable {
        let trackName: String, artistName: String
        let albumName: String?
        let duration: Double
        let instrumental: Bool?
        let syncedLyrics: String?, plainLyrics: String?
    }

    private struct Line: Codable {
        let time: Double
        let text: String
    }
    private struct Payload: Encodable {
        let trackID: String
        let lines: [Line]
        let plain: String
        let source: String
    }

    // Two releases with identical metadata can still supply different lyrics.
    // Compare their words before choosing the entry that has timestamps.
    private struct Candidate {
        let payload: Payload?
        let words: String

        init?(_ record: Record, trackID: String) {
            if record.instrumental == true {
                payload = nil
                words = ""
                return
            }
            let plain = (record.plainLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var parsed = TextLyrics.parse(record.syncedLyrics ?? "")
            if parsed.isEmpty, plain.hasPrefix("[") { parsed = TextLyrics.parse(plain) }
            let timedWords = parsed.map(\.text).joined(separator: "\n")
            let hasTimedWords = timedWords.contains { !$0.isWhitespace }
            guard hasTimedWords || !plain.isEmpty else { return nil }
            payload = Payload(trackID: trackID, lines: hasTimedWords ? parsed : [], plain: plain, source: "LRCLIB")
            words = (hasTimedWords ? timedWords : plain).precomposedStringWithCanonicalMapping
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
    }

    nonisolated private static func decode(_ body: Data, for track: Track, via endpoint: Endpoint, timedWords: String?) throws -> Outcome {
        let records: [Record]
        switch endpoint {
        case .exact:
            guard body.count <= 512 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
            records = [try JSONDecoder().decode(Record.self, from: body)]
        case .search:
            guard body.count <= 3 * 1024 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
            records = try JSONDecoder().decode([Record].self, from: body)
        }
        let ranked = records.compactMap { record -> (Int, Record)? in
            let score = LyricsMatch.score(title: track.title, artist: track.artist, album: track.album,
                                          duration: track.duration, candidateTitle: record.trackName,
                                          candidateArtist: record.artistName, candidateAlbum: record.albumName,
                                          candidateDuration: record.duration)
            return score.map { ($0, record) }
        }.sorted { $0.0 > $1.0 }

        func sameWords(_ lhs: String, _ rhs: String) -> Bool {
            lhs == rhs || LyricsMatch.simplified(lhs) == LyricsMatch.simplified(rhs)
        }

        var winner: Candidate?
        var winningScore: Int?
        for (score, record) in ranked {
            if let winningScore, score < winningScore { break }
            guard let item = Candidate(record, trackID: track.id) else { continue }
            if let timedWords, !sameWords(item.words, timedWords) || item.payload?.lines.isEmpty != false { continue }
            if let previous = winner {
                guard sameWords(previous.words, item.words) else { return .noMatch }
                if previous.payload?.lines.isEmpty == true && item.payload?.lines.isEmpty == false {
                    winner = item
                }
            } else {
                winningScore = score
                winner = item
            }
        }
        guard let winner else { return .noMatch }
        guard let payload = winner.payload else { return .instrumental }
        return .ready(try JSONEncoder().encode(payload), plainWords: payload.lines.isEmpty ? winner.words : nil)
    }

    nonisolated private static let timeTag = try! NSRegularExpression(pattern: #"\[([0-9]{1,3}):([0-5][0-9])(?:[.:]([0-9]{1,3}))?\]"#)
    nonisolated private static let offsetTag = try! NSRegularExpression(pattern: #"^\[offset:\s*([+-]?[0-9]{1,9})\s*\]$"#, options: .caseInsensitive)

    nonisolated private static func parse(_ source: String) -> [Line] {
        var offset = 0.0
        var lines: [Line] = []
        var textBytes = 0
        for raw in source.components(separatedBy: .newlines) {
            let string = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let full = string as NSString
            var range = NSRange(location: 0, length: full.length)
            if let match = offsetTag.firstMatch(in: string, range: range) {
                offset = (Double(full.substring(with: match.range(at: 1))) ?? 0) / 1000
                continue
            }
            var times: [Double] = []
            while let match = timeTag.firstMatch(in: string, options: .anchored, range: range) {
                let minutes = Double(full.substring(with: match.range(at: 1)))!
                let seconds = Double(full.substring(with: match.range(at: 2)))!
                let fractions = match.range(at: 3)
                let fraction = fractions.location == NSNotFound ? 0 : Double("0." + full.substring(with: fractions))!
                times.append(minutes * 60 + seconds + fraction)
                if lines.count + times.count > 8192 { return [] }
                var cursor = NSMaxRange(match.range)
                while cursor < full.length && [9, 32].contains(full.character(at: cursor)) { cursor += 1 }
                range = NSRange(location: cursor, length: full.length - cursor)
            }
            guard !times.isEmpty else { continue }
            let text = full.substring(with: range)
            textBytes += text.utf8.count * times.count
            guard textBytes <= 1024 * 1024 else { return [] }
            for time in times { lines.append(Line(time: time, text: text)) }
        }
        // Positive LRC offsets advance the displayed words. Retain source order on ties.
        return lines.enumerated().sorted {
            $0.element.time == $1.element.time ? $0.offset < $1.offset : $0.element.time < $1.element.time
        }.map { Line(time: max(0, $0.element.time - offset), text: $0.element.text) }
    }
}

final class LyricsRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" && ["lrclib.net", "music.163.com", "u6.y.qq.com", "c.y.qq.com"].contains(request.url?.host ?? "") ? request : nil)
    }
}
