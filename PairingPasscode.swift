import AppKit
import Foundation

// A short code typed on the device replaces copying the full link between devices.
// It is only valid for a few minutes, and repeated guesses withdraw it.
struct PairingPasscode: Equatable {
    enum Outcome: Equatable {
        case accepted
        case wrong(remaining: Int)
        case unavailable
    }

    static let lifetime: TimeInterval = 5 * 60
    static let allowedFailures = 5

    let value: String
    let created: Date
    private(set) var failures = 0
    var expires: Date { created.addingTimeInterval(Self.lifetime) }
    var formatted: String { value.prefix(3) + " " + value.suffix(3) }

    init(now: Date = Date()) {
        // Int.random uses the system's cryptographically secure generator.
        self.init(value: String(format: "%06d", Int.random(in: 0..<1_000_000)), now: now)
    }

    init(value: String, now: Date) {
        self.value = value
        self.created = now
    }

    func isUsable(at now: Date = Date()) -> Bool {
        now >= created && now < expires && failures < Self.allowedFailures
    }

    // The code stays valid until it expires: Safari and its Home Screen app keep
    // separate storage, so one person commonly pairs twice in a row.
    mutating func attempt(_ guess: String, now: Date = Date()) -> Outcome {
        guard isUsable(at: now) else { return .unavailable }
        if guess == value { return .accepted }
        failures += 1
        return failures < Self.allowedFailures ? .wrong(remaining: Self.allowedFailures - failures) : .unavailable
    }
}

// Text sent from a paired device. It travels percent-encoded in one request header.
enum SharedText {
    static let maximumEncodedLength = 12_000

    static func decode(_ header: String?) -> String? {
        guard let header, header.utf8.count <= maximumEncodedLength, let text = header.removingPercentEncoding,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.contains("\0") else { return nil }
        return text
    }

    static func webLink(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: \.isWhitespace), let url = URL(string: trimmed),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return nil }
        return url
    }

    static func copy(_ text: String, to board: NSPasteboard = .general) -> Bool {
        board.clearContents()
        return board.setString(text, forType: .string)
    }
}
