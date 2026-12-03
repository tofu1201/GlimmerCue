import Foundation
import AppKit
import CryptoKit
import Security
import LocalAuthentication

@MainActor
final class OBSControls {
    enum Source: String { case automatic, local, manual }
    private let defaults: UserDefaults
    private static let preferenceKey = "OBSWebSocketConnection"
    private var preference: [String: Any] { defaults.dictionary(forKey: Self.preferenceKey) ?? [:] }
    var source: Source { (preference["source"] as? String).flatMap(Source.init(rawValue:)) ?? .local }
    var savedPort: Int { preference["port"] as? Int ?? 4455 }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    private var recordingOutput = OBSRecordingOutput()
    private var connection: OBSConnection?
    private var refresh: Task<[String: Any], Never>?
    private var performing = false
    private let accessibility = OBSAccessibility()
    private var levels = OBSLevels()
    private var axPress: Task<Bool, Never>?
    private var nextSocketProbe = -Double.infinity
    private var socketStatus = "offline"
    private var idle: Task<Void, Never>?
    private var generation = UUID()
    private var nextRefresh = -Double.infinity
    private var latest = OBSControls.empty("offline")
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private static func empty(_ status: String) -> [String: Any] {
        ["status": status, "record": "unknown", "actions": [String](), "scenes": [[String: Any]]()]
    }

    func saveManual(port: Int, password: String) throws {
        guard (1...65535).contains(port) else { throw OBSError.incompatible }
        if password.isEmpty {
            if preference["hasPassword"] as? Bool == true { try OBSKeychain.remove() }
        } else {
            try OBSKeychain.save(password)
        }
        stop()
        defaults.set(["source": Source.manual.rawValue, "port": port, "hasPassword": !password.isEmpty], forKey: Self.preferenceKey)
    }

    func useOBSSettings() throws {
        if preference["hasPassword"] as? Bool == true { try OBSKeychain.remove() }
        stop()
        defaults.set(["source": Source.local.rawValue], forKey: Self.preferenceKey)
    }

    func forget() throws {
        if preference["hasPassword"] as? Bool == true { try OBSKeychain.remove() }
        stop()
        defaults.set(["source": Source.automatic.rawValue], forKey: Self.preferenceKey)
    }

    func levelSnapshot() async -> [String: Any] {
        return await levels.snapshot(credentials: { [weak self] in
            guard let self, !NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio").isEmpty
                else { throw OBSError.forgotten }
            return try self.loopbackCredentials()
        })
    }

    func stop() {
        recordingOutput = OBSRecordingOutput()
        let priorLevels = levels
        levels = OBSLevels()
        Task { await priorLevels.stop() }
        generation = UUID()
        refresh?.cancel()
        refresh = nil
        performing = false
        axPress?.cancel()
        axPress = nil
        nextSocketProbe = -.infinity
        socketStatus = "offline"
        idle?.cancel()
        idle = nil
        connection?.close()
        connection = nil
        nextRefresh = -.infinity
        latest = Self.empty("offline")
    }

    func snapshot() async -> [String: Any] {
        if let refresh { return await refresh.value }
        guard !performing, now >= nextRefresh else { return latest }
        let ticket = generation
        let task = Task { () -> [String: Any] in
            guard generation == ticket, !Task.isCancelled else { return Self.empty("offline") }
            if now >= nextSocketProbe {
                do {
                    let link = try await open()
                    let view = try await link.inspect()
                    guard generation == ticket else { return Self.empty("offline") }
                    latest = view.json
                    nextRefresh = now + 1.5
                    socketStatus = "ready"
                    closeWhenIdle()
                } catch {
                    guard generation == ticket else { return Self.empty("offline") }
                    failed(error)
                }
            }
            if socketStatus != "ready" {
                let fallback = await accessibility.snapshot()
                guard generation == ticket else { return Self.empty("offline") }
                latest = fallback ?? Self.empty(socketStatus)
                latest["websocketStatus"] = socketStatus
                nextRefresh = now + 2
            }
            if generation == ticket { refresh = nil }
            return latest
        }
        refresh = task
        return await task.value
    }

