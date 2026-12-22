import AppKit
import Foundation

@main struct PairingTests {
    @MainActor static func main() async throws {
        let start = Date(timeIntervalSince1970: 1_000)
        var code = PairingPasscode(value: "012345", now: start)
        precondition(code.formatted == "012 345")
        precondition(code.attempt("012345", now: start) == .accepted)
        precondition(code.attempt("012345", now: start.addingTimeInterval(299)) == .accepted)
        precondition(code.attempt("012345", now: start.addingTimeInterval(300)) == .unavailable)
        precondition(code.attempt("012345", now: start.addingTimeInterval(-1)) == .unavailable)
        for remaining in [4, 3, 2, 1] { precondition(code.attempt("999999", now: start) == .wrong(remaining: remaining)) }
        precondition(code.attempt("999999", now: start) == .unavailable)
        precondition(code.attempt("012345", now: start) == .unavailable)
        for _ in 0..<200 {
            let value = PairingPasscode().value
            precondition(value.utf8.count == 6 && value.utf8.allSatisfy { (48...57).contains($0) })
        }

        precondition(SharedText.decode("%E4%BD%A0%E5%A5%BD%0A2") == "你好\n2")
        for bad in [nil, "", "%20%0A", "%E4%BD", "a%00b", String(repeating: "a", count: 12_001)] { precondition(SharedText.decode(bad) == nil) }
        precondition(SharedText.webLink(" https://example.com/a?b=1 \n")?.host == "example.com")
        for bad in ["file:///etc/hosts", "javascript:alert(1)", "https://", "example.com", "https://a.com https://b.com"] {
            precondition(SharedText.webLink(bad) == nil, bad)
        }
        // A private pasteboard keeps the real clipboard untouched.
        let board = NSPasteboard.withUniqueName()
        precondition(SharedText.copy("測試", to: board) && board.string(forType: .string) == "測試")
        board.releaseGlobally()

        let shortcut = UUID().uuidString
        let parsed = ShortcutTool.parse("回家 (晚上) (\(shortcut))\nBroken line\nNo id (abc)\n\n")
        precondition(parsed == [.init(id: shortcut, name: "回家 (晚上)")])
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("GlimmerCue-shortcut-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: script) }
        try Data("#!/bin/sh\n[ \"$1\" = list ] && echo \"測試 (\(shortcut))\" && exit 0\n[ \"$1 $2\" = \"run \(shortcut)\" ] && exit 0\n[ \"$2\" = 00000000-0000-0000-0000-000000000000 ] && sleep 2\nexit 1\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let tool = ShortcutTool(executable: script, patience: 0.5)
        let listed = await tool.list(), ran = await tool.run(shortcut), failed = await tool.run(UUID().uuidString)
        let slow = await tool.run("00000000-0000-0000-0000-000000000000"), invalid = await tool.run("--help")
        precondition(listed == [.init(id: shortcut, name: "測試")] && ran && !failed && slow && !invalid)

        // Pair over HTTP with the real server, bound to loopback and temporary storage.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GlimmerCue-pairing-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let loopback = PadAddress(name: "lo0", ip: "127.0.0.1", mask: inet_addr("255.0.0.0"))
        let port = UInt16.random(in: 50_000...60_000)
        let seed = try PadPairing(link: loopback, networkID: "test", port: port)
        try PadPairingStore(at: directory).save(seed)
        let server = PadServer(pairingDirectory: directory, availableLinks: { [loopback] }, networkID: { _ in "test" })
        server.handle = { path, _ in .json(["path": path]) }
        server.start(on: loopback)
        for _ in 0..<100 where server.url == nil { try await Task.sleep(for: .milliseconds(50)) }
        precondition(server.url != nil, server.message)
        let origin = "http://127.0.0.1:\(port)"
        precondition(server.numericAddress == origin)

        if CommandLine.arguments.contains("--serve") {
            server.offerPasscode()
            print("\(origin) \(server.passcode!.value)")
            fflush(stdout)
            try await Task.sleep(for: .seconds(15))
            server.shutdown()
            return
        }

        func send(_ method: String, _ path: String, _ fields: [String: String]) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: origin + path)!)
            request.httpMethod = method
            for (name, value) in fields { request.setValue(value, forHTTPHeaderField: name) }
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            return ((response as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        }
        func pair(_ guess: String, from source: String? = nil) async throws -> (Int, [String: Any]) {
            try await send("POST", "/pair", ["Origin": source ?? origin, "X-Pair-Code": guess])
        }
        var reply = try await pair("000000")
        precondition(reply.0 == 409 && reply.1["code"] as? String == "noCode")
        server.offerPasscode()
        let value = server.passcode!.value
        let wrong = value == "000000" ? "000001" : "000000"
        reply = try await pair(value, from: "http://example.com")
        precondition(reply.0 == 403 && reply.1["key"] == nil)
        reply = try await send("POST", "/pair", ["X-Pair-Code": value])
        precondition(reply.0 == 403 && reply.1["key"] == nil)
        reply = try await send("GET", "/pair", ["Origin": origin, "X-Pair-Code": value])
        precondition(reply.0 == 401)
        reply = try await pair("12ab")
        precondition(reply.0 == 400)
        reply = try await pair(wrong)
        precondition(reply.0 == 403 && reply.1["remaining"] as? Int == 4)
        reply = try await pair(value)
        precondition(reply.0 == 200)
        let first = reply.1["key"] as! String, link = seed.key
        precondition(first != link && server.devices.map(\.name) == ["裝置"])
        func state(_ key: String) async throws -> Int { try await send("GET", "/state", ["Authorization": "Bearer " + key]).0 }
        func register(_ link: String, _ extra: [String: String] = [:]) async throws -> (Int, [String: Any]) {
            try await send("POST", "/pair", ["Origin": origin, "X-Pair-Link": link].merging(extra) { $1 })
        }
        var status = try await state(first)
        precondition(status == 200 && server.isActive(server.devices[0]))
        status = try await state(link) // A page that has not been reloaded since the update.
        precondition(status == 200)
        status = try await state(PadDevice.hash(first)) // The stored hash is not a usable key.
        precondition(status == 401)
        reply = try await register(String(repeating: "0", count: 64))
        precondition(reply.0 == 401 && server.devices.count == 1)
        reply = try await register(link, ["X-Device-Kind": "iphone", "X-Device-Home": "1"])
        let second = reply.1["key"] as! String
        precondition(reply.0 == 200 && server.devices.last!.name == "iPhone（主畫面）")
        reply = try await register(link, ["Authorization": "Bearer " + second])
        precondition(reply.1["key"] as? String == second && server.devices.count == 2)
        precondition(server.renameDevice(server.devices[1].id, to: " 我的\niPhone ") && server.devices[1].name == "我的iPhone")
        precondition(!server.renameDevice(server.devices[1].id, to: " "))
        let removed = server.devices[0].id
        precondition(server.removeDevice(removed) && !server.removeDevice(removed))
        status = try await state(first)
        precondition(status == 401)
        status = try await state(second)
        precondition(status == 200)
        reply = try await register(link)
        precondition(reply.0 == 401 && server.url!.fragment != link && server.url!.fragment!.count == 64)
        reply = try await register(server.url!.fragment!, ["X-Device-Kind": "<script>"])
        precondition(reply.0 == 200 && server.devices.last!.name == "裝置")
        // Devices survive a relaunch, and only hashes reach the disk.
        server.shutdown()
        let saved = try String(contentsOf: directory.appendingPathComponent("pairing.json"), encoding: .utf8)
        precondition(!saved.contains(second) && saved.contains(PadDevice.hash(second)))
        precondition(server.restore())
        for _ in 0..<100 where server.url == nil { try await Task.sleep(for: .milliseconds(50)) }
        status = try await state(second)
        precondition(status == 200)
        while server.devices.count < PadDevice.limit {
            reply = try await register(server.url!.fragment!)
            precondition(reply.0 == 200)
        }
        reply = try await register(server.url!.fragment!)
        precondition(reply.0 == 409 && reply.1["code"] as? String == "tooManyDevices")
        for device in server.devices { server.renameDevice(device.id, to: String(repeating: "裝", count: 60)) }
        let size = try Data(contentsOf: directory.appendingPathComponent("pairing.json")).count
        precondition(size <= 8192, "\(size)")

        server.offerPasscode()
        let next = server.passcode!.value == "000000" ? "000001" : "000000"
        for _ in 0..<5 { reply = try await pair(next) }
        precondition(reply.0 == 409 && server.passcode == nil)
        reply = try await pair(value)
        precondition(reply.0 == 409)
        server.offerPasscode()
        server.stop()
        precondition(server.passcode == nil && !server.running)
        print("Passcode limits, HTTP pairing, device keys and removal, shortcuts and shared text tests passed")
    }
}
