import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import CryptoKit

enum MusicPlayer: String, CaseIterable, Identifiable {
    case spotify, appleMusic
    var id: Self { self }
    var name: String { self == .spotify ? "Spotify" : "Apple Music" }
    var bundleID: String { self == .spotify ? "com.spotify.client" : "com.apple.Music" }
    var notification: String { self == .spotify ? "com.spotify.client.PlaybackStateChanged" : "com.apple.Music.playerInfo" }
    var eventClass: AEEventClass { self == .spotify ? 0x73706679 : 0x686f6f6b } // spfy / hook
    var identifierProperty: String { self == .spotify ? "ID  " : "pPIS" }

    func trackID(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if self == .spotify { return raw }
        guard raw.contains(where: { $0 != "0" && !$0.isWhitespace }) else { return nil }
        return "appleMusic:" + raw
    }
}

enum PlaybackPreference: String, CaseIterable, Identifiable {
    case automatic, spotify, appleMusic
    var id: Self { self }
    var name: String { player?.name ?? "自動" }
    var player: MusicPlayer? { MusicPlayer(rawValue: rawValue) }
}

@MainActor
final class DesktopDeck: ObservableObject {
    @Published private(set) var playerPreference: PlaybackPreference
    @Published private(set) var selectedPlayer: MusicPlayer = .spotify
    private let defaults: UserDefaults
    private let sessions: [MusicPlayer: PlayerPlayback]
    private var playerObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    private var lastPlaying: [MusicPlayer: UInt64] = [:]
    private var activitySequence: UInt64 = 0
    private var active: PlayerPlayback { sessions[selectedPlayer]! }
    var playback: String { active.playback }
    var needsPlayerPermission: Bool { active.needsPermission }
    var lyricClock: [String: Any]? { active.lyricClock }
    var clockUnavailable: Bool { active.clockUnavailable }

    init(defaults: UserDefaults = .standard,
         processID: @escaping (MusicPlayer) -> pid_t? = { player in
             NSRunningApplication.runningApplications(withBundleIdentifier: player.bundleID)
                 .first(where: { !$0.isTerminated })?.processIdentifier
         }) {
        self.defaults = defaults
        playerPreference = PlaybackPreference(rawValue: defaults.string(forKey: "PadMusicPlayer") ?? "") ?? .automatic
        sessions = Dictionary(uniqueKeysWithValues: MusicPlayer.allCases.map { player in
            (player, PlayerPlayback(player: player, processID: { processID(player) }))
        })
        selectedPlayer = playerPreference.player ?? .spotify
    }