    func perform(_ action: String, expected: String?) async -> Bool {
        guard !performing, let expected, ["obs-record-start", "obs-record-stop", "obs-record-pause",
                                          "obs-record-resume", "obs-scene", "obs-audio-mute", "obs-audio-unmute", "obs-show-recording"].contains(action) else { return false }
        let ticket = generation
        performing = true
        defer {
            if generation == ticket {
                performing = false
                if connection != nil { closeWhenIdle() }
            }
        }
        if let refresh { _ = await refresh.value }
        guard generation == ticket, latest["status"] as? String == "ready" else { return false }
        if latest["transport"] as? String == "accessibility" {
            guard action != "obs-show-recording" else { return false }
            let work = Task { await accessibility.perform(action, expected: expected) }
            axPress = work
            let success = await work.value
            guard generation == ticket else { return false }
            axPress = nil
            nextRefresh = -.infinity
            return success
        }
        do {
            let link = try await open()
            let before = try await link.inspect()
            guard generation == ticket else { return false }
            latest = before.json
            closeWhenIdle()
            guard before.actions.contains(action) else { return false }
            if action == "obs-show-recording" {
                return try await link.showRecording { self.generation == ticket }
            }
            if action == "obs-audio-mute" || action == "obs-audio-unmute" {
                let ok = try await link.setMute(id: expected, muted: action == "obs-audio-mute")
                guard generation == ticket else { return false }
                nextRefresh = -.infinity
                return ok
            }
            let target: String
            switch action {
            case "obs-scene":
                guard let scene = before.scenes.first(where: { $0.id == expected && !$0.active }) else { return false }
                _ = try await link.request("SetCurrentProgramScene", ["sceneName": scene.name])
                target = scene.id
            default:
                guard expected == before.record, let operation = OBSState.recordActions[action] else { return false }
                _ = try await link.request(operation.request)
                target = operation.target
            }
            // Acknowledgement may precede the output transition. Only reads are
            // repeated here; a recording or scene command is never replayed.
            for delay in [0, 120, 350, 650] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                guard generation == ticket else { return false }
                let after = try await link.inspect()
                guard generation == ticket else { return false }
                latest = after.json
                nextRefresh = now + 1
                let done = action == "obs-scene" ? after.scenes.contains { $0.id == target && $0.active } : after.record == target
                if done { return true }
            }
            return false
        } catch OBSError.refused {
            nextRefresh = -.infinity
            return false
        } catch {
            if generation == ticket { failed(error) }
            return false
        }
    }

    private func open() async throws -> OBSConnection {
        idle?.cancel()
        if let connection { return connection }
        let (port, password) = try loopbackCredentials()
        let new = OBSConnection(port: port, output: recordingOutput)
        connection = new
        try await new.identify(password: password)
        return new
    }

    func loopbackCredentials() throws -> (port: Int, password: String) {
        var port = savedPort
        var password = ""
        switch source {
        case .local:
            let local = try OBSLocalSettings.load()
            port = local.port
            if local.authRequired { password = local.password ?? "" }
            if port != savedPort { defaults.set(["source": Source.local.rawValue, "port": port], forKey: Self.preferenceKey) }
        case .manual:
            if preference["hasPassword"] as? Bool == true { password = try OBSKeychain.read() }
        case .automatic: throw OBSError.forgotten
        }
        guard (1...65535).contains(port) else { throw OBSError.incompatible }
        return (port, password)
    }

    private func closeWhenIdle() {
        idle?.cancel()
        idle = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, !performing, refresh == nil else { return }
            connection?.close()
            connection = nil
            nextRefresh = -.infinity
        }
    }

    private func failed(_ error: Error) {
        // OBS v5 closes the socket with 4009 after a refused Identify.
        let auth = (error as? OBSError) == .password || connection?.closeCode == 4009 || error is OBSKeychain.Failure
        let disabled = (error as? OBSLocalSettings.Issue) == .disabled
        let status = (error as? OBSError) == .forgotten ? "offline" : disabled ? "disabled" : auth ? "permission" : ((error as? OBSError) == .incompatible ? "unavailable" : "offline")
        latest = Self.empty(status)
        socketStatus = status
        nextSocketProbe = now + (auth ? 60 : 20)
        nextRefresh = now + 2
        connection?.close()
        connection = nil
    }
}

