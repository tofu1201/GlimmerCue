import AppKit
import SwiftUI
import CryptoKit

struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let size: Int
        let browser_download_url: URL
        let digest: String?
    }
    let tag_name: String
    let body: String?
    let html_url: URL
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
    var archive: Asset? { assets.first { $0.name == "GlimmerCue-macOS-universal.zip" } }
}

private final class UpdateNetworkDelegate: NSObject, URLSessionDownloadDelegate {
    let progress: @Sendable (Double) -> Void
    init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let hosts = ["api.github.com", "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        completionHandler(request.url?.scheme == "https" && hosts.contains(request.url?.host ?? "") ? request : nil)
    }
}

@MainActor
final class AppUpdater: ObservableObject {
    enum Phase { case idle, checking, current, available, downloading, installing, failed }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var release: GitHubRelease?
    @Published private(set) var message = "檢查 GitHub 上的最新正式版本。"
    @Published private(set) var progress = 0.0
    let installedVersion: String
    let appURL: URL
    private var retryAt = Date.distantPast
    private let session: URLSession
    static let releasesURL = URL(string: "https://github.com/tofu1201/GlimmerCue/releases/latest")!
    var isBusy: Bool { [.checking, .downloading, .installing].contains(phase) }

    init(appURL: URL = Bundle.main.bundleURL, version: String? = nil, configuration: URLSessionConfiguration = .ephemeral) {
        self.appURL = appURL
        installedVersion = version ?? Bundle(url: appURL)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 300
        session = URLSession(configuration: configuration)
        if appURL == Bundle.main.bundleURL, let data = try? Data(contentsOf: UpdateFiles.resultURL),
           let result = try? JSONDecoder().decode(UpdateResult.self, from: data) {
            phase = result.success ? .current : .failed
            message = result.message
            try? FileManager.default.removeItem(at: UpdateFiles.resultURL)
        }
    }

