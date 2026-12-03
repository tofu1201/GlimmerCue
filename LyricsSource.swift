import AppKit
import Combine
import CoreGraphics
import CoreImage
import CoreMedia
import ImageIO
import ScreenCaptureKit


@MainActor
final class LyricsSource: ObservableObject {
    @Published private(set) var notice = "請在 Lyricify 開啟想顯示的歌詞。"
    @Published private(set) var jpeg: Data?
    @Published private(set) var isCapturing = false

    private(set) var latestJPEG: Data?
    var onFrame: ((Data?) -> Void)?

    private var session = UUID()
    private var capture: SCStream?
    private var output: LyricsFrameOutput?
    private var encoderTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var previewNeedsUpdate = false
    private var liveAudience = false
    private static let lyricifyID = "com.wxriw.LyricifyMobile"

    func start() async {
        guard !isCapturing else { return }
        jpeg = nil
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: Self.lyricifyID).isEmpty else {
            notice = "請先開啟 Lyricify 並顯示歌詞，再開始分享。"
            return
        }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            notice = "請在「系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製」允許 GlimmerCue，再重試。若 macOS 要求重新開啟 App，請依提示操作。"
            return
        }
        let id = UUID()
        session = id
        isCapturing = true
        notice = "正在尋找 Lyricify 歌詞視窗…"
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard session == id else { return }
            let windows = content.windows.filter { window in
                window.owningApplication?.bundleIdentifier == Self.lyricifyID &&
                window.isOnScreen && window.windowLayer == 0 &&
                window.frame.width >= 120 && window.frame.height >= 80 &&
                Self.windowPriority(window.title) > 0
            }
            let best = windows.map { Self.windowPriority($0.title) }.max()
            let candidates = windows.filter { Self.windowPriority($0.title) == best }
            guard candidates.count == 1, let window = candidates.first, let owner = window.owningApplication else {
                finish(candidates.isEmpty
                    ? "找不到可見的 Lyricify 歌詞視窗。請切到歌詞頁並展開視窗後再試。"
                    : "找到多個 Lyricify 視窗。請收合其他視窗，只保留想分享的歌詞視窗。")
                return
            }
            let windowID = window.windowID
            let pid = owner.processID
            guard let bounds = Self.visibleBounds(windowID, pid: pid) else { throw CancellationError() }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let initiallyLive = liveAudience
            let config = Self.configuration(for: bounds, live: initiallyLive)
            let output = LyricsFrameOutput(windowID: windowID, pid: pid) { [weak self] in
                Task { @MainActor in self?.unavailable(id) }
            }
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            self.output = output
            capture = stream
            let frames = output.frames
            encoderTask = Task.detached(priority: .userInitiated) { [weak self] in
                let encoder = LyricsJPEGEncoder()
                for await pixels in frames {
                    if Task.isCancelled { return }
                    guard let data = autoreleasepool(invoking: { encoder.encode(pixels) }) else {
                        await self?.unavailable(id)
                        return
                    }
                    await self?.publish(data, windowID: windowID, pid: pid, session: id)
                }
            }
            try await stream.startCapture()
            guard session == id else { try? await stream.stopCapture(); return }
            watchTask = Task { [weak self] in
                var dimensions = CGSize(width: config.width, height: config.height)
                var appliedLive = initiallyLive
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .milliseconds(450))
                        guard let self, session == id else { return }
                        guard CGPreflightScreenCaptureAccess(),
                              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == Self.lyricifyID,
                              let bounds = Self.visibleBounds(windowID, pid: pid) else {
                            unavailable(id)
                            return
                        }
                        if previewNeedsUpdate {
                            jpeg = latestJPEG
                            previewNeedsUpdate = false
                        }
                        let size = Self.dimensions(for: bounds)
                        let requestedLive = liveAudience
                        if size != dimensions || requestedLive != appliedLive {
                            try await stream.updateConfiguration(Self.configuration(for: bounds, live: requestedLive))
                            dimensions = size
                            appliedLive = requestedLive
                        }
                    } catch {
                        self?.unavailable(id)
                        return
                    }
                }
            }
            // Existing callers can display the first preview as soon as setup returns.
            for _ in 0..<20 {
                if latestJPEG != nil || session != id || Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(75))
            }
            if session == id && latestJPEG == nil { notice = "正在等待 Lyricify 歌詞畫面…" }
        } catch {
            guard session == id else { return }
            finish("無法取得 Lyricify 畫面。請確認歌詞視窗已展開，並檢查螢幕錄製權限。")
        }
    }

    func setLiveAudience(_ active: Bool) {
        liveAudience = active
    }

    func stop() {
        finish("已停止分享歌詞視窗。")
    }

    private func finish(_ message: String) {
        session = UUID()
        watchTask?.cancel()
        watchTask = nil
        encoderTask?.cancel()
        encoderTask = nil
        output?.close()
        output = nil
        if let stream = capture { Task { try? await stream.stopCapture() } }
        capture = nil
        previewNeedsUpdate = false
        latestJPEG = nil
        jpeg = nil
        onFrame?(nil)
        isCapturing = false
        notice = message
    }

    // Some Lyricify versions title their main lyrics window with the product name.
    // Prefer a dedicated lyrics window if both exist.
    nonisolated private static func windowPriority(_ title: String?) -> Int {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !title.isEmpty else { return 0 }
        let privateViews = ["login", "log in", "sign in", "signin", "settings", "preferences",
                            "account", "oauth", "authorize", "授權", "授权", "登入", "登录", "设置", "設定", "帳號", "账号"]
        if privateViews.contains(where: { title.contains($0) }) { return 0 }
        if title.contains("lyrics") || title.contains("歌詞") || title.contains("歌词") { return 2 }
        return ["lyricify", "lyricify mobile", "lyricify mobile for macos"].contains(title) ? 1 : 0
    }

    nonisolated fileprivate static func visibleBounds(_ id: CGWindowID, pid: pid_t) -> CGRect? {
        guard let description = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
              (description[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              (description[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              (description[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
              Self.windowPriority(description[kCGWindowName as String] as? String) > 0,
              let values = description[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: values as CFDictionary),
              bounds.width >= 120, bounds.height >= 80 else { return nil }
        return bounds
    }

    private func unavailable(_ id: UUID) {
        guard session == id else { return }
        finish("歌詞視窗已隱藏、關閉或無法讀取。展開 Lyricify 歌詞後可重新開始。")
    }

    private static func dimensions(for bounds: CGRect) -> CGSize {
        let scale = min(2, 1440 / bounds.width, 1080 / bounds.height)
        return CGSize(width: max(1, (bounds.width * scale).rounded()),
                      height: max(1, (bounds.height * scale).rounded()))
    }

    private static func configuration(for bounds: CGRect, live: Bool) -> SCStreamConfiguration {
        let dimensions = dimensions(for: bounds)
        let config = SCStreamConfiguration()
        config.width = Int(dimensions.width)
        config.height = Int(dimensions.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: live ? 24 : 2)
        config.queueDepth = 3
        config.preservesAspectRatio = true
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        return config
    }

    private func publish(_ data: Data, windowID: CGWindowID, pid: pid_t, session id: UUID) {
        guard session == id else { return }
        guard Self.visibleBounds(windowID, pid: pid) != nil else { unavailable(id); return }
        latestJPEG = data
        if jpeg == nil {
            jpeg = data
            notice = "正在分享 Lyricify 視窗"
        } else {
            previewNeedsUpdate = true
        }
        onFrame?(data)
    }

}

private final class LyricsFrameOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "local.tofu.MacHelper.lyrics.frames", qos: .userInitiated)
    let frames: AsyncStream<CVPixelBuffer>
    private let continuation: AsyncStream<CVPixelBuffer>.Continuation
    private let windowID: CGWindowID
    private let pid: pid_t
    private let unavailable: () -> Void

    init(windowID: CGWindowID, pid: pid_t, unavailable: @escaping () -> Void) {
        // Hold a single pending surface while the current one is being encoded.
        let channel = AsyncStream<CVPixelBuffer>.makeStream(bufferingPolicy: .bufferingNewest(1))
        frames = channel.stream
        continuation = channel.continuation
        self.windowID = windowID
        self.pid = pid
        self.unavailable = unavailable
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return }
        switch status {
        case .complete, .started:
            guard let pixels = sample.imageBuffer else { return }
            guard LyricsSource.visibleBounds(windowID, pid: pid) != nil else { unavailable(); return }
            continuation.yield(pixels)
        case .idle: break
        case .blank, .suspended, .stopped: unavailable()
        @unknown default: unavailable()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { unavailable() }
    func close() { continuation.finish() }
}

private final class LyricsJPEGEncoder {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let color = CGColorSpace(name: CGColorSpace.sRGB)!
    private let options: [CIImageRepresentationOption: Any] = [
        CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.82
    ]

    func encode(_ pixels: CVPixelBuffer) -> Data? {
        context.jpegRepresentation(of: CIImage(cvPixelBuffer: pixels), colorSpace: color, options: options)
    }
}