private enum OBSError: Error { case password, incompatible, refused, forgotten }
private struct OBSScene {
    let id: String
    let name: String
    let active: Bool
}

private struct OBSInput {
    let id: String
    let name: String
    let uuid: String?
    var parameters: [String: Any] { uuid.map { ["inputUuid": $0] } ?? ["inputName": name] }
}

private struct OBSAudio {
    var input: OBSInput
    var muted: Bool
    var db: Double?
    var json: [String: Any] {
        var value: [String: Any] = ["id": input.id, "name": input.name, "muted": muted, "canMute": input.uuid != nil]
        if let db { value["db"] = db }
        return value
    }
}

private struct OBSState {
    let record: String
    let scenes: [OBSScene]
    let supported: Set<String>
    let elapsedMs: Int?
    let metrics: [String: Any]
    let audio: [OBSAudio]
    let canShowRecording: Bool
    static let recordActions = [
        "obs-record-start": (request: "StartRecord", from: ["idle"], target: "recording"),
        "obs-record-stop": (request: "StopRecord", from: ["recording","paused"], target: "idle"),
        "obs-record-pause": (request: "PauseRecord", from: ["recording"], target: "paused"),
        "obs-record-resume": (request: "ResumeRecord", from: ["paused"], target: "recording")
    ]
    var actions: [String] {
        var result = Self.recordActions.keys.sorted().filter { key in
            guard let command = Self.recordActions[key] else { return false }
            return command.from.contains(record) && supported.contains(command.request)
        }
        if canShowRecording { result.append("obs-show-recording") }
        if supported.contains("SetCurrentProgramScene"), scenes.contains(where: { !$0.active }) { result.append("obs-scene") }
        if supported.contains("SetInputMute") {
            if audio.contains(where: { $0.input.uuid != nil && !$0.muted }) { result.append("obs-audio-mute") }
            if audio.contains(where: { $0.input.uuid != nil && $0.muted }) { result.append("obs-audio-unmute") }
        }
        return result
    }
    var json: [String: Any] {
        var value = metrics
        value["status"] = "ready"
        value["record"] = record
        value["transport"] = "websocket"
        value["actions"] = actions
        value["scenes"] = scenes.map { ["id": $0.id, "name": $0.name, "active": $0.active] as [String: Any] }
        value["audio"] = audio.map(\.json)
        if let elapsedMs { value["elapsedMs"] = elapsedMs }
        return value
    }
}

private final class OBSRecordingOutput {
    var recorder: NSRunningApplication?
    var path: String?

    static func localURL(_ path: String?, directory: Bool) -> URL? {
        guard let path, path.hasPrefix("/"), !path.hasPrefix("//"), !path.utf8.contains(0) else { return nil }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isDirectoryKey, .isRegularFileKey, .isPackageKey]),
              values.volumeIsLocal == true, values.isPackage != true,
              (directory ? values.isDirectory : values.isRegularFile) == true else { return nil }
        return url
    }

    // A loopback port can also be an SSH tunnel. Only accept a recording location
    // when the local OBS process itself owns the TCP listener.
    static func ownsListener(pid: pid_t, port: Int) -> Bool {
        let size = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed)/size + 16)
        let capacity = Int32(fds.count * size)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, capacity)
        guard filled > 0 else { return false }
        for fd in fds.prefix(Int(filled)/size) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let bytes = Int32(MemoryLayout<socket_fdinfo>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, bytes) == bytes,
                  info.psi.soi_kind == SOCKINFO_TCP, info.psi.soi_protocol == IPPROTO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            let address = tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr
            let boundPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            if tcp.tcpsi_state == TSI_S_LISTEN, boundPort == port, tcp.tcpsi_ini.insi_vflag & UInt8(INI_IPV4) != 0,
               address == INADDR_ANY || address == inet_addr("127.0.0.1") { return true }
        }
        return false
    }
}