    func begin() {
        guard playerObservers.isEmpty else { return }
        let distributed = DistributedNotificationCenter.default()
        for player in MusicPlayer.allCases {
            sessions[player]?.begin()
            playerObservers.append(distributed.addObserver(forName: .init(player.notification), object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.playerChanged(player, info: note.userInfo) }
            })
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            appObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let player = MusicPlayer.allCases.first(where: { $0.bundleID == app.bundleIdentifier }) else { return }
                MainActor.assumeIsolated {
                    self?.sessions[player]?.reset()
                    self?.choosePlayer()
                }
            })
        }
        appObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessions.values.forEach { $0.reset() } }
        })
        choosePlayer()
    }

    func end() {
        for observer in playerObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        playerObservers.removeAll()
        for observer in appObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        appObservers.removeAll()
        sessions.values.forEach { $0.end() }
    }

    func selectPlayer(_ preference: PlaybackPreference) {
        guard preference != playerPreference else { return }
        playerPreference = preference
        defaults.set(preference.rawValue, forKey: "PadMusicPlayer")
        choosePlayer()
    }

    private func playerChanged(_ player: MusicPlayer, info: [AnyHashable: Any]?) {
        guard let state = (info?["Player State"] as? String)?.lowercased(), ["playing", "paused", "stopped"].contains(state) else { return }
        sessions[player]?.playerChanged(state)
        if state == "playing" {
            activitySequence &+= 1
            lastPlaying[player] = activitySequence
        }
        choosePlayer()
    }

    private func choosePlayer() {
        if let explicit = playerPreference.player {
            if selectedPlayer != explicit { selectedPlayer = explicit }
            return
        }
        let running = MusicPlayer.allCases.filter { sessions[$0]?.isRunning == true }
        let playing = running.filter { sessions[$0]?.playback == "playing" }
        if !playing.isEmpty {
            let preferred = playing.max { left, right in
                let a = lastPlaying[left] ?? 0, b = lastPlaying[right] ?? 0
                if a != b { return a < b }
                return left != selectedPlayer && right == selectedPlayer
            }!
            if selectedPlayer != preferred { selectedPlayer = preferred }
        } else if !running.contains(selectedPlayer), let first = running.first {
            selectedPlayer = first
        }
    }

    func playbackForViewer() async -> String {
        if let explicit = playerPreference.player {
            await sessions[explicit]?.prepareForViewer()
        } else {
            await withTaskGroup(of: Void.self) { group in
                for session in sessions.values { group.addTask { await session.prepareForViewer() } }
            }
        }
        choosePlayer()
        return playback
    }

    func clockForViewer() async -> [String: Any]? { await active.clockForViewer() }

    func authorizePlayer() async {
        begin()
        _ = await playbackForViewer()
        await active.authorize()
    }

    func authorize(_ player: MusicPlayer) async {
        begin()
        await sessions[player]?.authorize()
        choosePlayer()
    }

    func permissionStatus(for player: MusicPlayer) async -> OSStatus {
        await Task.detached(priority: .utility) {
            let target = NSAppleEventDescriptor(bundleIdentifier: player.bundleID)
            return AEDeterminePermissionToAutomateTarget(target.aeDesc, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), false)
        }.value
    }

    func transport(_ action: PlayerTransport, expectedPlayer: MusicPlayer?) async -> String {
        guard expectedPlayer == nil || expectedPlayer == selectedPlayer else { return "playerChanged" }
        return await active.transport(action)
    }

    func seek(trackID: String, to seconds: Double) async -> String { await active.seek(trackID: trackID, to: seconds) }

    var canAdjustVolume: Bool { DeckVolume.current() != nil }
    var outputMuted: Bool? { DeckVolume.isMuted }

    func audioSnapshot() -> [String: Any] {
        let outputs = AudioOutputs.all()
        var info: [String: Any] = ["outputs": outputs.map { ["id": $0.uid, "name": $0.name, "active": $0.active] }]
        var actions = outputs.count > 1 ? ["audio-output"] : []
        // HDMI and some USB outputs leave volume to the device itself.
        if let volume = DeckVolume.current() {
            info["volume"] = Int((volume.value * 100).rounded())
            actions.append("volume-set")
        }
        if let muted = outputMuted {
            info["muted"] = muted
            actions.append(muted ? "volume-unmute" : "volume-mute")
        }
        info["actions"] = actions
        return info
    }

    func setVolume(percent: Int) -> Bool {
        guard (0...100).contains(percent), let volume = DeckVolume.current() else { return false }
        return volume.set(Float32(percent) / 100)
    }

    func selectOutput(_ uid: String) -> Bool { AudioOutputs.select(uid) }

    func perform(_ action: String) async -> Bool {
        switch action {
        case "downloads":
            guard let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
                  let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
                return false
            }
            do {
                _ = try await NSWorkspace.shared.open([downloads], withApplicationAt: finder, configuration: .init())
                return true
            } catch { return false }
        case "discord", "obs":
            let id = action == "discord" ? "com.hnc.Discord" : "com.obsproject.obs-studio"
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return false }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                return true
            } catch { return false }
        case "volume-down", "volume-up":
            guard let control = DeckVolume.current() else { return false }
            return control.adjust(by: action == "volume-up" ? 1.0 / 16.0 : -1.0 / 16.0)
        case "volume-mute", "volume-unmute":
            return DeckVolume.setMuted(action == "volume-mute")
        case "display-sleep":
            // Only the display turns off; downloads and recordings keep running.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["displaysleepnow"]
            return await withCheckedContinuation { finished in
                process.terminationHandler = { finished.resume(returning: $0.terminationStatus == 0) }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    finished.resume(returning: false)
                }
            }
        default: return false
        }
    }
}

