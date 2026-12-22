import AppKit
import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import ApplicationServices
import OSLog
import ServiceManagement

@MainActor
final class PadSession: ObservableObject {
    let server = PadServer()
    let source = LyricsSource()
    let mic = DiscordMic()
    let obs = OBSControls()
    let pet: DesktopPet
    let awake: AwakeSession
    let deck = DesktopDeck()
    let favorites = LaunchFavorites()
    let textLyrics = TextLyrics()
    @Published private(set) var shareVideo = false
    @Published private(set) var loginStatus: SMAppService.Status = .notRegistered
    private(set) var didRequestSetup = false
    private let loginRequested = "PadLoginItemRequested"
    private let managesLogin = "PadOwnsLoginItem"
    private let loginCheck = "PadLoginItemRegistrationChecked"
    @Published private(set) var loginFailure = ""
    private let log = Logger(subsystem: "local.tofu.MacHelper", category: "ControlPanel")

    private func checkCapabilities() async {
        var detail = "idle"
        for _ in 0..<14 {
            let state = mic.read()
            detail = mic.diagnostic
            if state == "live" || state == "muted" || state == "permission" || state == "offline" { break }
            try? await Task.sleep(for: .milliseconds(350))
        }
        log.notice("Panel readiness: capture=\(self.source.jpeg != nil, privacy: .public), Discord control=\(detail, privacy: .public)")
    }

    func beginSetup(on link: PadAddress) async {
        guard !didRequestSetup else { return }
        didRequestSetup = true
        start(on: link)
        await checkCapabilities()
    }

    func restore() -> Bool {
        guard server.restore() else { return false }
        didRequestSetup = true
        deck.begin()
        prepareLoginItem()
        return true
    }

    func start(on link: PadAddress) {
        deck.begin()
        server.start(on: link)
        if server.running { prepareLoginItem() }
    }

