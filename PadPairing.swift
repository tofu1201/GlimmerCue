import Foundation
import Darwin
import CryptoKit
import Security
import SystemConfiguration

// Every phone or tablet holds its own key, so one can be removed without
// disturbing the others. The Mac keeps only a hash of it.
struct PadDevice: Codable, Identifiable, Equatable {
    static let limit = 20
    let id: UUID
    var name: String
    let keyHash: String
    let paired: Date
    var lastSeen: Date

    static func hash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func cleanName(_ raw: String) -> String? {
        var name = raw.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > 90 { name.removeLast() }
        return name.isEmpty ? nil : name
    }

    static func suggestedName(kind: String?, homeScreen: Bool, existing: [String]) -> String {
        let base = (["iphone": "iPhone", "ipad": "iPad", "android": "Android", "computer": "電腦"][kind ?? ""] ?? "裝置")
            + (homeScreen ? "（主畫面）" : "")
        guard existing.contains(base) else { return base }
        return (2...).lazy.map { "\(base) \($0)" }.first { !existing.contains($0) }!
    }
}

struct PadPairing: Codable {
    // Carried by the QR code and link. A page exchanges it for a device key.
    private(set) var key: String
    // Absent in files written before devices had their own keys.
    var devices: [PadDevice]?
    let link: PadAddress
    let networkID: String?
    let port: UInt16

    init(link: PadAddress, networkID: String?, port: UInt16) throws {
        self.key = try Self.randomKey()
        self.link = link
        self.networkID = networkID
        self.port = port
    }

    static func randomKey() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CocoaError(.fileWriteUnknown)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    mutating func replaceLinkKey() throws { key = try Self.randomKey() }

    func sameSubnet(_ other: PadAddress) -> Bool {
        link.name == other.name && link.mask == other.mask && link.allows(other.ip)
    }

    static func localHostName() -> String? {
        guard let name = (SCDynamicStoreCopyLocalHostName(nil) as String?)?.lowercased(),
              (1...63).contains(name.utf8.count), name.first != "-", name.last != "-",
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else { return nil }
        return name + ".local"
    }

    static func resolves(_ host: String, to ip: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var first: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &first) == 0, let first else { return false }
        defer { freeaddrinfo(first) }
        for item in sequence(first: first, next: { $0.pointee.ai_next }) {
            if let address = item.pointee.ai_addr,
               UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr == inet_addr(ip) {
                return true
            }
        }
        return false
    }

    static func networkSignature(_ link: PadAddress) -> String? {
        let patterns = ["State:/Network/Service/[^/]+/IPv4"] as CFArray
        guard let states = SCDynamicStoreCopyMultiple(nil, nil, patterns) as? [String: [String: Any]] else { return nil }
        for value in states.values {
            guard value["InterfaceName"] as? String == link.name,
                  (value["Addresses"] as? [String])?.contains(link.ip) == true else { continue }
            let signature: String?
            if let known = value["NetworkSignature"] as? String, !known.isEmpty {
                signature = known
            } else if let router = value["Router"] as? String, let mac = value["ARPResolvedHardwareAddress"] as? String, !mac.isEmpty {
                signature = router + "/" + mac
            } else {
                signature = nil
            }
            if let signature { return SHA256.hash(data: Data(signature.utf8)).map { String(format: "%02x", $0) }.joined() }
        }
        return nil
    }
}

// The listener holds this lease until shutdown. A second copy cannot replace its pairing
// or start an independently authenticated listener using the same persistent state.
final class PadPairingStore {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacHelper-Pad", isDirectory: true)
    }
    private var directory: Int32 = -1
    private var lock: Int32 = -1

    init(at url: URL) throws {
        if mkdir(url.path, 0o700) != 0 && errno != EEXIST { throw Self.failure() }
        directory = open(url.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
        guard directory >= 0 else { throw Self.failure() }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        lock = openat(directory, "listener.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw Self.failure() }
        try Self.validateFile(lock)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Self.failure() }
    }

    deinit {
        if lock >= 0 { Darwin.close(lock) }
        if directory >= 0 { Darwin.close(directory) }
    }

    private static func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    private static func validateFile(_ fd: Int32) throws {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFREG,
              st.st_mode & 0o777 == 0o600, st.st_nlink == 1, st.st_size <= 8192 else {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    func read() throws -> PadPairing? {
        let fd = openat(directory, "pairing.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Self.failure() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try Self.validateFile(fd)
        guard let data = try file.read(upToCount: 8193), data.count <= 8192 else { throw CocoaError(.fileReadCorruptFile) }
        let value = try JSONDecoder().decode(PadPairing.self, from: data)
        guard value.key.utf8.count == 64, value.key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              value.port >= 1024, !value.link.name.isEmpty, value.link.mask != 0 else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    func save(_ state: PadPairing) throws {
        let data = try JSONEncoder().encode(state)
        let temporary = "." + UUID().uuidString
        let fd = openat(directory, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Self.failure() }
        defer { unlinkat(directory, temporary, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard renameat(directory, temporary, directory, "pairing.json") == 0 else { throw Self.failure() }
        _ = fsync(directory)
    }

    func revoke() throws {
        if unlinkat(directory, "pairing.json", 0) != 0 && errno != ENOENT { throw Self.failure() }
        _ = fsync(directory)
    }
}
