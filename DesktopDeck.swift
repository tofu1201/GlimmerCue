import AppKit
import AudioToolbox
import Carbon
import CoreAudio

@MainActor
final class DesktopDeck {
    private(set) var playback = "unknown"
    private var playerObserver: NSObjectProtocol?
    private var appObservers: [NSObjectProtocol] = []
    private var reading: Task<Void, Never>?
    private var revision = UUID()
    private var clock: SpotifyClock?
    private var lastViewer = -Double.infinity
    private var nextStateRead = -Double.infinity
    private var nextRead = -Double.infinity
    private var permissionRetry = -Double.infinity
    private var prompting = false
    var needsSpotifyPermission: Bool { permissionRetry > now }
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    nonisolated private static let spotifyID = "com.spotify.client"

    func begin() {
        guard playerObserver == nil else { return }
        let distributed = DistributedNotificationCenter.default()
        playerObserver = distributed.addObserver(
            forName: .init("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated { self?.playerChanged(note.userInfo) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            appObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == Self.spotifyID else { return }
                MainActor.assumeIsolated { self?.resetPlayer() }
            })
        }
        appObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetPlayer() }
        })
        resetPlayer()
    }

    func end() {
        if let playerObserver { DistributedNotificationCenter.default().removeObserver(playerObserver) }
        playerObserver = nil
        for observer in appObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        appObservers.removeAll()
        revision = UUID()
        reading?.cancel()
        reading = nil
        playback = "unknown"
        clock = nil
        lastViewer = -.infinity
        nextStateRead = -.infinity
        permissionRetry = -.infinity
    }

    // The sleeping dashboard needs only playback state. Spotify's notifications
    // keep it current; ask the player once when an iPad reconnects or the Mac wakes.
    func playbackForViewer() async -> String {
        guard playerObserver != nil else { return playback }
        if now - lastViewer > 8 { invalidatePlaybackClock() }
        lastViewer = now
        if now >= nextStateRead {
            if let reading { await reading.value }
            refreshIfNeeded(full: false)
            if let reading { await reading.value }
        }
        return playback
    }

    var lyricClock: [String: Any]? {
        guard playerObserver != nil else { return nil }
        refreshIfNeeded()
        return currentClock
    }

    private var currentClock: [String: Any]? {
        guard let clock, now - clock.measured < (clock.playing ? 12 : 36) else { return nil }
        return clock.payload(at: now)
    }

    func clockForViewer() async -> [String: Any]? {
        if let stamp = lyricClock { return stamp }
        // A cold, resumed or changed track should reach the first response.
        if let reading { await reading.value }
        if currentClock == nil, now >= nextRead, now >= permissionRetry {
            refreshIfNeeded()
            if let reading { await reading.value }
        }
        return currentClock
    }

    func invalidatePlaybackClock() {
        revision = UUID()
        clock = nil
        nextRead = -.infinity
        nextStateRead = -.infinity
    }

    private func resetPlayer() {
        invalidatePlaybackClock()
        playback = "unknown"
        permissionRetry = -.infinity
    }

    private func playerChanged(_ info: [AnyHashable: Any]?) {
        guard let state = (info?["Player State"] as? String)?.lowercased(),
              ["playing", "paused", "stopped"].contains(state) else { return }
        // A seek may arrive without a position. The next actual lyrics viewer
        // asks for a new anchor; notifications never initiate a read themselves.
        invalidatePlaybackClock()
        playback = state
        nextStateRead = .infinity
    }

    private var spotifyPID: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.spotifyID)
            .first(where: { !$0.isTerminated })?.processIdentifier
    }

    func authorizeSpotify() async {
        guard !prompting else { return }
        begin()
        guard let pid = spotifyPID else { playback = "stopped"; return }
        prompting = true
        defer { prompting = false }
        _ = await Task.detached(priority: .userInitiated) {
            let reader = SpotifyReader(pid)
            if reader.permission(prompt: false) == errAEEventWouldRequireUserConsent {
                _ = reader.permission(prompt: true)
            }
        }.value
        guard playerObserver != nil else { return }
        // Let any earlier noninteractive check finish before using the new grant.
        await reading?.value
        permissionRetry = -.infinity
        nextRead = -.infinity
        refreshIfNeeded()
        await reading?.value
    }

    func spotifyTransport(_ action: SpotifyTransport) async -> String {
        guard let pid = spotifyPID else { return "spotifyOffline" }
        let result = await Task.detached(priority: .userInitiated) {
            SpotifyReader(pid).transport(action)
        }.value
        if result == "ok" { invalidatePlaybackClock() }
        return result
    }

    func seek(trackID: String, to seconds: Double) async -> String {
        guard let pid = spotifyPID else { return "spotifyOffline" }
        guard let track = clock?.track, track.id == trackID,
              seconds.isFinite, (0...track.duration).contains(seconds) else { return "trackChanged" }
        let result = await Task.detached(priority: .userInitiated) {
            SpotifyReader(pid).seek(trackID: trackID, to: seconds)
        }.value
        if result == "ok" { invalidatePlaybackClock() }
        return result
    }

    private func refreshIfNeeded(full: Bool = true) {
        guard playerObserver != nil, reading == nil, now >= permissionRetry,
              now >= (full ? nextRead : nextStateRead) else { return }
        if full { nextRead = now + (playback == "paused" ? 30 : 6) }
        else { nextStateRead = now + 6 }
        guard let pid = spotifyPID else {
            playback = "stopped"
            clock = nil
            nextRead = now + 60
            nextStateRead = .infinity
            return
        }
        let ticket = revision, previous = clock?.track
        reading = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                SpotifyReader(pid).read(full: full, previous: previous)
            }.value
            guard let self, !Task.isCancelled else { return }
            reading = nil
            guard playerObserver != nil else { return }
            // A track change during the read invalidates all its fields. The next
            // foreground request will obtain the new track's position.
            guard revision == ticket else { return }
            switch result {
            case .unauthorized:
                clock = nil
                permissionRetry = now + 60
            case .noClock(let state):
                clock = nil
                if let state {
                    playback = state
                    nextStateRead = .infinity
                } else { nextStateRead = now + 6 }
            case .sample(let sample):
                playback = sample.playing ? "playing" : "paused"
                nextStateRead = .infinity
                clock = sample
            }
        }
    }

    var canAdjustVolume: Bool { DeckVolume.current() != nil }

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
        default: return false
        }
    }
}

