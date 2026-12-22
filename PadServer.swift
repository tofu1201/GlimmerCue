import AppKit
import Foundation
import Darwin
import Network
import Security

struct PadAddress: Identifiable, Equatable, Codable {
    let name: String
    let ip: String
    let mask: UInt32
    var id: String { ip }

    static func localLinks() -> [Self] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var links: [Self] = []
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = item.pointee
            let name = String(cString: interface.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  interface.ifa_flags & UInt32(IFF_UP) != 0,
                  let addr = interface.ifa_addr, addr.pointee.sa_family == AF_INET,
                  let mask = interface.ifa_netmask else { continue }
            let v4 = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            let ip = String(cString: inet_ntoa(v4))
            let bytes = ip.split(separator: ".").compactMap { Int($0) }
            guard bytes.count == 4, bytes[0] == 10 || (bytes[0] == 192 && bytes[1] == 168)
                    || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                    || (bytes[0] == 169 && bytes[1] == 254) else { continue }
            let netmask = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            guard netmask != 0 else { continue }
            links.append(Self(name: name, ip: ip, mask: netmask))
        }
        return links.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func allows(_ peer: String) -> Bool {
        var other = in_addr()
        guard inet_pton(AF_INET, peer, &other) == 1 else { return false }
        return other.s_addr & mask == inet_addr(ip) & mask
    }
}

struct PadResponse {
    static func json(_ value: [String: Any], status: Int = 200) -> Self {
        guard let data = try? JSONSerialization.data(withJSONObject: value) else { return PadResponse(409) }
        return PadResponse(status, "application/json", data)
    }

    let status: Int
    let type: String
    let data: Data
    init(_ status: Int, _ type: String = "text/plain", _ data: Data = Data()) {
        self.status = status
        self.type = type
        self.data = data
    }
}

@MainActor
final class PadServer: ObservableObject {
    @Published private(set) var url: URL?
    @Published private(set) var running = false
    @Published private(set) var message = ""
    @Published private(set) var contacted = false
    @Published private(set) var passcode: PairingPasscode?
    private var passcodeExpiry: Task<Void, Never>?
    private var listener: NWListener?
    private var clients: [UUID: NWConnection] = [:]
    // nil marks a connection that used the pairing link itself.
    private var clientDevices: [UUID: UUID?] = [:]
    private var seen: [UUID: Date] = [:]
    private(set) var linkSeen = Date.distantPast
    @Published private(set) var devices: [PadDevice] = []
    private struct StreamClient {
        var sending = true
        var lastSequence: UInt64?
    }
    private var streams: [UUID: StreamClient] = [:]
    private var frameSequence: UInt64 = 0
    private var latestJPEG: Data?
    private var latestPacket: Data?
    private var token = ""
    private var address: PadAddress?
    private var generation = UUID()
    private var actionBusy = false
    private var groupRequests: Set<UUID> = []
    private var lastAction = Date.distantPast
    var handle: ((String, String?) async -> PadResponse)?
    var videoEnabled: (() -> Bool)?
    var onStreamAudienceChanged: ((Bool) -> Void)?

    private let pairingDirectory: URL
    private let availableLinks: () -> [PadAddress]
    private let networkID: (PadAddress) -> String?
    private var store: PadPairingStore?
    private var pairing: PadPairing?
    private var monitor: NWPathMonitor?
    private var localHostName: String?
    private var powerObservers: [NSObjectProtocol] = []
    private var recoverTask: Task<Void, Never>?
    private var retrySeconds = 1
    private var asleep = false
    private var manuallyConfirmed: PadAddress?

    init(pairingDirectory: URL = PadPairingStore.defaultDirectory,
         availableLinks: @escaping () -> [PadAddress] = PadAddress.localLinks,
         networkID: @escaping (PadAddress) -> String? = PadPairing.networkSignature) {
        self.pairingDirectory = pairingDirectory
        self.availableLinks = availableLinks
        self.networkID = networkID
    }

    // The address people can type by hand, without the secret in the link's fragment.
    var typedAddress: String? {
        guard let host = url?.host, let port = url?.port else { return nil }
        return "http://\(host):\(port)"
    }

