import AppKit
import SwiftUI

private final class MockGitHub: URLProtocol {
    static var status = 200
    static var body = Data()
    static var headers: [String: String] = [:]
    static var requests = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests += 1
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: Self.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct UpdateTests {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        switch args[1] {
        case "archive": try UpdateFiles.validateArchive(URL(fileURLWithPath: args[2]))
        case "extract": try UpdateFiles.extractArchive(URL(fileURLWithPath: args[2]), into: URL(fileURLWithPath: args[3]))
        case "app": try UpdateFiles.validateApp(URL(fileURLWithPath: args[2]), version: args[3], certificateHash: args[4])
        case "public-download":
            let updater = AppUpdater(appURL: URL(fileURLWithPath: args[2]), version: "2.3")
            await updater.check()
            precondition(updater.phase == .available, updater.message)
            let result = try await updater.prepareUpdate(updater.release!)
            defer { try? FileManager.default.removeItem(at: result.work) }
            print("Public release download, checksum, extraction and pinned signature passed")
        case "snapshot":
            snapshot(args[2])
        default:
            precondition(AppVersion("v2.4") == AppVersion("2.4.0"))
            precondition(AppVersion("2.4.1")! > AppVersion("2.4")!)
            precondition(AppVersion("2.10")! > AppVersion("2.9.9")!)
            for invalid in ["", "v", "2..4", "2.4-beta", "2.4.0.0.1", "2.4 ", "2.-1"] { precondition(AppVersion(invalid) == nil) }
            let suite = "GlimmerCue-tests-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let pairing = directory.appendingPathComponent("pairing.json")
            precondition(FirstRun.needsSetup(defaults: defaults, pairingURL: pairing))
            try Data("{}".utf8).write(to: pairing)
            precondition(!FirstRun.needsSetup(defaults: defaults, pairingURL: pairing))
            try FileManager.default.removeItem(at: pairing)
            precondition(!FirstRun.needsSetup(defaults: defaults, pairingURL: pairing))

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockGitHub.self]
            let updater = AppUpdater(appURL: directory, version: "2.3", configuration: configuration)
            let release: [String: Any] = ["tag_name": "v2.4", "body": "Update", "html_url": "https://github.com/tofu1201/GlimmerCue/releases/tag/v2.4", "draft": false, "prerelease": false,
                "assets": [["name": "GlimmerCue-macOS-universal.zip", "size": 100, "browser_download_url": "https://github.com/tofu1201/GlimmerCue/releases/download/v2.4/GlimmerCue-macOS-universal.zip"]]]
            MockGitHub.body = try JSONSerialization.data(withJSONObject: release)
            await updater.check()
            precondition(updater.phase == .available, updater.message)
            let current = AppUpdater(appURL: directory, version: "2.4", configuration: configuration)
            await current.check()
            precondition(current.phase == .current)
            var bad = release
            bad["prerelease"] = true
            MockGitHub.body = try JSONSerialization.data(withJSONObject: bad)
            await updater.check()
            precondition(updater.phase == .failed)
            bad = release
            bad["assets"] = [["name": "GlimmerCue-macOS-universal.zip", "size": 100, "browser_download_url": "https://example.com/update.zip"]]
            MockGitHub.body = try JSONSerialization.data(withJSONObject: bad)
            await updater.check()
            precondition(updater.phase == .failed)
            MockGitHub.status = 404
            await updater.check()
            precondition(updater.phase == .current)
            MockGitHub.status = 429
            MockGitHub.headers = ["Retry-After": "60"]
            await updater.check()
            precondition(updater.phase == .failed)
            let count = MockGitHub.requests
            await updater.check()
            precondition(MockGitHub.requests == count)
            print("Version, first launch/migration, GitHub version/URL validation and rate limit tests passed")
        }
    }

    @MainActor static func snapshot(_ output: String) -> Never {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)
        let session = PadSession(pet: DesktopPet(), awake: AwakeSession())
        let view = NSHostingView(rootView: PermissionsPane(session: session, finish: {}).padding(22).background(Color(nsColor: .windowBackgroundColor)))
        view.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.setContentSize(NSSize(width: 760, height: 560))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            do {
                _ = try UpdateFiles.run("/usr/sbin/screencapture", ["-x", "-l", String(window.windowNumber), output])
            } catch {
                print("Window capture unavailable; rendering the permission view directly")
                view.layoutSubtreeIfNeeded()
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
            }
            window.orderOut(nil)
            exit(0)
        }
        NSApp.run()
        exit(1)
    }
}