    func check() async {
        guard !isBusy else { return }
        guard Date() >= retryAt else {
            message = "GitHub 暫時限制查詢，請在 \(retryAt.formatted(date: .omitted, time: .shortened)) 後再試。"
            phase = .failed
            return
        }
        phase = .checking
        message = "正在檢查 GitHub…"
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/tofu1201/GlimmerCue/releases/latest")!)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("GlimmerCue/\(installedVersion)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw UpdateFailure(message: "GitHub 回應無法辨識。") }
            if http.statusCode == 404 { phase = .current; message = "目前尚無較新的正式發行版本。"; return }
            if http.statusCode == 429 || (http.statusCode == 403 && http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
                let delay = TextLyrics.retryDelay(http.value(forHTTPHeaderField: "Retry-After"))
                retryAt = max(Date().addingTimeInterval(delay), Double(http.value(forHTTPHeaderField: "X-RateLimit-Reset") ?? "").map(Date.init(timeIntervalSince1970:)) ?? .distantPast)
                throw UpdateFailure(message: "GitHub 暫時限制查詢，請稍後再試。")
            }
            guard http.statusCode == 200, data.count < 2 * 1024 * 1024 else { throw UpdateFailure(message: "暫時無法取得 GitHub 發行資料。") }
            let latest = try JSONDecoder().decode(GitHubRelease.self, from: data)
            guard !latest.draft, !latest.prerelease, let version = AppVersion(latest.tag_name), let current = AppVersion(installedVersion) else {
                throw UpdateFailure(message: "無法辨識正式發行版本。")
            }
            release = latest
            if version <= current { phase = .current; message = "目前已是最新版本 \(installedVersion)。"; return }
            guard let archive = latest.archive, archive.size > 0, validAsset(archive, release: latest) else {
                throw UpdateFailure(message: "新版尚未提供可直接安裝的 Mac 更新檔，請查看發行頁。")
            }
            phase = .available
            message = "有新版本 \(latest.tag_name)，更新後會重新開啟 GlimmerCue。"
        } catch { phase = .failed; message = error.localizedDescription }
    }

    private func validAsset(_ asset: GitHubRelease.Asset, release: GitHubRelease) -> Bool {
        let url = asset.browser_download_url
        return url.scheme == "https" && url.host == "github.com" && url.user == nil && url.password == nil &&
            url.path == "/tofu1201/GlimmerCue/releases/download/\(release.tag_name)/\(asset.name)"
    }

    func prepareUpdate(_ release: GitHubRelease) async throws -> (app: URL, work: URL, hash: String) {
        guard let asset = release.archive, validAsset(asset, release: release),
              let certificate = Bundle(url: appURL)?.url(forResource: "UpdateSigning", withExtension: "cer") else {
            throw UpdateFailure(message: "缺少發行憑證或更新檔案。")
        }
        let pin = SHA256.hash(data: try Data(contentsOf: certificate)).map { String(format: "%02x", $0) }.joined()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("GlimmerCue-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let observer = UpdateNetworkDelegate { [weak self] value in Task { @MainActor in self?.progress = value } }
            let (download, response) = try await session.download(for: URLRequest(url: asset.browser_download_url), delegate: observer)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateFailure(message: "更新檔下載失敗。") }
            let archive = work.appendingPathComponent("Update.zip")
            try FileManager.default.moveItem(at: download, to: archive)
            let actualSize = try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber
            guard actualSize?.intValue == asset.size else { throw UpdateFailure(message: "更新檔大小不符，請重新下載。") }
            var expectedHash = asset.digest?.hasPrefix("sha256:") == true ? String(asset.digest!.dropFirst(7)) : nil
            if expectedHash == nil, let checksum = release.assets.first(where: { $0.name == "SHA256SUMS.txt" }), validAsset(checksum, release: release) {
                let (data, response) = try await session.data(for: URLRequest(url: checksum.browser_download_url), delegate: observer)
                guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 16384,
                      let text = String(data: data, encoding: .utf8) else { throw UpdateFailure(message: "無法取得更新檔校驗資料。") }
                expectedHash = text.split(separator: "\n").compactMap { row -> String? in
                    let fields = row.split(whereSeparator: \.isWhitespace)
                    return fields.count == 2 && fields[1] == asset.name ? String(fields[0]) : nil
                }.first
            }
            guard let expectedHash, expectedHash.count == 64 else { throw UpdateFailure(message: "新版缺少完整校驗資料，請改由發行頁下載。") }
            let candidate = try await Task.detached(priority: .utility) {
                guard try UpdateFiles.sha256(archive) == expectedHash.lowercased() else { throw UpdateFailure(message: "更新檔校驗失敗，請重新下載。") }
                try UpdateFiles.validateArchive(archive)
                let unpacked = work.appendingPathComponent("unpacked")
                try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
                let escaped = unpacked.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                let profile = "(version 1)(allow default)(deny file-write*)(allow file-write* (subpath \"\(escaped)\"))"
                _ = try UpdateFiles.run("/usr/bin/sandbox-exec", ["-p", profile, "/usr/bin/ditto", "-x", "-k", archive.path, unpacked.path])
                let app = unpacked.appendingPathComponent("GlimmerCue.app")
                try UpdateFiles.validateApp(app, version: release.tag_name, certificateHash: pin)
                return app
            }.value
            return (candidate, work, pin)
        } catch { try? FileManager.default.removeItem(at: work); throw error }
    }

    func install() async {
        guard phase == .available, let release else { return }
        phase = .downloading; progress = 0; message = "正在下載 \(release.tag_name)…"
        var work: URL?
        do {
            let prepared = try await prepareUpdate(release)
            work = prepared.work
            phase = .installing; message = "即將關閉並更新 GlimmerCue…"
            let parent = appURL.deletingLastPathComponent()
            let owner = (try? FileManager.default.attributesOfItem(atPath: appURL.path)[.ownerAccountID] as? NSNumber)?.uint32Value
            let target: URL
            if appURL.lastPathComponent == "GlimmerCue.app", owner == getuid(), FileManager.default.isWritableFile(atPath: parent.path) {
                target = appURL
            } else {
                target = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/GlimmerCue.app")
            }
            let job = UpdateJob(source: prepared.app.path, target: target.path,
                                previousExecutable: Bundle(url: appURL)!.executableURL!.resolvingSymlinksInPath().path,
                                previousPID: ProcessInfo.processInfo.processIdentifier, version: release.tag_name,
                                certificateHash: prepared.hash, resultFile: UpdateFiles.resultURL.path)
            let jobURL = prepared.work.appendingPathComponent("Install.json")
            try JSONEncoder().encode(job).write(to: jobURL, options: .atomic)
            let helper = prepared.work.appendingPathComponent("GlimmerCueUpdater")
            try FileManager.default.copyItem(at: appURL.appendingPathComponent("Contents/MacOS/GlimmerCueUpdater"), to: helper)
            let installer = Process(); installer.executableURL = helper; installer.arguments = [jobURL.path]
            installer.standardOutput = FileHandle.nullDevice; installer.standardError = FileHandle.nullDevice
            try installer.run()
            NSApp.terminate(nil)
        } catch {
            if let work { try? FileManager.default.removeItem(at: work) }
            phase = .failed; message = error.localizedDescription
        }
    }
}

struct UpdatePane: View {
    @ObservedObject var updater: AppUpdater
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label("軟體更新", systemImage: "arrow.triangle.2.circlepath").font(.title2.bold())
            Text("GlimmerCue \(updater.installedVersion)").foregroundStyle(.secondary)
            Text(updater.message).fixedSize(horizontal: false, vertical: true)
            if updater.phase == .downloading { ProgressView(value: updater.progress) }
            else if updater.isBusy { ProgressView().controlSize(.small) }
            HStack {
                Button("檢查更新") { Task { await updater.check() } }.disabled(updater.isBusy)
                if updater.phase == .available {
                    Button("下載並更新") { Task { await updater.install() } }.buttonStyle(.borderedProminent)
                }
                Link("GitHub 發行頁", destination: AppUpdater.releasesURL)
            }
            if let notes = updater.release?.body, !notes.isEmpty {
                ScrollView { Text(notes).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { if updater.phase == .idle { await updater.check() } }
    }
}