    func refreshLoginStatus() {
        loginStatus = SMAppService.mainApp.status
        let name: String
        switch loginStatus {
        case .enabled: name = "enabled"
        case .requiresApproval: name = "requiresApproval"
        case .notRegistered: name = "notRegistered"
        case .notFound: name = "notFound"
        @unknown default: name = "unknown"
        }
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "PadLoginItemStatus") != name {
            defaults.set(name, forKey: "PadLoginItemStatus")
            log.notice("Panel login item status: \(name, privacy: .public)")
        }
        if loginStatus == .enabled || loginStatus == .requiresApproval {
            defaults.removeObject(forKey: "PadLoginItemLastError")
        }
        loginFailure = defaults.string(forKey: "PadLoginItemLastError") ?? ""
    }

    private func prepareLoginItem() {
        refreshLoginStatus()
        let defaults = UserDefaults.standard
        // Older releases recorded an attempt even when no registration happened.
        // Probe once on migration, preserving a user-disabled or already-owned item.
        guard !defaults.bool(forKey: loginCheck) else { return }
        defaults.set(true, forKey: loginCheck)
        if (loginStatus == .notRegistered || loginStatus == .notFound),
           !defaults.bool(forKey: managesLogin) {
            enableLogin()
        } else {
            defaults.set(true, forKey: loginRequested)
        }
    }

    func enableLogin() {
        let item = SMAppService.mainApp
        if item.status == .notRegistered || item.status == .notFound {
            do {
                try item.register()
                UserDefaults.standard.set(true, forKey: managesLogin)
                UserDefaults.standard.removeObject(forKey: "PadLoginItemLastError")
            } catch {
                let problem = error as NSError
                if item.status == .requiresApproval { UserDefaults.standard.set(true, forKey: managesLogin) }
                let message = "\(problem.localizedDescription) (\(problem.domain) \(problem.code))"
                UserDefaults.standard.set(message, forKey: "PadLoginItemLastError")
                log.error("Login item registration failed: \(problem.domain, privacy: .public) \(problem.code, privacy: .public)")
            }
        }
        UserDefaults.standard.set(true, forKey: loginRequested)
        refreshLoginStatus()
    }

    private func removeLoginItem() {
        if UserDefaults.standard.bool(forKey: managesLogin) {
            do {
                if SMAppService.mainApp.status != .notRegistered { try SMAppService.mainApp.unregister() }
                UserDefaults.standard.removeObject(forKey: managesLogin)
            } catch {
                log.error("Could not remove the panel login item: \((error as NSError).code, privacy: .public)")
            }
        }
        UserDefaults.standard.removeObject(forKey: loginRequested)
        UserDefaults.standard.removeObject(forKey: loginCheck)
        UserDefaults.standard.removeObject(forKey: "PadLoginItemLastError")
        refreshLoginStatus()
    }

    init(pet: DesktopPet, awake: AwakeSession) {
        self.pet = pet
        self.awake = awake
        server.videoEnabled = { [weak self] in self?.shareVideo == true }
        source.onFrame = { [weak server] frame in server?.publishFrame(frame) }
        server.onStreamAudienceChanged = { [weak source, weak server] watching in
            source?.setLiveAudience(watching)
            if watching { server?.publishFrame(source?.latestJPEG) }
        }
        server.handle = { [weak self] path, expected in
            guard let self else { return PadResponse(409) }
            switch path {
            case "/state":
                let playback = await deck.playbackForViewer()
                var actions = ["downloads", "discord", "obs", "pet", "awake"]
                if pet.isEnabled { actions.append("pet-pat") }
                actions += ["send-text", "display-sleep", "audio"]
                if deck.canAdjustVolume { actions += ["volume-down", "volume-up"] }
                let muted = deck.outputMuted
                if muted != nil { actions.append("volume-mute") }
                var info: [String: Any] = ["mic": mic.read(), "lyrics": source.notice,
                                          "hasFrame": source.latestJPEG != nil,
                                          "playback": playback, "deckActions": actions, "petEnabled": pet.isEnabled,
                                          "lyricMode": shareVideo ? "video" : "text"]
                info["micReason"] = mic.diagnostic
                if let muted { info["volumeMuted"] = muted }
                let obsRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio").isEmpty
                info["obsRunning"] = obsRunning
                info["favoritesRevision"] = favorites.revision
                info["musicPlayer"] = deck.selectedPlayer.rawValue
                info["musicPlayerName"] = deck.selectedPlayer.name
                info["musicPreference"] = deck.playerPreference.rawValue
                if expected == "awake" { info["awake"] = awake.snapshot() }
                if obsRunning && (expected == "workspace" || expected == "auto") {
                    info["discordDeafen"] = mic.readHeadphones()
                }
                if !shareVideo {
                    let wantsLyrics = expected == "lyrics" || (expected != "deck" && expected != "awake" && !["stopped", "paused"].contains(playback))
                    if wantsLyrics {
                        let clock = await deck.clockForViewer()
                        textLyrics.update(clock, fetch: true)
                        if let clock { info["lyricClock"] = clock }
                    }
                    info["lyricTextState"] = wantsLyrics ? textLyrics.state : "waiting"
                    if wantsLyrics, let revision = textLyrics.contentRevision { info["lyricRevision"] = revision }
                    info["musicPermissionNeeded"] = deck.needsPlayerPermission
                    info["musicClockUnavailable"] = deck.clockUnavailable
                    info["spotifyPermissionNeeded"] = deck.selectedPlayer == .spotify && deck.needsPlayerPermission
                }
                guard let data = try? JSONSerialization.data(withJSONObject: info) else { return PadResponse(409) }
                return PadResponse(200, "application/json", data)
            case "/playback":
                return .json(["playback": await deck.playbackForViewer()])
            case "/controls/favorites":
                return .json(["items": favorites.snapshot(), "groups": favorites.groupSnapshot()])
            case "/controls/shortcut-icons":
                return .json(["icons": favorites.shortcutIcons()])
            case "/action/open-group":
                guard let expected, expected.utf8.count == 36, let id = UUID(uuidString: expected) else { return PadResponse(400) }
                let result = await favorites.openGroup(id)
                return .json(result.data, status: result.status)
            case "/action/open-favorite":
                guard let expected, expected.utf8.count == 36, let id = UUID(uuidString: expected) else { return PadResponse(400) }
                return await favorites.open(id) ? PadResponse(200) : PadResponse(409)
            case "/controls/obs/levels":
                return .json(await obs.levelSnapshot())
            case "/controls/audio":
                return .json(deck.audioSnapshot())
            case "/controls/awake":
                return .json(awake.snapshot())
            case "/action/awake-start":
                guard let expected, ["30", "60", "120"].contains(expected), let minutes = Int(expected) else { return PadResponse(400) }
                let started = awake.start(for: TimeInterval(minutes * 60))
                return .json(awake.snapshot(), status: started ? 200 : 409)
            case "/action/awake-stop":
                guard let expected, let id = UUID(uuidString: expected) else { return PadResponse(400) }
                let stopped = awake.stop(matching: id)
                return .json(awake.snapshot(), status: stopped ? 200 : 409)
            case "/controls/obs":
                return .json(await obs.snapshot())
            case "/controls/discord":
                let phones = await mic.headphoneState()
                let currentMic = mic.read()
                var actions: [String] = []
                if ["live", "muted"].contains(currentMic) { actions.append("mic") }
                if currentMic == "unknown" { actions.append("mic-reconnect") }
                if ["on", "off"].contains(phones) { actions.append("discord-deafen") }
                return .json(["mic": currentMic, "deafen": phones, "actions": actions])
            case "/action/discord-deafen":
                guard let expected, ["on","off"].contains(expected) else { return PadResponse(400) }
                let result = await mic.changeHeadphones(expected: expected)
                return .json(["deafen": result.state, "code": result.code], status: result.code == "ok" ? 200 : 409)
            case "/action/pet-show", "/action/pet-hide":
                pet.setEnabled(path == "/action/pet-show")
                return .json(["petEnabled": pet.isEnabled])
            case "/action/pet-pat":
                return PadResponse(pet.pat() ? 200 : 409)
            case "/action/obs-show-recording":
                guard expected == nil else { return PadResponse(400) }
                let ok = await obs.perform("obs-show-recording", expected: "finder")
                return ok ? PadResponse(200) : .json(["code": "recordingLocationUnavailable"], status: 409)
            case "/action/obs-record-start", "/action/obs-record-stop", "/action/obs-record-pause", "/action/obs-record-resume", "/action/obs-scene", "/action/obs-audio-mute", "/action/obs-audio-unmute":
                let value = path == "/action/obs-scene" || path.hasPrefix("/action/obs-audio-") ? expected?.removingPercentEncoding : expected
                let ok = await obs.perform(String(path.dropFirst("/action/".count)), expected: value)
                return PadResponse(ok ? 200 : 409)
            case "/frame":
                if let frame = source.latestJPEG { return PadResponse(200, "image/jpeg", frame) }
                return PadResponse(204)
            case "/action/mic":
                guard let expected, ["live", "muted"].contains(expected) else { return PadResponse(400) }
                let result = await mic.toggle(expected: expected)
                let data = (try? JSONSerialization.data(withJSONObject: ["mic": result.state, "code": result.code])) ?? Data()
                return PadResponse(result.code == "ok" ? 200 : 409, "application/json", data)
            case "/action/mic-reconnect":
                let result = await mic.reconnect()
                return .json(["mic": result.state, "code": result.code], status: result.code == "ok" ? 200 : 409)
            case "/action/music-source":
                guard let expected, let preference = PlaybackPreference(rawValue: expected) else { return PadResponse(400) }
                deck.selectPlayer(preference)
                return .json(["preference": preference.rawValue])
            case "/action/seek":
                let parts = expected?.split(separator: "|", maxSplits: 1) ?? []
                guard parts.count == 2, let seconds = Double(parts[0]), seconds.isFinite, seconds >= 0,
                      let id = String(parts[1]).removingPercentEncoding, !id.isEmpty else { return PadResponse(400) }
                let code = await deck.seek(trackID: id, to: seconds)
                return .json(["code": code], status: code == "ok" ? 200 : 409)
            case "/action/volume-set":
                guard let expected, let percent = Int(expected), (0...100).contains(percent) else { return PadResponse(400) }
                return PadResponse(deck.setVolume(percent: percent) ? 200 : 409)
            case "/action/audio-output":
                guard let uid = expected?.removingPercentEncoding, !uid.isEmpty else { return PadResponse(400) }
                return PadResponse(deck.selectOutput(uid) ? 200 : 409)
            case "/action/send-text":
                guard let text = SharedText.decode(expected) else { return PadResponse(400) }
                return PadResponse(SharedText.copy(text) ? 200 : 409)
            case "/action/open-link":
                guard let text = SharedText.decode(expected), let link = SharedText.webLink(text) else { return PadResponse(400) }
                return PadResponse(NSWorkspace.shared.open(link) ? 200 : 409)
            case "/action/playpause", "/action/previous", "/action/next":
                guard let action = PlayerTransport(rawValue: String(path.dropFirst("/action/".count))) else { return PadResponse(400) }
                if let expected, MusicPlayer(rawValue: expected) == nil { return PadResponse(400) }
                let code = await deck.transport(action, expectedPlayer: expected.flatMap(MusicPlayer.init(rawValue:)))
                let data = (try? JSONSerialization.data(withJSONObject: ["code": code])) ?? Data()
                return PadResponse(code == "ok" ? 200 : 409, "application/json", data)
            case "/action/obs" where !NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio").isEmpty:
                return PadResponse(200)
            case "/action/downloads", "/action/discord", "/action/obs", "/action/volume-up", "/action/volume-down",
                 "/action/volume-mute", "/action/volume-unmute", "/action/display-sleep":
                let ok = await deck.perform(String(path.dropFirst("/action/".count)))
                return PadResponse(ok ? 200 : 409)
            default:
                guard !shareVideo, path.hasPrefix("/lyrics?track="),
                      let id = URLComponents(string: path)?.queryItems?.first?.value,
                      deck.lyricClock?["trackID"] as? String == id,
                      let data = textLyrics.payload(for: id) else { return PadResponse(404) }
                return PadResponse(200, "application/json", data)
            }
        }
    }

    func selectVideo(_ enable: Bool) {
        guard shareVideo != enable else { return }
        shareVideo = enable
        if enable { textLyrics.stop() } else { source.stop() }
    }

    func stop() {
        server.stop()
        removeLoginItem()
        stopServices()
    }

    func shutdown() {
        server.shutdown()
        stopServices()
    }

    private func stopServices() {
        source.stop()
        textLyrics.stop()
        obs.stop()
        shareVideo = false
        deck.end()
    }
}