private final class NoOBSRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
private final class OBSConnection {
    private let output: OBSRecordingOutput
    private let localRecorder: NSRunningApplication?
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private var supported: Set<String> = []
    private var nextMetrics = -Double.infinity
    private var nextList = -Double.infinity
    private var metrics: [String: Any] = [:]
    private var inputs: [OBSInput] = []
    private var audio: [String: OBSAudio] = [:]
    private var nonAudio: Set<String> = []
    private var scanIndex = 0
    var closeCode: Int { socket.closeCode.rawValue }

    init(port: Int, output: OBSRecordingOutput) {
        self.output = output
        localRecorder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio")
            .first { OBSRecordingOutput.ownsListener(pid: $0.processIdentifier, port: port) }
        if output.recorder?.processIdentifier != localRecorder?.processIdentifier || output.recorder?.isTerminated == true {
            output.path = nil
        }
        output.recorder = localRecorder
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                           "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 3
        session = URLSession(configuration: config, delegate: NoOBSRedirect(), delegateQueue: nil)
        socket = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/")!, protocols: ["obswebsocket.json"])
        socket.maximumMessageSize = 512 * 1024
        socket.resume()
    }

    func close() {
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    private func timeout() -> Task<Void, Never> {
        let socket = socket
        return Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func send(_ op: Int, _ data: [String: Any]) async throws {
        let bytes = try JSONSerialization.data(withJSONObject: ["op": op, "d": data])
        try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
    }

    private func receive(_ op: Int) async throws -> [String: Any] {
        while true {
            let message = try await socket.receive()
            let bytes: Data
            switch message {
            case .string(let text): bytes = Data(text.utf8)
            case .data(let data): bytes = data
            @unknown default: throw OBSError.incompatible
            }
            guard let json = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let opcode = json["op"] as? Int, let data = json["d"] as? [String: Any] else { throw OBSError.incompatible }
            if opcode == op { return data }
            guard opcode == 5 else { throw OBSError.incompatible }
            if localRecorder?.isTerminated == false, data["eventType"] as? String == "RecordStateChanged",
               let event = data["eventData"] as? [String: Any],
               event["outputState"] as? String == "OBS_WEBSOCKET_OUTPUT_STOPPED" {
                output.path = event["outputPath"] as? String
            }
        }
    }

    func identify(password: String) async throws {
        let limit = timeout()
        defer { limit.cancel() }
        let hello = try await receive(0)
        guard let rpcVersion = hello["rpcVersion"] as? Int, rpcVersion >= 1 else { throw OBSError.incompatible }
        var identify: [String: Any] = ["rpcVersion": 1, "eventSubscriptions": localRecorder == nil ? 0 : (1 << 6)]
        if let auth = hello["authentication"] {
            guard let parameters = auth as? [String: String], let salt = parameters["salt"], let challenge = parameters["challenge"] else {
                throw OBSError.incompatible
            }
            guard !password.isEmpty else { throw OBSError.password }
            let secret = Data(SHA256.hash(data: Data((password + salt).utf8))).base64EncodedString()
            identify["authentication"] = Data(SHA256.hash(data: Data((secret + challenge).utf8))).base64EncodedString()
        }
        try await send(1, identify)
        let identified = try await receive(2)
        guard identified["negotiatedRpcVersion"] as? Int == 1 else { throw OBSError.incompatible }
        let version = try await request("GetVersion")
        supported = Set(version["availableRequests"] as? [String] ?? [])
        guard supported.contains("GetRecordStatus"), supported.contains("GetSceneList") else { throw OBSError.incompatible }
    }

    func request(_ name: String, _ parameters: [String: Any] = [:]) async throws -> [String: Any] {
        let limit = timeout()
        defer { limit.cancel() }
        let id = UUID().uuidString
        try await send(6, ["requestType": name, "requestId": id, "requestData": parameters])
        let answer = try await receive(7)
        guard answer["requestId"] as? String == id, answer["requestType"] as? String == name,
              let status = answer["requestStatus"] as? [String: Any] else { throw OBSError.incompatible }
        guard status["result"] as? Bool == true else { throw OBSError.refused }
        let data = answer["responseData"] as? [String: Any] ?? [:]
        if name == "StopRecord", localRecorder?.isTerminated == false { output.path = data["outputPath"] as? String }
        if name == "StartRecord" { output.path = nil }
        return data
    }

    func showRecording(stillCurrent: () -> Bool) async throws -> Bool {
        guard let localRecorder, !localRecorder.isTerminated, stillCurrent() else { return false }
        if let file = OBSRecordingOutput.localURL(output.path, directory: false),
           NSWorkspace.shared.selectFile(file.path, inFileViewerRootedAtPath: file.deletingLastPathComponent().path) { return true }
        guard supported.contains("GetRecordDirectory") else { return false }
        let response = try await request("GetRecordDirectory")
        guard stillCurrent(), !localRecorder.isTerminated,
              let folder = OBSRecordingOutput.localURL(response["recordDirectory"] as? String, directory: true) else { return false }
        return NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
    }

    func inspect() async throws -> OBSState {
        let status = try await request("GetRecordStatus")
        let list = try await request("GetSceneList")
        guard let active = status["outputActive"] as? Bool, let paused = status["outputPaused"] as? Bool,
              let program = list["currentProgramSceneName"] as? String, let items = list["scenes"] as? [[String: Any]] else {
            throw OBSError.incompatible
        }
        let scenes = items.compactMap { item -> OBSScene? in
            guard let name = item["sceneName"] as? String, !name.isEmpty else { return nil }
            // Older v5 versions expose names only. Keep arbitrary scene names out of HTTP headers.
            let id = (item["sceneUuid"] as? String).flatMap(UUID.init(uuidString:))?.uuidString ??
                SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
            return OBSScene(id: id, name: name, active: program == name)
        }
        try await updateMixerAndStats()
        let elapsed = (status["outputDuration"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
        return OBSState(record: active ? (paused ? "paused" : "recording") : "idle", scenes: scenes, supported: supported,
                        elapsedMs: elapsed, metrics: metrics, audio: inputs.compactMap { audio[$0.id] },
                        canShowRecording: localRecorder?.isTerminated == false && (output.path != nil || supported.contains("GetRecordDirectory")))
    }

    private func updateMixerAndStats() async throws {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextMetrics else { return }
        nextMetrics = now + 5
        if supported.contains("GetStats") {
            metrics = [:]
            do {
                let result = try await request("GetStats")
                if let fps = result["activeFps"] as? Double, fps.isFinite && fps >= 0 { metrics["fps"] = fps }
                if let skipped = result["renderSkippedFrames"] as? Int, skipped >= 0 { metrics["renderSkippedFrames"] = skipped }
            } catch OBSError.refused {}
        }
        guard supported.contains("GetInputList"), supported.contains("GetInputMute") else { return }
        if now >= nextList {
            nextList = now + 25
            let result: [String: Any]
            do { result = try await request("GetInputList") } catch OBSError.refused { return }
            inputs = (result["inputs"] as? [[String: Any]] ?? []).compactMap { row in
                guard let name = row["inputName"] as? String, !name.isEmpty else { return nil }
                let uuid = (row["inputUuid"] as? String).flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
                let id = uuid?.uppercased() ?? SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
                return OBSInput(id: id, name: name, uuid: uuid)
            }
            let ids = Set(inputs.map(\.id))
            audio = audio.filter { ids.contains($0.key) }
            nonAudio.formIntersection(ids)
        }
        let candidates = inputs.filter { !nonAudio.contains($0.id) }
        guard !candidates.isEmpty else { return }
        // Use one bounded OBS v5 serial-realtime batch. Large collections cycle
        // through subsequent samples; video-only inputs cost no further probes.
        let count = min(candidates.count, 8)
        let selection = (0..<count).map { candidates[(scanIndex + $0) % candidates.count] }
        scanIndex = (scanIndex + count) % candidates.count
        var reads: [[String: Any]] = []
        let volume = supported.contains("GetInputVolume")
        for input in selection {
            reads.append(["requestType": "GetInputMute", "requestData": input.parameters])
            if volume { reads.append(["requestType": "GetInputVolume", "requestData": input.parameters]) }
        }
        let limit = timeout()
        defer { limit.cancel() }
        let id = UUID().uuidString
        try await send(8, ["requestId": id, "executionType": 0, "haltOnFailure": false, "requests": reads])
        let reply = try await receive(9)
        guard reply["requestId"] as? String == id, let results = reply["results"] as? [[String: Any]],
              results.count == reads.count else { throw OBSError.incompatible }
        for (index, input) in selection.enumerated() {
            let offset = volume ? index * 2 : index
            let result = results[offset]
            guard result["requestType"] as? String == "GetInputMute" else { throw OBSError.incompatible }
            let status = result["requestStatus"] as? [String: Any]
            guard status?["result"] as? Bool == true, let data = result["responseData"] as? [String: Any],
                  let muted = data["inputMuted"] as? Bool else {
                audio[input.id] = nil
                if status?["code"] as? Int == 604 { nonAudio.insert(input.id) }
                continue
            }
            var db: Double?
            if volume {
                let level = results[offset + 1]
                guard level["requestType"] as? String == "GetInputVolume" else { throw OBSError.incompatible }
                if let value = (level["responseData"] as? [String: Any])?["inputVolumeDb"] as? Double, value.isFinite { db = value }
            }
            audio[input.id] = OBSAudio(input: input, muted: muted, db: db)
        }
    }

    func setMute(id: String, muted: Bool) async throws -> Bool {
        guard supported.contains("SetInputMute"), var row = audio[id], let uuid = row.input.uuid else { return false }
        let identity = ["inputUuid": uuid]
        let prior = try await request("GetInputMute", identity)
        guard let wasMuted = prior["inputMuted"] as? Bool else { return false }
        row.muted = wasMuted
        audio[id] = row
        guard wasMuted != muted else { return false }
        _ = try await request("SetInputMute", ["inputUuid": uuid, "inputMuted": muted])
        let actual = try await request("GetInputMute", identity)
        guard let observed = actual["inputMuted"] as? Bool else { audio[id] = nil; return false }
        row.muted = observed
        audio[id] = row
        return observed == muted
    }
}

private struct OBSLocalSettings: Decodable {
    enum Issue: Error { case invalid, disabled }
    let enabled: Bool
    let port: Int
    let authRequired: Bool
    let password: String?
    enum CodingKeys: String, CodingKey {
        case enabled = "server_enabled", port = "server_port"
        case authRequired = "auth_required", password = "server_password"
    }

    static func load() throws -> Self {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        let file = support.appendingPathComponent("obs-studio/plugin_config/obs-websocket/config.json")
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Issue.invalid }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 65537), data.count <= 65536 else { throw Issue.invalid }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> Self {
        let config = try JSONDecoder().decode(Self.self, from: data)
        guard config.enabled else { throw Issue.disabled }
        guard (1...65535).contains(config.port), !config.authRequired || config.password?.isEmpty == false else {
            throw Issue.invalid
        }
        return config
    }
}

private enum OBSKeychain {
    struct Failure: Error {}
    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "local.tofu.MacHelper") + ".obs-websocket",
         kSecAttrAccount as String: "localhost"]
    }

    // The login keychain's default access list trusts the creating app. A
    // reconnect with a locked keychain or a mismatched signature fails quietly.
    private static var query: [String: Any] {
        var attributes = item
        let context = LAContext()
        context.interactionNotAllowed = true
        attributes[kSecUseAuthenticationContext as String] = context
        return attributes
    }

    static func read() throws -> String {
        var attributes = query
        attributes[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, let text = String(data: data, encoding: .utf8) else { throw Failure() }
        return text
    }

    static func save(_ password: String) throws {
        let data = Data(password.utf8)
        let change = [kSecValueData as String: data] as CFDictionary
        let result = SecItemUpdate(query as CFDictionary, change)
        if result == errSecSuccess { return }
        guard result == errSecItemNotFound else { throw Failure() }
        var attributes = item
        attributes[kSecValueData as String] = data
        attributes[kSecAttrLabel as String] = "GlimmerCue · OBS 本機連線"
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw Failure() }
    }

    static func remove() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw Failure() }
    }
}