    var numericAddress: String? {
        guard let ip = address?.ip, let port = url?.port else { return nil }
        return "http://\(ip):\(port)"
    }

    func offerPasscode() {
        guard running else { return }
        withdrawPasscode()
        passcode = PairingPasscode()
        passcodeExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(PairingPasscode.lifetime)) } catch { return }
            self?.withdrawPasscode()
        }
    }

    func withdrawPasscode() {
        passcodeExpiry?.cancel()
        passcodeExpiry = nil
        passcode = nil
    }

    func isActive(_ device: PadDevice, at now: Date = Date()) -> Bool { now.timeIntervalSince(lastSeen(device)) < 15 }
    func lastSeen(_ device: PadDevice) -> Date { max(device.lastSeen, seen[device.id] ?? .distantPast) }

    private func keep(_ changed: PadPairing) -> Bool {
        guard let store, (try? store.save(changed)) != nil else { return false }
        pairing = changed
        token = changed.key
        devices = changed.devices ?? []
        return true
    }

    @discardableResult
    func renameDevice(_ id: UUID, to raw: String) -> Bool {
        guard let name = PadDevice.cleanName(raw), var changed = pairing,
              let index = changed.devices?.firstIndex(where: { $0.id == id }) else { return false }
        changed.devices?[index].name = name
        return keep(changed)
    }

    // The link is replaced too, or a removed device could pair again with its old copy.
    @discardableResult
    func removeDevice(_ id: UUID) -> Bool {
        guard var changed = pairing, changed.devices?.contains(where: { $0.id == id }) == true else { return false }
        changed.devices?.removeAll { $0.id == id }
        guard (try? changed.replaceLinkKey()) != nil, keep(changed) else { return false }
        seen[id] = nil
        withdrawPasscode()
        if let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.fragment = changed.key
            self.url = parts.url
        }
        for (client, owner) in clientDevices where owner == nil || owner == id { close(client) }
        return true
    }

    private enum Caller { case link, device(UUID) }

    private func caller(_ authorization: String?) -> Caller? {
        guard let pairing, let authorization, authorization.hasPrefix("Bearer ") else { return nil }
        let key = String(authorization.dropFirst(7))
        guard key.utf8.count == 64 else { return nil }
        if key == pairing.key { return .link }
        let hash = PadDevice.hash(key)
        return pairing.devices?.first { $0.keyHash == hash }.map { .device($0.id) }
    }

    private func noteVisit(_ caller: Caller, from client: UUID) {
        let now = Date()
        switch caller {
        case .link:
            linkSeen = now
            clientDevices[client] = .some(nil)
        case .device(let id):
            seen[id] = now
            clientDevices[client] = id
            // Saving every poll would write to disk each second; an hour is close enough.
            if var changed = pairing, let index = changed.devices?.firstIndex(where: { $0.id == id }),
               now.timeIntervalSince(changed.devices![index].lastSeen) > 3600 {
                changed.devices![index].lastSeen = now
                _ = keep(changed)
            }
        }
    }

    private func register(_ fields: [String: String]) -> PadResponse {
        // Pairing again from the same browser keeps its entry instead of adding another.
        if case .device? = caller(fields["authorization"]), let key = fields["authorization"]?.dropFirst(7) {
            return .json(["key": String(key)])
        }
        guard var changed = pairing, let key = try? PadPairing.randomKey() else { return PadResponse(409) }
        let known = changed.devices ?? []
        guard known.count < PadDevice.limit else { return .json(["code": "tooManyDevices"], status: 409) }
        let name = PadDevice.suggestedName(kind: fields["x-device-kind"], homeScreen: fields["x-device-home"] == "1", existing: known.map(\.name))
        let now = Date()
        changed.devices = known + [PadDevice(id: UUID(), name: name, keyHash: PadDevice.hash(key), paired: now, lastSeen: now)]
        guard keep(changed) else { return PadResponse(409) }
        contacted = true
        message = "已配對「\(name)」"
        return .json(["key": key])
    }

    private func pair(_ fields: [String: String]) -> PadResponse {
        if let link = fields["x-pair-link"] {
            guard link == token else { return PadResponse(401) }
            return register(fields)
        }
        let guess = fields["x-pair-code"]
        guard let guess, guess.utf8.count == 6, guess.utf8.allSatisfy({ (48...57).contains($0) }) else { return PadResponse(400) }
        guard var current = passcode else { return .json(["code": "noCode"], status: 409) }
        let outcome = current.attempt(guess)
        switch outcome {
        case .accepted:
            return register(fields)
        case .wrong(let remaining):
            passcode = current
            return .json(["code": "wrongCode", "remaining": remaining], status: 403)
        case .unavailable:
            withdrawPasscode()
            message = "代碼已失效，請重新產生。"
            return .json(["code": "noCode"], status: 409)
        }
    }

    func start(on link: PadAddress) {
        guard availableLinks().contains(link) else { message = "選取的區域網路已離線。"; return }
        do {
            let lease = try store ?? PadPairingStore(at: pairingDirectory)
            let old = try lease.read()
            let signature = networkID(link)
            let desired: PadPairing
            if let old, old.sameSubnet(link), old.networkID == signature,
               signature != nil || manuallyConfirmed == link {
                desired = old
            } else {
                let saved = UInt16(exactly: UserDefaults.standard.integer(forKey: "PadLastListeningPort"))
                let port = old?.port ?? saved.flatMap { $0 >= 1024 ? $0 : nil } ?? 49668
                desired = try PadPairing(link: link, networkID: signature, port: port)
                try lease.save(desired)
            }
            resetTransport()
            store = lease
            manuallyConfirmed = link
            activate(desired)
        } catch {
            message = "無法開啟本機配對資料。請確認其他 GlimmerCue視窗是否正提供分享。"
        }
    }

    @discardableResult
    func restore() -> Bool {
        if running { return true }
        // A first run should not create storage or enable a listener by itself.
        guard FileManager.default.fileExists(atPath: pairingDirectory.appendingPathComponent("pairing.json").path) else { return false }
        do {
            let lease = try PadPairingStore(at: pairingDirectory)
            guard let saved = try lease.read() else { return false }
            store = lease
            activate(saved)
            return true
        } catch {
            message = "無法恢復本機配對，請確認配對檔案與其他執行中的 GlimmerCue。"
            return false
        }
    }

    private func activate(_ saved: PadPairing) {
        pairing = saved
        running = true
        token = saved.key
        devices = saved.devices ?? []
        retrySeconds = 1
        if monitor == nil {
            let pathMonitor = NWPathMonitor()
            monitor = pathMonitor
            pathMonitor.pathUpdateHandler = { [weak self, weak pathMonitor] path in
                Task { @MainActor in
                    guard let self, let pathMonitor, self.monitor === pathMonitor, !self.asleep else { return }
                    if path.status == .unsatisfied {
                        self.manuallyConfirmed = nil
                        self.resetTransport()
                        self.message = "等待已配對的區域網路。"
                    } else {
                        self.reconcileNetwork()
                    }
                }
            }
            pathMonitor.start(queue: .global(qos: .utility))
            let nc = NSWorkspace.shared.notificationCenter
            powerObservers = [
                nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.suspendForSleep() }
                },
                nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.resumeAfterWake() }
                }
            ]
        }
        reconcileNetwork()
    }

    private func authorizedLink() -> PadAddress? {
        guard let saved = pairing else { return nil }
        for link in availableLinks() where saved.sameSubnet(link) {
            if let expected = saved.networkID {
                if networkID(link) == expected { return link }
            } else if manuallyConfirmed == link && networkID(link) == nil {
                return link
            }
        }
        return nil
    }

    func suspendForSleep() {
        asleep = true
        manuallyConfirmed = nil
        recoverTask?.cancel()
        recoverTask = nil
        resetTransport()
        message = "Mac 喚醒後會重新連接已配對的區域網路。"
    }

    func resumeAfterWake() {
        guard running else { return }
        asleep = false
        // Recreate the bound socket even if AppKit coalesced the preceding
        // sleep notification and DHCP assigned the identical address.
        resetTransport()
        reconcileNetwork()
    }

    func reconcileNetwork() {
        guard let pairing, !asleep else { return }
        guard let link = authorizedLink() else {
            manuallyConfirmed = nil
            if listener != nil { resetTransport() }
            message = pairing.networkID == nil ? "請重新確認要分享的區域網路。" : "等待已配對的區域網路。"
            retryLater()
            return
        }
        if listener != nil && address == link { return }
        resetTransport()
        guard let file = Bundle.main.url(forResource: "Pad", withExtension: "html"),
              let html = try? Data(contentsOf: file) else { message = "找不到 iPad 頁面。"; return }
        let params = NWParameters.tcp
        if let interface = monitor?.currentPath.availableInterfaces.first(where: { $0.name == link.name }) {
            params.requiredInterface = interface
        }
        params.requiredLocalEndpoint = .hostPort(host: .init(link.ip), port: NWEndpoint.Port(rawValue: pairing.port)!)
        let ticket = generation
        address = link
        do {
            let server = try NWListener(using: params)
            listener = server
            server.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.generation == ticket else { return }
                    switch state {
                    case .ready:
                        self.retrySeconds = 1
                        self.url = URL(string: "http://\(link.ip):\(pairing.port)/#\(self.token)")
                        if let name = PadPairing.localHostName() {
                            self.localHostName = name
                            Task { [weak self] in
                                let resolves = await Task.detached(priority: .utility) { PadPairing.resolves(name, to: link.ip) }.value
                                guard let self, generation == ticket, resolves else { return }
                                self.url = URL(string: "http://\(name):\(pairing.port)/#\(self.token)")
                            }
                        }
                        self.message = "等待裝置連線"
                    case .failed, .cancelled, .waiting:
                        self.resetTransport()
                        self.message = "正在原本的區域網路位址重試連線…"
                        self.retryLater()
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.generation == ticket, self.clients.count < 16,
                          case .hostPort(let host, _) = connection.endpoint,
                          case .ipv4(let peer) = host,
                          link.allows(String(peer.debugDescription.split(separator: "%")[0])) else {
                        connection.cancel(); return
                    }
                    guard self.authorizedLink() == link else {
                        connection.cancel()
                        self.reconcileNetwork()
                        return
                    }
                    self.accept(connection, html: html)
                }
            }
            server.start(queue: .main)
        } catch {
            resetTransport()
            message = "無法使用配對連接埠，將自動重試。"
            retryLater()
        }
    }

    private func retryLater() {
        guard running, !asleep, recoverTask == nil else { return }
        let delay = retrySeconds
        retrySeconds = min(30, retrySeconds * 2)
        recoverTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            recoverTask = nil
            reconcileNetwork()
        }
    }

    // Leave pairing enabled on disk when the process exits or is updated.
    func shutdown() {
        recoverTask?.cancel()
        recoverTask = nil
        monitor?.cancel()
        monitor = nil
        for observer in powerObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        powerObservers.removeAll()
        asleep = false
        manuallyConfirmed = nil
        withdrawPasscode()
        resetTransport()
        running = false
        pairing = nil
        devices = []
        seen.removeAll()
        linkSeen = .distantPast
        store = nil
        token = ""
        message = ""
    }

    // An explicit stop also invalidates the old iPad URL for future launches.
    func stop() {
        var failure = false
        do {
            if let store { try store.revoke() }
            else if FileManager.default.fileExists(atPath: pairingDirectory.appendingPathComponent("pairing.json").path) {
                try PadPairingStore(at: pairingDirectory).revoke()
            }
        } catch { failure = true }
        shutdown()
        if failure { message = "已停止本程序的分享；無法清除已存的配對。" }
    }

    private func resetTransport() {
        generation = UUID()
        let hadViewers = !streams.isEmpty
        streams.removeAll()
        if hadViewers { onStreamAudienceChanged?(false) }
        latestJPEG = nil
        latestPacket = nil
        listener?.cancel()
        listener = nil
        clients.values.forEach { $0.cancel() }
        clients.removeAll()
        clientDevices.removeAll()
        contacted = false
        actionBusy = false
        groupRequests.removeAll()
        url = nil
        address = nil
        localHostName = nil
    }

    private func accept(_ connection: NWConnection, html: Data) {
        let id = UUID()
        clients[id] = connection
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.streams[id] == nil, !self.groupRequests.contains(id) else { return }
            self.close(id)
        }
        receive(id, existing: Data(), html: html)
    }

    private func receive(_ id: UUID, existing: Data, html: Data) {
        guard let connection = clients[id] else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, eof, error in
            Task { @MainActor in
                guard let self, self.clients[id] != nil else { return }
                let buffer = existing + (data ?? Data())
                guard error == nil, buffer.count <= 16384 else { self.finish(id, PadResponse(400)); return }
                if let boundary = buffer.range(of: Data([13,10,13,10])) {
                    guard let headers = String(data: buffer[..<boundary.lowerBound], encoding: .utf8) else {
                        self.finish(id, PadResponse(400)); return
                    }
                    if let response = await self.route(id, headers: headers, html: html) {
                        self.finish(id, response)
                    }
                } else if eof { self.finish(id, PadResponse(400)) }
                else { self.receive(id, existing: buffer, html: html) }
            }
        }
    }

    private func route(_ id: UUID, headers: String, html: Data) async -> PadResponse? {
        let lines = headers.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count == 3, let url, let ip = address?.ip, let port = url.port else { return PadResponse(400) }
        var fields: [String:String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return PadResponse(400) }
            let key = line[..<colon].lowercased()
            guard fields[key] == nil else { return PadResponse(400) }
            fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let host = fields["host"]?.lowercased(),
              host == "\(ip):\(port)" || localHostName.map({ host == "\($0):\(port)" }) == true else { return PadResponse(403) }
        let method = String(first[0]), path = String(first[1])
        if method == "GET", ["/", "/obs", "/deck"].contains(path) { return PadResponse(200, "text/html; charset=utf-8", html) }
        if method == "GET", path == "/touch-icon.png" {
            guard let resource = Bundle.main.url(forResource: "TouchIcon", withExtension: "png"),
                  let icon = try? Data(contentsOf: resource) else { return PadResponse(404) }
            return PadResponse(200, "image/png", icon)
        }
        if method == "GET", path == "/night-street.js" {
            guard let resource = Bundle.main.url(forResource: "NightStreet", withExtension: "js"),
                  let js = try? Data(contentsOf: resource) else { return PadResponse(404) }
            return PadResponse(200, "text/javascript; charset=utf-8", js)
        }
        if method == "POST", path == "/pair" {
            guard fields["origin"]?.lowercased() == "http://\(host)", !token.isEmpty else { return PadResponse(403) }
            return pair(fields)
        }
        guard let caller = caller(fields["authorization"]) else { return PadResponse(401) }
        if let origin = fields["origin"], origin.lowercased() != "http://\(host)" { return PadResponse(403) }
        noteVisit(caller, from: id)
        if method == "GET", path == "/stream" {
            guard videoEnabled?() != false else { return PadResponse(409) }
            guard streams.count < 4 else { return PadResponse(503) }
            beginStream(id)
            return nil
        }
        guard let handle else { return PadResponse(409) }
        if method == "GET", ["/state", "/frame", "/playback", "/controls/obs", "/controls/obs/levels",
                             "/controls/discord", "/controls/audio", "/controls/favorites", "/controls/shortcut-icons", "/controls/awake"].contains(path) || path.hasPrefix("/lyrics?track=") {
            if !contacted { contacted = true; message = "控制板已連線" }
            return await handle(path, path == "/state" ? fields["x-lyrics-view"] : nil)
        }
        guard method == "POST", ["/action/mic", "/action/mic-reconnect", "/action/previous", "/action/next", "/action/playpause", "/action/seek", "/action/music-source",
                                 "/action/downloads", "/action/discord", "/action/obs", "/action/obs-show-recording",
                                 "/action/obs-record-start", "/action/obs-record-stop", "/action/obs-record-pause", "/action/obs-record-resume",
                                 "/action/obs-scene", "/action/obs-audio-mute", "/action/obs-audio-unmute", "/action/discord-deafen",
                                 "/action/pet-show", "/action/pet-hide", "/action/pet-pat", "/action/volume-down", "/action/volume-up",
                                 "/action/volume-mute", "/action/volume-unmute", "/action/volume-set", "/action/audio-output", "/action/display-sleep", "/action/send-text", "/action/open-link",
                                 "/action/open-favorite", "/action/open-group", "/action/awake-start", "/action/awake-stop"].contains(path)
        else { return PadResponse(404) }
        guard !actionBusy else { return PadResponse(409) }
        guard Date().timeIntervalSince(lastAction) > 0.3 else { return PadResponse(429) }
        actionBusy = true
        if path == "/action/open-group" { groupRequests.insert(id) }
        let current = generation
        lastAction = Date()
        defer {
            groupRequests.remove(id)
            if current == generation { actionBusy = false }
        }
        return await handle(path, path == "/action/mic" ? fields["x-mic-state"] : fields["x-control-state"])
    }

    func publishFrame(_ frame: Data?) {
        guard running else { return }
        guard let length = UInt32(exactly: frame?.count ?? 0), length <= 8 * 1024 * 1024 else { return }
        latestJPEG = frame
        latestPacket = nil
        frameSequence &+= 1
        for id in Array(streams.keys) { sendLatest(id) }
    }

    private func beginStream(_ id: UUID) {
        guard let connection = clients[id] else { return }
        if !contacted { contacted = true; message = "控制板已連線" }
        streams[id] = StreamClient()
        if streams.count == 1 { onStreamAudienceChanged?(true) }
        let header = ["HTTP/1.1 200 OK", "Content-Type: application/octet-stream",
                      "Cache-Control: no-store", "X-Content-Type-Options: nosniff",
                      "Connection: close", "", ""].joined(separator: "\r\n")
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            Task { @MainActor in self?.streamSendFinished(id, error: error) }
        })
        // No more request bytes are expected. A browser abort or TCP FIN releases its slot,
        // including when the capture has paused and the server is not writing.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            Task { @MainActor in self?.close(id) }
        }
    }

    private func sendLatest(_ id: UUID) {
        guard var client = streams[id], !client.sending, client.lastSequence != frameSequence,
              let connection = clients[id] else { return }
        client.sending = true
        client.lastSequence = frameSequence
        streams[id] = client
        if latestPacket == nil {
            var length = UInt32(latestJPEG?.count ?? 0).bigEndian
            var packet = withUnsafeBytes(of: &length) { Data($0) }
            if let latestJPEG { packet.append(latestJPEG) }
            latestPacket = packet
        }
        connection.send(content: latestPacket, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in self?.streamSendFinished(id, error: error) }
        })
    }

    private func streamSendFinished(_ id: UUID, error: NWError?) {
        guard streams[id] != nil else { return }
        if error != nil { close(id); return }
        streams[id]?.sending = false
        sendLatest(id)
    }

    private func close(_ id: UUID) {
        if streams.removeValue(forKey: id) != nil && streams.isEmpty { onStreamAudienceChanged?(false) }
        clientDevices.removeValue(forKey: id)
        clients.removeValue(forKey: id)?.cancel()
    }

    private func finish(_ id: UUID, _ response: PadResponse) {
        guard let connection = clients[id] else { return }
        let labels = [200:"OK", 204:"No Content", 400:"Bad Request", 401:"Unauthorized", 403:"Forbidden", 404:"Not Found", 409:"Conflict", 429:"Too Many Requests", 503:"Service Unavailable"]
        var headerLines = ["HTTP/1.1 \(response.status) \(labels[response.status] ?? "Error")", "Content-Type: \(response.type)",
                       "Content-Length: \(response.data.count)", "Cache-Control: no-store", "Referrer-Policy: same-origin",
                       "X-Content-Type-Options: nosniff", "X-Frame-Options: DENY",
                       "Content-Security-Policy: default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'; img-src blob: data: 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'",
                       "Connection: close"]
        if response.status == 429 { headerLines.append("Retry-After: 1") }
        let headers = (headerLines + ["", ""]).joined(separator: "\r\n")
        connection.send(content: Data(headers.utf8) + response.data, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(id) }
        })
    }
}