@MainActor
private final class PlayerPlayback {
    let player: MusicPlayer
    let processID: () -> pid_t?
    private(set) var playback = "unknown"
    private(set) var clockUnavailable = false
    private var enabled = false
    private var reading: Task<Void, Never>?
    private var revision = UUID()
    private var clock: PlayerClock?
    private var lastViewer = -Double.infinity
    private var nextStateRead = -Double.infinity
    private var nextRead = -Double.infinity
    private var permissionRetry = -Double.infinity
    private var prompting = false
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    var needsPermission: Bool { permissionRetry > now }
    var isRunning: Bool { processID() != nil }

    init(player: MusicPlayer, processID: @escaping () -> pid_t?) {
        self.player = player
        self.processID = processID
    }

    func begin() { enabled = true; reset() }
    func end() {
        enabled = false
        reading?.cancel()
        reading = nil
        lastViewer = -.infinity
        reset()
    }

    func reset() {
        invalidateClock()
        playback = "unknown"
        permissionRetry = -.infinity
    }

    private func invalidateClock() {
        revision = UUID()
        clock = nil
        clockUnavailable = false
        nextRead = -.infinity
        nextStateRead = -.infinity
    }

    func playerChanged(_ state: String) {
        invalidateClock()
        playback = state
        nextStateRead = .infinity
    }

    func prepareForViewer() async {
        guard enabled else { return }
        if now - lastViewer > 8 { invalidateClock() }
        lastViewer = now
        if now >= nextStateRead {
            if let reading { await reading.value }
            refreshIfNeeded(full: false)
            if let reading { await reading.value }
        }
    }

    var lyricClock: [String: Any]? {
        guard enabled else { return nil }
        refreshIfNeeded(full: true)
        return currentClock
    }

    private var currentClock: [String: Any]? {
        guard let clock, now - clock.measured < (clock.playing ? 12 : 36) else { return nil }
        return clock.payload(at: now)
    }

    func clockForViewer() async -> [String: Any]? {
        if let stamp = lyricClock { return stamp }
        if let reading { await reading.value }
        if currentClock == nil, now >= nextRead, now >= permissionRetry {
            refreshIfNeeded(full: true)
            if let reading { await reading.value }
        }
        return currentClock
    }

    func authorize() async {
        guard !prompting else { return }
        guard let pid = processID() else { playback = "stopped"; return }
        prompting = true
        defer { prompting = false }
        let player = player
        _ = await Task.detached(priority: .userInitiated) {
            let reader = MusicPlayerReader(pid, player: player)
            if reader.permission(prompt: false) == errAEEventWouldRequireUserConsent { _ = reader.permission(prompt: true) }
        }.value
        guard enabled else { return }
        if let reading { await reading.value }
        permissionRetry = -.infinity
        invalidateClock()
        _ = await clockForViewer()
    }

    func transport(_ action: PlayerTransport) async -> String {
        guard let pid = processID() else { return player.rawValue + "Offline" }
        let player = player
        let result = await Task.detached(priority: .userInitiated) { MusicPlayerReader(pid, player: player).transport(action) }.value
        if result == "ok" || result == player.rawValue + "Unavailable" { invalidateClock() }
        return result
    }

