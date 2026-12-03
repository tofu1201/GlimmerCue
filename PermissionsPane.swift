import AppKit
import SwiftUI
import ApplicationServices
import Carbon

enum FirstRun {
    static let completedKey = "PermissionSetupCompleted"

    static func needsSetup(defaults: UserDefaults = .standard, pairingURL: URL = PadPairingStore.defaultDirectory.appendingPathComponent("pairing.json")) -> Bool {
        if defaults.bool(forKey: completedKey) { return false }
        if FileManager.default.fileExists(atPath: pairingURL.path) {
            defaults.set(true, forKey: completedKey)
            return false
        }
        return true
    }

    static func complete() { UserDefaults.standard.set(true, forKey: completedKey) }
}

struct PermissionsPane: View {
    let session: PadSession
    @ObservedObject var server: PadServer
    let finish: () -> Void
    @State private var accessibility = false
    @State private var screenCapture = false
    @State private var automation: [MusicPlayer: OSStatus] = [:]
    @State private var busy: MusicPlayer?
    @State private var message = ""

    init(session: PadSession, finish: @escaping () -> Void) {
        self.session = session
        self.server = session.server
        self.finish = finish
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("歡迎使用微光台", systemImage: "hand.wave").font(.title2.bold())
            Text("按下需要的功能，依 macOS 提示允許 GlimmerCue。稍後也能從選單列回到這裡設定。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 1) {
                permissionRow("輔助使用", detail: "操作 Discord、OBS 與桌寵鍵盤互動", symbol: "hand.point.up.left", status: accessibility ? "已允許" : "尚未允許", ready: accessibility, action: accessibility ? "查看設定" : "允許") {
                    if !accessibility { session.mic.requestAccess() }
                    openSettings("Accessibility")
                }
                ForEach(MusicPlayer.allCases) { player in
                    let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: player.bundleID) != nil
                    let granted = automation[player] == noErr
                    let denied = automation[player] == OSStatus(errAEEventNotPermitted)
                    let needsConsent = automation[player] == OSStatus(errAEEventWouldRequireUserConsent) || denied
                    permissionRow(player.name, detail: "讀取播放進度、控制音樂並同步歌詞", symbol: player == .spotify ? "waveform" : "music.note", status: !installed ? "未安裝" : granted ? "已允許" : needsConsent ? "尚未允許" : "尚未連接", ready: granted, action: granted || denied ? "查看設定" : "連接", disabled: !installed || busy != nil) {
                        if granted || denied { openSettings("Automation") }
                        else { Task { await connect(player) } }
                    }
                }
                permissionRow("螢幕與系統音訊錄製", detail: "選用：分享 Lyricify 視窗；文字歌詞不需要", symbol: "rectangle.dashed.badge.record", status: screenCapture ? "已允許" : "選用", ready: screenCapture, action: screenCapture ? "查看設定" : "允許") {
                    if screenCapture { openSettings("ScreenCapture") }
                    else {
                        screenCapture = CGRequestScreenCaptureAccess()
                        if !screenCapture { openSettings("ScreenCapture") }
                    }
                }
                permissionRow("iPad 區域網路連線", detail: "讓同一個 Wi-Fi 的 iPad 連接控制板", symbol: "ipad.and.iphone", status: server.running ? "已啟用" : "尚未啟用", ready: server.running, action: server.running ? "已啟用" : "啟用連線", disabled: server.running) {
                    if let link = PadAddress.localLinks().first {
                        session.start(on: link)
                        message = server.running ? "控制板已啟用。若 macOS 詢問區域網路權限，請選擇允許；接著可用 iPad 掃描配對碼。" : server.message
                    } else { message = "請先讓 Mac 連上 Wi-Fi 或有線區域網路，再啟用 iPad 連線。" }
                }
            }
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 0)
            HStack {
                Text("可先略過未使用的功能。所有授權都由 macOS 管理。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("開始使用") { FirstRun.complete(); finish() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }

    private func permissionRow(_ title: String, detail: String, symbol: String, status: String, ready: Bool, action: String, disabled: Bool = false, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(Color.accentColor).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Text(status).font(.caption).foregroundStyle(ready ? Color.green : .secondary)
            Button(action, action: perform).frame(width: 80).disabled(disabled)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .accessibilityElement(children: .contain)
    }

    private func refresh() async {
        accessibility = AXIsProcessTrusted()
        screenCapture = CGPreflightScreenCaptureAccess()
        for player in MusicPlayer.allCases {
            automation[player] = await session.deck.permissionStatus(for: player)
        }
    }

    private func connect(_ player: MusicPlayer) async {
        guard busy == nil, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: player.bundleID) else { return }
        busy = player
        defer { busy = nil }
        do {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            await session.deck.authorize(player)
            await refresh()
            message = automation[player] == noErr ? "已連接 \(player.name)。" : "請在「系統設定 → 隱私權與安全性 → 自動化」允許 GlimmerCue 控制 \(player.name)。"
        } catch { message = "無法開啟 \(player.name)：\(error.localizedDescription)" }
    }

    private func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }
}
