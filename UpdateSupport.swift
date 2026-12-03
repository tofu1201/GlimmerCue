import Foundation
import CryptoKit
import Security
import Darwin

struct AppVersion: Comparable, Equatable {
    let numbers: [Int]
    init?(_ string: String) {
        let value = string.hasPrefix("v") ? String(string.dropFirst()) : string
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              parts.allSatisfy({ Int($0) != nil }) else { return nil }
        numbers = parts.map { Int($0)! } + Array(repeating: 0, count: 4 - parts.count)
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
}

struct UpdateFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct UpdateJob: Codable {
    let source: String
    let target: String
    let previousExecutable: String
    let previousPID: Int32
    let version: String
    let certificateHash: String
    let resultFile: String
}

struct UpdateResult: Codable {
    let success: Bool
    let version: String
    let message: String
}

enum UpdateFiles {
    static let bundleID = "local.tofu.MacHelper"
    static var resultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GlimmerCue/UpdateResult.json")
    }

    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateFailure(message: "更新處理失敗：" + String((String(data: output, encoding: .utf8) ?? "").prefix(500)))
        }
        return String(data: output, encoding: .utf8) ?? ""
    }

    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func validateApp(_ url: URL, version: String, certificateHash: String) throws {
        guard let bundle = Bundle(url: url), bundle.bundleIdentifier == bundleID,
              bundle.executableURL?.lastPathComponent == "MacHelper",
              let actual = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let expectedVersion = AppVersion(version), AppVersion(actual) == expectedVersion else {
            throw UpdateFailure(message: "下載的 App 版本或識別資料不符。")
        }
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let fields = information as? [String: Any],
              let certificate = (fields[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first else {
            throw UpdateFailure(message: "下載的 App 簽章無法驗證。")
        }
        let hash = SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
        guard hash == certificateHash else { throw UpdateFailure(message: "下載的 App 並非由 GlimmerCue 發行憑證簽署。") }
        if let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String,
           let version = AppVersion(minimum) {
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: version.numbers[0], minorVersion: version.numbers[1], patchVersion: version.numbers[2])) else {
                throw UpdateFailure(message: "這個版本需要較新的 macOS。")
            }
        }
        #if arch(arm64)
        let architecture = 0x0100000c
        #else
        let architecture = 0x01000007
        #endif
        guard bundle.executableArchitectures?.contains(NSNumber(value: architecture)) == true else {
            throw UpdateFailure(message: "這個版本不支援目前的 Mac 處理器。")
        }
    }

    static func validateArchive(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size >= 22 else { throw UpdateFailure(message: "更新壓縮檔不完整。") }
        let tailSize = min(size, 65557)
        try file.seek(toOffset: size - tailSize)
        let tail = try file.read(upToCount: Int(tailSize)) ?? Data()
        func u16(_ data: Data, _ index: Int) -> UInt16 {
            UInt16(data[index]) | UInt16(data[index + 1]) << 8
        }
        func u32(_ data: Data, _ index: Int) -> UInt32 {
            UInt32(u16(data, index)) | UInt32(u16(data, index + 2)) << 16
        }
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
            u32(tail, $0) == 0x06054b50 && $0 + 22 + Int(u16(tail, $0 + 20)) == tail.count
        }), u16(tail, end + 4) == 0, u16(tail, end + 6) == 0 else {
            throw UpdateFailure(message: "更新壓縮檔格式不支援。")
        }
        let count = Int(u16(tail, end + 10)), length = Int(u32(tail, end + 12)), offset = UInt64(u32(tail, end + 16))
        guard count > 0, count < 65535, offset + UInt64(length) <= size - tailSize + UInt64(end) else {
            throw UpdateFailure(message: "更新壓縮檔索引不完整。")
        }
        try file.seek(toOffset: offset)
        let directory = try file.read(upToCount: length) ?? Data()
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 46 <= directory.count, u32(directory, cursor) == 0x02014b50 else {
                throw UpdateFailure(message: "更新壓縮檔索引無效。")
            }
            let nameLength = Int(u16(directory, cursor + 28))
            let next = cursor + 46 + nameLength + Int(u16(directory, cursor + 30)) + Int(u16(directory, cursor + 32))
            guard next <= directory.count,
                  let name = String(data: directory[(cursor + 46)..<(cursor + 46 + nameLength)], encoding: .utf8),
                  name == "GlimmerCue.app/" || name.hasPrefix("GlimmerCue.app/"),
                  !name.contains("\\"), !name.contains("\0"),
                  !name.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
                  (u32(directory, cursor + 38) >> 16) & 0xf000 != 0xa000 else {
                throw UpdateFailure(message: "更新壓縮檔含有不支援的路徑或連結。")
            }
            let localOffset = UInt64(u32(directory, cursor + 42))
            try file.seek(toOffset: localOffset)
            let local = try file.read(upToCount: 30) ?? Data()
            guard local.count == 30, u32(local, 0) == 0x04034b50, Int(u16(local, 26)) == nameLength,
                  let localName = try file.read(upToCount: nameLength),
                  localName == directory.subdata(in: (cursor + 46)..<(cursor + 46 + nameLength)) else {
                throw UpdateFailure(message: "更新壓縮檔的檔名索引不符。")
            }
            cursor = next
        }
    }

    static func writeResult(_ result: UpdateResult, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(result).write(to: url, options: .atomic)
    }

    static func extractArchive(_ archive: URL, into directory: URL) throws {
        try validateArchive(archive)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard let resolved = realpath(directory.path, nil) else {
            throw UpdateFailure(message: "無法建立更新解壓縮目錄。")
        }
        defer { free(resolved) }
        let path = String(cString: resolved).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let profile = "(version 1)(allow default)(deny file-write*)(allow file-write* (subpath \"\(path)\"))"
        _ = try run("/usr/bin/sandbox-exec", ["-p", profile, "/usr/bin/ditto", "-x", "-k", archive.path, directory.path])
    }
}