    func seek(trackID: String, to seconds: Double) async -> String {
        guard let pid = processID() else { return player.rawValue + "Offline" }
        guard let track = clock?.track, track.id == trackID, seconds.isFinite,
              (0...track.duration).contains(seconds) else { return "trackChanged" }
        let player = player
        let result = await Task.detached(priority: .userInitiated) {
            MusicPlayerReader(pid, player: player).seek(track: track, to: seconds)
        }.value
        if result == "ok" || result == player.rawValue + "Unavailable" { invalidateClock() }
        return result
    }

    private func refreshIfNeeded(full: Bool) {
        guard enabled, reading == nil, now >= permissionRetry, now >= (full ? nextRead : nextStateRead) else { return }
        if full { nextRead = now + (playback == "paused" ? 30 : 6) }
        else { nextStateRead = now + 6 }
        guard let pid = processID() else {
            playback = "stopped"
            clock = nil
            nextRead = now + 60
            nextStateRead = .infinity
            return
        }
        let ticket = revision, previous = clock?.track, player = player
        reading = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { MusicPlayerReader(pid, player: player).read(full: full, previous: previous) }.value
            guard let self, !Task.isCancelled else { return }
            reading = nil
            guard enabled, revision == ticket else { return }
            switch result {
            case .unauthorized:
                clock = nil
                permissionRetry = now + 60
            case .noClock(let state):
                clock = nil
                if let state {
                    playback = state
                    nextStateRead = .infinity
                    clockUnavailable = full && state == "playing"
                } else { nextStateRead = now + 6 }
            case .sample(let sample):
                playback = sample.playing ? "playing" : "paused"
                nextStateRead = .infinity
                clockUnavailable = false
                clock = sample
            }
        }
    }
}


enum PlayerTransport: String {
    case playpause, previous, next

    var eventID: AEEventID {
        switch self {
        case .playpause: return 0x506C5073 // PlPs
        case .previous: return 0x50726576 // Prev
        case .next: return 0x4E657874     // Next
        }
    }
}

private struct PlayerTrack {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: Double
}

private struct PlayerClock {
    let track: PlayerTrack
    let position: Double
    let measured: Double
    let playing: Bool

    func payload(at now: Double) -> [String: Any] {
        let elapsed = playing ? max(0, now - measured) : 0
        return ["trackID": track.id, "title": track.title, "artist": track.artist, "album": track.album,
                "duration": track.duration, "position": min(track.duration, position + elapsed), "playing": playing]
    }
}

private enum PlayerReading {
    case unauthorized
    case noClock(String?)
    case sample(PlayerClock)
}

// Both players expose Apple Events. PID addressing avoids relaunching a player
// that closes while a request is in flight.
private final class MusicPlayerReader {
    private let target: NSAppleEventDescriptor
    private let player: MusicPlayer
    private var readStatus: OSStatus = noErr
    init(_ pid: pid_t, player: MusicPlayer) {
        target = NSAppleEventDescriptor(processIdentifier: pid)
        self.player = player
    }