struct PadPane: View {
    @ObservedObject var session: PadSession
    @ObservedObject private var server: PadServer
    @ObservedObject private var source: LyricsSource
    @ObservedObject private var deck: DesktopDeck
    @State private var links: [PadAddress] = []
    @State private var selected = ""
    @State private var hasAX = AXIsProcessTrusted()
    @State private var copied = false
    @State private var playerStatus = ""
    @State private var authorizing = false
    @State private var connectingMic = false
    @State private var micStatus = ""

    init(session: PadSession) {
        self.session = session
        self.server = session.server
        self.source = session.source
        self.deck = session.deck
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Label("iPad 控制板", systemImage: "ipad.landscape").font(.title2.bold())
                Text("自動模式在播放時顯示歌詞，暫停時顯示快捷鍵。開啟 OBS 時，錄影控制和音訊混音器會出現在同一頁。")
                    .foregroundStyle(.secondary)
                pairingSection
                if server.running { PairedDevices(server: server) }
                if server.running {
                    HStack(spacing: 8) {
                        if session.loginStatus == .enabled {
                            Label("登入 Mac 後會自動連線；關閉視窗後仍可使用。", systemImage: "checkmark.circle")
                        } else if session.loginStatus == .requiresApproval {
                            Text("登入時啟動需要 macOS 允許。")
                            Button("打開登入項目") { SMAppService.openSystemSettingsLoginItems() }
                        } else {
                            Button("登入時自動開啟控制板") { session.enableLogin() }
                            if !session.loginFailure.isEmpty { Text(session.loginFailure).foregroundStyle(.secondary) }
                        }
                    }.font(.caption)
                }
                Divider()
                GroupBox {
                    VStack(alignment: .leading, spacing: 9) {
                        Picker("歌詞來源", selection: Binding(get: { session.shareVideo }, set: { session.selectVideo($0) })) {
                            Text("同步文字").tag(false)
                            Text("Lyricify 視窗").tag(true)
                        }.pickerStyle(.segmented)
                        if !session.shareVideo {
                            Text("iPad 依 Spotify 或 Apple Music 的播放進度逐行顯示。GlimmerCue 會用歌名、藝人、專輯和曲長向 LRCLIB、網易雲音樂和 QQ 音樂查詢。")
                                .font(.callout)
                        } else {
                            Text(source.notice).font(.callout)
                            if source.isCapturing {
                                Button("暫停歌詞畫面") { source.stop() }
                            } else {
                                Button("預覽並分享 Lyricify 視窗") { Task { if session.shareVideo { await source.start() } } }
                            }
                            if let data = source.jpeg, let image = NSImage(data: data) {
                                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 96)
                                    .accessibilityLabel("目前分享的 Lyricify 視窗")
                            } else {
                                Text("先把 Lyricify 切到歌詞頁。分享期間，這一個視窗裡的內容會顯示在配對裝置上。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Picker("播放來源", selection: Binding(get: { deck.playerPreference }, set: { deck.selectPlayer($0) })) {
                            ForEach(PlaybackPreference.allCases) { preference in Text(preference.name).tag(preference) }
                        }.pickerStyle(.segmented).disabled(authorizing)
                        Button("連接 \(deck.selectedPlayer.name) 播放進度") {
                            Task {
                                authorizing = true
                                await deck.authorizePlayer()
                                let name = deck.selectedPlayer.name
                                if deck.lyricClock != nil {
                                    playerStatus = "已連接 \(name)。"
                                } else if deck.needsPlayerPermission {
                                    playerStatus = "請在「系統設定 → 隱私權與安全性 → 自動化」允許 GlimmerCue 控制 \(name)。"
                                } else if deck.playback == "stopped" {
                                    playerStatus = "請在 Mac 上的 \(name) 選一首歌，再按連接。"
                                } else {
                                    playerStatus = "暫時讀不到播放進度。請確認 \(name) 已選取歌曲，再按一次連接。"
                                }
                                authorizing = false
                            }
                        }.disabled(authorizing)
                        if !playerStatus.isEmpty { Text(playerStatus).font(.caption) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                HStack {
                    Label("Discord 麥克風", systemImage: "mic").font(.headline)
                    Spacer()
                    if hasAX {
                        Text("已允許輔助使用").foregroundStyle(.secondary)
                        Button(connectingMic ? "重新辨識中…" : "重新辨識") {
                            connectingMic = true
                            Task {
                                let result = await session.mic.reconnect()
                                micStatus = result.code == "ok" ? "已重新連接 Discord 麥克風。" : result.code == "dialogOpen" ? "請先關閉 Discord 的設定或對話框，再重新辨識。" : "暫時讀不到麥克風，請確認 Discord 的主視窗已開啟。"
                                connectingMic = false
                            }
                        }.disabled(connectingMic)
                    } else {
                        Button("允許輔助使用…") {
                            session.mic.requestAccess()
                            hasAX = AXIsProcessTrusted()
                        }
                    }
                }
                if !micStatus.isEmpty { Text(micStatus).font(.caption).foregroundStyle(.secondary) }
                LaunchFavoritesSettings(favorites: session.favorites)
                OBSSettings(controls: session.obs)
                Text("配對裝置可以操作播放、Discord 麥克風和 Mac 快捷鍵。請在信任的 Wi-Fi 使用。停止控制板後，配對連結即失效。")
                    .font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { refreshLinks(); hasAX = AXIsProcessTrusted() }
        .onChange(of: deck.selectedPlayer) { _, _ in playerStatus = "" }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasAX = AXIsProcessTrusted()
            session.refreshLoginStatus()
            if !server.running { refreshLinks() }
        }
    }

    @ViewBuilder private var pairingSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if let url = server.url {
                    HStack(alignment: .top, spacing: 18) {
                        VStack(spacing: 6) {
                            PairingCode(url: url)
                            Text("用相機掃描").font(.caption).foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 9) {
                            Text(server.message).font(.headline)
                            if let passcode = server.passcode {
                                Text("或在手機、平板的瀏覽器開啟這個網址，再輸入代碼：")
                                Text(server.typedAddress ?? "").font(.body.monospaced()).textSelection(.enabled)
                                Text(passcode.formatted).font(.system(size: 38, weight: .semibold, design: .monospaced))
                                    .accessibilityLabel("配對代碼 " + passcode.value.map(String.init).joined(separator: " "))
                                HStack(spacing: 4) {
                                    Text(timerInterval: passcode.created...passcode.expires, countsDown: true).monospacedDigit()
                                    Text("後失效")
                                    Button("換一組") { server.offerPasscode() }.buttonStyle(.link)
                                }.font(.caption).foregroundStyle(.secondary)
                                if let numeric = server.numericAddress, numeric != server.typedAddress {
                                    Text("打不開時改用 \(numeric)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            } else {
                                Text("不方便掃碼，或已加入主畫面？改用 6 位數代碼，不必複製連結。")
                                Button("顯示 6 位數代碼") { server.offerPasscode() }.buttonStyle(.borderedProminent)
                            }
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        ShareLink(item: url) { Label("AirDrop 或分享…", systemImage: "square.and.arrow.up") }
                        Button(copied ? "已複製連結" : "複製配對連結") {
                            let board = NSPasteboard.general
                            board.clearContents()
                            board.setString(url.absoluteString, forType: .string)
                            copied = true
                        }
                        Spacer()
                        Button("停止控制板並取消配對") { session.stop(); copied = false }
                    }
                } else {
                    HStack {
                        if links.count > 1 {
                            Picker("Mac 位址", selection: $selected) {
                                ForEach(links) { Text($0.ip).tag($0.ip) }
                            }.frame(maxWidth: 275).disabled(server.running)
                        }
                        if server.running {
                            Button("停止控制板並取消配對") { session.stop() }
                        } else {
                            Button("開始配對手機或平板") {
                                if let link = links.first(where: { $0.ip == selected }) {
                                    copied = false
                                    session.start(on: link)
                                    server.offerPasscode()
                                }
                            }.buttonStyle(.borderedProminent).disabled(links.isEmpty)
                            Button("更新網路") { refreshLinks() }
                        }
                    }
                    if links.isEmpty {
                        Text("請先讓 Mac 和手機或平板連上同一個 Wi-Fi 或區域網路。")
                    } else if !server.message.isEmpty {
                        Text(server.message).foregroundStyle(.secondary)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }

    private func refreshLinks() {
        links = PadAddress.localLinks()
        if !links.contains(where: { $0.ip == selected }) { selected = links.first?.ip ?? "" }
    }
}

private struct PairedDevices: View {
    @ObservedObject var server: PadServer
    @State private var renaming: PadDevice?
    @State private var removing: PadDevice?
    @State private var name = ""

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("已配對的裝置").font(.headline)
                TimelineView(.periodic(from: .now, by: 5)) { timeline in
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(server.devices) { device in
                            let active = server.isActive(device, at: timeline.date)
                            HStack {
                                Circle().fill(active ? Color.green : Color.secondary.opacity(0.4)).frame(width: 8, height: 8)
                                Text(device.name)
                                Spacer()
                                Text(active ? "使用中" : "上次使用 " + server.lastSeen(device).formatted(.relative(presentation: .named)))
                                    .font(.caption).foregroundStyle(.secondary)
                                Button("改名") { name = device.name; renaming = device }
                                Button("移除") { removing = device }
                            }
                        }
                        if timeline.date.timeIntervalSince(server.linkSeen) < 15 {
                            Text("有一個較舊的頁面正在使用，重新整理後就會列在這裡。").font(.caption).foregroundStyle(.secondary)
                        } else if server.devices.isEmpty {
                            Text("還沒有裝置。配對後會列在這裡，可以單獨移除。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
        .alert("更改裝置名稱", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名稱", text: $name)
            Button("取消", role: .cancel) {}
            Button("儲存") { if let renaming { server.renameDevice(renaming.id, to: name) } }
        }
        .alert("移除「\(removing?.name ?? "")」？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { if let removing { server.removeDevice(removing.id) } }
        } message: {
            Text("它會立刻斷線，之後要重新配對。QR Code 與配對連結也會更新，其他裝置不受影響。")
        }
    }
}

private struct PairingCode: View {
    let url: URL
    @State private var image: CGImage?
    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
            }
        }
        .padding(10).frame(width: 170, height: 170).background(.white, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("配對 QR Code")
        .task(id: url) {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(url.absoluteString.utf8)
            filter.correctionLevel = "M"
            guard let qr = filter.outputImage else { return }
            image = CIContext().createCGImage(qr, from: qr.extent)
        }
    }
}