enum SpotifyTransport: String {
    case playpause, previous, next

    var eventID: AEEventID {
        switch self {
        case .playpause: return 0x506C5073 // PlPs
        case .previous: return 0x50726576 // Prev
        case .next: return 0x4E657874     // Next
        }
    }
}

private struct SpotifyTrack {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: Double
}

private struct SpotifyClock {
    let track: SpotifyTrack
    let position: Double
    let measured: Double
    let playing: Bool

    func payload(at now: Double) -> [String: Any] {
        let elapsed = playing ? max(0, now - measured) : 0
        return ["trackID": track.id, "title": track.title, "artist": track.artist, "album": track.album,
                "duration": track.duration, "position": min(track.duration, position + elapsed), "playing": playing]
    }
}

private enum SpotifyReading {
    case unauthorized
    case noClock(String?)
    case sample(SpotifyClock)
}

// Property codes are from Spotify.app's bundled Spotify.sdef. PID addressing
// keeps a late read from relaunching Spotify if it quits mid-request.
private final class SpotifyReader {
    private let target: NSAppleEventDescriptor
    private var readStatus: OSStatus = noErr
    init(_ pid: pid_t) { target = NSAppleEventDescriptor(processIdentifier: pid) }

    func permission(prompt: Bool, eventClass: AEEventClass = AEEventClass(kAECoreSuite),
                    eventID: AEEventID = AEEventID(kAEGetData)) -> OSStatus {
        AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, prompt)
    }

    func read(full: Bool, previous: SpotifyTrack?) -> SpotifyReading {
        let access = permission(prompt: false)
        guard access == noErr else { return readFailure(access) }
        readStatus = noErr
        let result = full ? sample(previous: previous) : .noClock(playerState())
        return readStatus == noErr ? result : readFailure(readStatus)
    }

    private func readFailure(_ status: OSStatus) -> SpotifyReading {
        switch status {
        case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): return .unauthorized
        case OSStatus(procNotFound): return .noClock("stopped")
        default: return .noClock(nil)
        }
    }

    func transport(_ action: SpotifyTransport) -> String {
        let suite: AEEventClass = 0x73706679 // spfy
        let command = action.eventID
        let access = permission(prompt: false, eventClass: suite, eventID: command)
        guard access == noErr else { return transportResult(access) }
        let event = NSAppleEventDescriptor(eventClass: suite, eventID: command, targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        return sendControl(event)
    }

    func seek(trackID: String, to seconds: Double) -> String {
        let suite = AEEventClass(kAECoreSuite), command = AEEventID(kAESetData)
        let access = permission(prompt: false, eventClass: suite, eventID: command)
        guard access == noErr else { return transportResult(access) }
        guard let current = property("pTrk", of: .null()),
              get("ID  ", of: current)?.stringValue == trackID else { return "trackChanged" }
        guard let position = property("pPos", of: .null()) else { return "spotifyUnavailable" }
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
        case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): return "spotifyPermission"
        case OSStatus(procNotFound): return "spotifyOffline"
        default: return "spotifyUnavailable"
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

    func sample(previous: SpotifyTrack?) -> SpotifyReading {
        guard let state = playerState() else { return .noClock(nil) }
        guard state != "stopped" else { return .noClock(state) }
        let playing = state == "playing"
        guard let current = property("pTrk", of: .null()),
              let id = get("ID  ", of: current)?.stringValue, !id.isEmpty else { return .noClock(state) }
        let track: SpotifyTrack
        if let previous, previous.id == id {
            track = previous
        } else {
            guard let title = get("pnam", of: current)?.stringValue, !title.isEmpty,
                  let artist = get("pArt", of: current)?.stringValue,
                  let album = get("pAlb", of: current)?.stringValue,
                  let milliseconds = get("pDur", of: current)?.coerce(toDescriptorType: typeIEEE64BitFloatingPoint)?.doubleValue,
                  milliseconds.isFinite, milliseconds > 0 else { return .noClock(state) }
            // Spotify desktop exposes track.duration in milliseconds and player.position in seconds.
            track = SpotifyTrack(id: id, title: title, artist: artist, album: album, duration: milliseconds / 1000)
        }
        guard let position = get("pPos")?.coerce(toDescriptorType: typeIEEE64BitFloatingPoint)?.doubleValue,
              position.isFinite, position >= 0 else { return .noClock(state) }
        let measured = ProcessInfo.processInfo.systemUptime
        guard get("ID  ", of: current)?.stringValue == id else { return .noClock(state) }
        return .sample(.init(track: track, position: position, measured: measured, playing: playing))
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

    func adjust(by step: Float32) -> Bool {
        guard Self.outputDevice() == device else { return false }
        var updated = min(1, max(0, value + step))
        if updated == value { return true }
        var target = address
        return AudioObjectSetPropertyData(device, &target, 0, nil, UInt32(MemoryLayout.size(ofValue: updated)),
                                          &updated) == noErr
    }
}