    func permission(prompt: Bool, eventClass: AEEventClass = AEEventClass(kAECoreSuite),
                    eventID: AEEventID = AEEventID(kAEGetData)) -> OSStatus {
        AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, prompt)
    }

    func read(full: Bool, previous: PlayerTrack?) -> PlayerReading {
        let access = permission(prompt: false)
        guard access == noErr else { return readFailure(access) }
        readStatus = noErr
        let result = full ? sample(previous: previous) : .noClock(playerState())
        return readStatus == noErr ? result : readFailure(readStatus)
    }

    private func readFailure(_ status: OSStatus) -> PlayerReading {
        switch status {
        case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): return .unauthorized
        case OSStatus(procNotFound): return .noClock("stopped")
        default: return .noClock(nil)
        }
    }

    func transport(_ action: PlayerTransport) -> String {
        let suite = player.eventClass
        let command = action.eventID
        let access = permission(prompt: false, eventClass: suite, eventID: command)
        guard access == noErr else { return transportResult(access) }
        let event = NSAppleEventDescriptor(eventClass: suite, eventID: command, targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        return sendControl(event)
    }

    func seek(track: PlayerTrack, to seconds: Double) -> String {
        let suite = AEEventClass(kAECoreSuite), command = AEEventID(kAESetData)
        let access = permission(prompt: false, eventClass: suite, eventID: command)
        guard access == noErr else { return transportResult(access) }
        guard let current = property("pTrk", of: .null()),
              readTrack(current, previous: nil)?.id == track.id else { return "trackChanged" }
        guard seconds.isFinite, (0...track.duration).contains(seconds) else { return "trackChanged" }
        guard let position = property("pPos", of: .null()) else { return player.rawValue + "Unavailable" }
        let event = NSAppleEventDescriptor(eventClass: suite, eventID: command, targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(position, forKeyword: keyDirectObject)
        event.setParam(NSAppleEventDescriptor(double: seconds), forKeyword: keyAEData)
        return sendControl(event)
    }

    private func sendControl(_ event: NSAppleEventDescriptor) -> String {
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 2)
            return transportResult(reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? noErr)
        } catch {
            return transportResult(OSStatus((error as NSError).code))
        }
    }

    private func transportResult(_ status: OSStatus) -> String {
        switch status {
        case noErr: return "ok"
        case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): return player.rawValue + "Permission"
        case OSStatus(procNotFound): return player.rawValue + "Offline"
        default: return player.rawValue + "Unavailable"
        }
    }

    private func property(_ code: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let key = code.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let spec = NSAppleEventDescriptor.record()
        spec.setDescriptor(.init(typeCode: typeProperty), forKeyword: AEKeyword(keyAEDesiredClass))
        spec.setDescriptor(.init(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        spec.setDescriptor(.init(typeCode: key), forKeyword: AEKeyword(keyAEKeyData))
        spec.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        return spec.coerce(toDescriptorType: typeObjectSpecifier)
    }

    private func get(_ code: String, of container: NSAppleEventDescriptor = .null()) -> NSAppleEventDescriptor? {
        guard let spec = property(code, of: container) else { return nil }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
                                           targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(spec, forKeyword: keyDirectObject)
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
            readStatus = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? noErr
            return readStatus == noErr ? reply.paramDescriptor(forKeyword: keyDirectObject) : nil
        } catch {
            let failure = error as NSError
            readStatus = failure.domain == NSOSStatusErrorDomain ? OSStatus(clamping: failure.code) : OSStatus(errAEEventFailed)
            return nil
        }
    }

    func playerState() -> String? {
        switch get("pPlS")?.enumCodeValue {
        case 0x6B505350: return "playing" // kPSP
        case 0x6B505370: return "paused"  // kPSp
        case 0x6B505353: return "stopped" // kPSS
        default: return nil
        }
    }

    func sample(previous: PlayerTrack?) -> PlayerReading {
        guard let state = playerState() else { return .noClock(nil) }
        guard state != "stopped" else { return .noClock(state) }
        let playing = state == "playing"
        guard let current = property("pTrk", of: .null()),
              let track = readTrack(current, previous: previous) else { return .noClock(state) }
        guard let position = get("pPos")?.coerce(toDescriptorType: typeIEEE64BitFloatingPoint)?.doubleValue,
              position.isFinite, position >= 0 else { return .noClock(state) }
        let measured = ProcessInfo.processInfo.systemUptime
        guard readTrack(current, previous: track)?.id == track.id else { return .noClock(state) }
        return .sample(.init(track: track, position: position, measured: measured, playing: playing))
    }

    private func readTrack(_ current: NSAppleEventDescriptor, previous: PlayerTrack?) -> PlayerTrack? {
        let id = player.trackID(get(player.identifierProperty, of: current)?.stringValue)
        if let id, let previous, previous.id == id { return previous }
        guard id != nil || player == .appleMusic,
              let title = get("pnam", of: current)?.stringValue, !title.isEmpty,
              let artist = get("pArt", of: current)?.stringValue,
              let album = get("pAlb", of: current)?.stringValue,
              let rawDuration = get("pDur", of: current)?.coerce(toDescriptorType: typeIEEE64BitFloatingPoint)?.doubleValue,
              rawDuration.isFinite, rawDuration > 0 else { return nil }
        let duration = player == .spotify ? rawDuration / 1000 : rawDuration
        let metadata = [title, artist, album, String(duration)]
        let fingerprint = SHA256.hash(data: (try? JSONEncoder().encode(metadata)) ?? Data())
            .map { String(format: "%02x", $0) }.joined()
        return PlayerTrack(id: id ?? "appleMusic:metadata:" + fingerprint, title: title, artist: artist,
                           album: album, duration: duration)
    }
}

