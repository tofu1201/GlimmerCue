import Foundation

struct ProviderLyrics {
    let source: String
    let text: String
}

@MainActor
final class LyricsProviders {
    struct Result {
        var lyrics: ProviderLyrics?
        var failed = false
        var limited = false
    }
    private enum Provider: CaseIterable {
        case netease, qq
        var name: String { self == .netease ? "網易雲音樂" : "QQ 音樂" }
    }
    private struct Candidate {
        let id: String
        let score: Int
    }
    private enum Failure: Error { case paused, invalidResponse }
    private let session: URLSession
    private var retryAt: [Provider: Date] = [:]
    var nextRetry: Date { retryAt.values.filter { $0 > Date() }.min() ?? .distantPast }

    init(configuration: URLSessionConfiguration) {
        session = URLSession(configuration: configuration, delegate: LyricsRedirectPolicy(), delegateQueue: nil)
    }

    func lookup(title: String, artist: String, album: String, duration: Double) async throws -> Result {
        var result = Result()
        let query = LyricsMatch.supplementalQuery(title: title, artist: artist)
        for provider in Provider.allCases {
            try Task.checkCancellation()
            if let retry = retryAt[provider], retry > Date() { result.limited = true; continue }
            do {
                let data = try await json(searchRequest(query, provider: provider), provider: provider)
                let songs: [[String: Any]]
                if provider == .netease {
                    guard (data["code"] as? Int) == 200 else { throw Failure.invalidResponse }
                    songs = (data["result"] as? [String: Any])?["songs"] as? [[String: Any]] ?? []
                } else {
                    guard (data["code"] as? Int) == 0,
                          let response = data["req_1"] as? [String: Any], response["code"] as? Int == 0 else { throw Failure.invalidResponse }
                    let body = (response["data"] as? [String: Any])?["body"] as? [String: Any]
                    songs = (body?["song"] as? [String: Any])?["list"] as? [[String: Any]] ?? []
                }
                let records = songs.flatMap { song in
                    [song] + (song["grp"] as? [[String: Any]] ?? song["group"] as? [[String: Any]] ?? [])
                }
                let ranked = records.prefix(100).compactMap { song -> Candidate? in
                    let name = song[provider == .netease ? "name" : "title"] as? String ?? ""
                    let artists = song[provider == .netease ? "artists" : "singer"] as? [[String: Any]] ?? []
                    let singers = artists.compactMap { $0["name"] as? String }.joined(separator: ", ")
                    let recordAlbum = song["album"] as? [String: Any]
                    let seconds = (song[provider == .netease ? "duration" : "interval"] as? NSNumber)?.doubleValue ?? 0
                    guard let score = LyricsMatch.score(title: title, artist: artist, album: album, duration: duration,
                                                        candidateTitle: name, candidateArtist: singers,
                                                        candidateAlbum: recordAlbum?[provider == .netease ? "name" : "title"] as? String,
                                                        candidateDuration: provider == .netease ? seconds / 1000 : seconds) else { return nil }
                    let id = provider == .netease ? (song["id"] as? NSNumber)?.stringValue : song["mid"] as? String
                    guard let id, !id.isEmpty else { return nil }
                    return Candidate(id: id, score: score)
                }.sorted { $0.score > $1.score }
                guard let score = ranked.first?.score else { continue }
                var seen = Set<String>()
                let best = ranked.filter { $0.score == score && seen.insert($0.id).inserted }
                guard best.count <= 2 else { continue }
                var winner: String?
                var ambiguous = false
                for candidate in best {
                    let response = try await json(lyricRequest(candidate.id, provider: provider), provider: provider)
                    let lyric: String
                    if provider == .netease {
                        guard response["code"] as? Int == 200 else { throw Failure.invalidResponse }
                        lyric = (response["lrc"] as? [String: Any])?["lyric"] as? String ?? ""
                    } else {
                        guard (response["retcode"] as? Int ?? response["code"] as? Int) == 0 else { throw Failure.invalidResponse }
                        let raw = response["lyric"] as? String ?? ""
                        lyric = raw.contains("[") ? raw : Data(base64Encoded: raw).flatMap { String(data: $0, encoding: .utf8) } ?? raw
                    }
                    let text = lyric.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    if let winner, LyricsMatch.simplified(winner) != LyricsMatch.simplified(text) { ambiguous = true; break }
                    winner = text
                }
                if let winner, !ambiguous {
                    let lyrics = ProviderLyrics(source: provider.name, text: winner)
                    if TextLyrics.hasTimedLines(winner) { result.lyrics = lyrics; return result }
                    if result.lyrics == nil { result.lyrics = lyrics }
                }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                if case Failure.paused = error { result.limited = true }
                else { result.failed = true; retryAt[provider] = Date().addingTimeInterval(30) }
            }
        }
        return result
    }

    private func searchRequest(_ query: String, provider: Provider) throws -> URLRequest {
        if provider == .netease {
            return request("https://music.163.com/api/search/get/web", fields: ["s": query, "type": "1", "limit": "20", "offset": "0"])
        }
        var value = request("https://u6.y.qq.com/cgi-bin/musicu.fcg")
        value.httpMethod = "POST"
        value.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        value.httpBody = try JSONSerialization.data(withJSONObject: ["req_1": [
            "module": "music.search.SearchCgiService", "method": "DoSearchForQQMusicDesktop",
            "param": ["query": query, "search_type": 0, "num_per_page": 20, "page_num": 1]]])
        return value
    }

    private func lyricRequest(_ id: String, provider: Provider) -> URLRequest {
        if provider == .netease {
            return request("https://music.163.com/api/song/lyric", fields: ["id": id, "lv": "-1", "kv": "-1", "tv": "-1"])
        }
        var request = request("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = [URLQueryItem(name: "songmid", value: id), URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "nobase64", value: "1")]
        request.httpBody = body.percentEncodedQuery?.data(using: .utf8)
        return request
    }

    private func request(_ url: String, fields: [String: String] = [:]) -> URLRequest {
        var components = URLComponents(string: url)!
        if !fields.isEmpty { components.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("GlimmerCue/2.3", forHTTPHeaderField: "User-Agent")
        request.setValue(url.contains("163.com") ? "https://music.163.com/" : "https://c.y.qq.com/", forHTTPHeaderField: "Referer")
        return request
    }

    private func json(_ request: URLRequest, provider: Provider) async throws -> [String: Any] {
        try Task.checkCancellation()
        if let retry = retryAt[provider], retry > Date() { throw Failure.paused }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        if http.statusCode == 429 {
            retryAt[provider] = Date().addingTimeInterval(TextLyrics.retryDelay(http.value(forHTTPHeaderField: "Retry-After")))
            throw Failure.paused
        }
        if [401, 403, 451].contains(http.statusCode) {
            retryAt[provider] = Date().addingTimeInterval(900)
            throw Failure.paused
        }
        guard http.statusCode == 200, data.count <= 3 * 1024 * 1024,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidResponse }
        if let code = object["code"] as? Int, [-460, -462, 429].contains(code) {
            retryAt[provider] = Date().addingTimeInterval(300)
            throw Failure.paused
        }
        return object
    }
}