private struct DeckVolume {
    let device: AudioDeviceID
    let address: AudioObjectPropertyAddress
    let value: Float32

    private static func outputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var output = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: output))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size,
                                         &output) == noErr, output != kAudioObjectUnknown else { return nil }
        return output
    }

    static func current() -> Self? {
        guard let output = outputDevice() else { return nil }
        // Virtual main volume preserves a multichannel device's current balance.
        for selector in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var writable = DarwinBoolean(false)
            var value: Float32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectHasProperty(output, &address),
                  AudioObjectIsPropertySettable(output, &address, &writable) == noErr, writable.boolValue,
                  AudioObjectGetPropertyData(output, &address, 0, nil, &size, &value) == noErr,
                  (0...1).contains(value) else { continue }
            return Self(device: output, address: address, value: value)
        }
        return nil
    }

    private static func muteControl() -> (device: AudioDeviceID, address: AudioObjectPropertyAddress, muted: Bool)? {
        guard let output = outputDevice() else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var writable = DarwinBoolean(false)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectHasProperty(output, &address),
              AudioObjectIsPropertySettable(output, &address, &writable) == noErr, writable.boolValue,
              AudioObjectGetPropertyData(output, &address, 0, nil, &size, &value) == noErr else { return nil }
        return (output, address, value != 0)
    }

    static var isMuted: Bool? { muteControl()?.muted }

    static func setMuted(_ muted: Bool) -> Bool {
        guard let control = muteControl() else { return false }
        if control.muted == muted { return true }
        var target = control.address
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(control.device, &target, 0, nil, UInt32(MemoryLayout.size(ofValue: value)),
                                          &value) == noErr
    }

    func adjust(by step: Float32) -> Bool {
        guard Self.outputDevice() == device else { return false }
        return set(min(1, max(0, value + step)))
    }

    func set(_ level: Float32) -> Bool {
        var updated = level
        if updated == value { return true }
        var target = address
        return AudioObjectSetPropertyData(device, &target, 0, nil, UInt32(MemoryLayout.size(ofValue: updated)),
                                          &updated) == noErr
    }
}

private enum AudioOutputs {
    struct Output { let device: AudioDeviceID, uid: String, name: String, active: Bool }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var target = address(selector, scope), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &target, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func text(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var target = address(selector), value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &target, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    // The same outputs the Sound menu offers: visible, playable and allowed as the default.
    static func all() -> [Output] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var target = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &target, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &target, 0, nil, &size, &ids) == noErr else { return [] }
        let current = number(system, kAudioHardwarePropertyDefaultOutputDevice)
        return ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size).compactMap { id in
            var streams = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput), bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr, bytes > 0,
                  number(id, kAudioDevicePropertyIsHidden) != 1,
                  number(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyScopeOutput) == 1,
                  let uid = text(id, kAudioDevicePropertyDeviceUID), let name = text(id, kAudioObjectPropertyName) else { return nil }
            return Output(device: id, uid: uid, name: name, active: id == current)
        }
    }

    static func select(_ uid: String) -> Bool {
        guard let output = all().first(where: { $0.uid == uid }) else { return false }
        if output.active { return true }
        var target = address(kAudioHardwarePropertyDefaultOutputDevice), device = output.device
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &target, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &device) == noErr
    }
}
