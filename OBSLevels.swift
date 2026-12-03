import Foundation
import CryptoKit

actor OBSLevels {
    typealias Credentials = @MainActor @Sendable () throws -> (port: Int, password: String)

    private var socket: OBSMeterSocket?
    private var reader: Task<Void, Never>?
    private var idle: Task<Void, Never>?
    private var generation = UUID()
    private var retryAfter = -Double.infinity
    private var lastProgress = -Double.infinity
    private var latest: (time: Double, inputs: [Any])?
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func snapshot(credentials: @escaping Credentials) async -> [String: Any] {
        idle?.cancel()
        idle = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled else { return }
            stop()
        }
        let time = now
        // A connected OBS can stop delivering events without closing TCP.
        if reader != nil, time - lastProgress > 5 { disconnect() }
        if reader == nil, time >= retryAfter {
            let ticket = UUID()
            generation = ticket
            lastProgress = time
            reader = Task { await listen(credentials, ticket: ticket) }
        }
        guard let latest, time - latest.time <= 1 else {
            return ["status": reader == nil ? "unavailable" : "waiting", "inputs": []]
        }
        let inputs = latest.inputs.compactMap(Self.input)
        let valid = latest.inputs.isEmpty || !inputs.isEmpty
        return ["status": valid ? "ready" : "waiting", "inputs": inputs]
    }

    func stop() {
        idle?.cancel()
        idle = nil
        disconnect()
        retryAfter = -.infinity
    }

    private func disconnect() {
        generation = UUID()
        reader?.cancel()
        reader = nil
        socket?.close()
        socket = nil
        latest = nil
    }

    private func listen(_ credentials: Credentials, ticket: UUID) async {
        do {
            let config = try await credentials()
            guard generation == ticket else { return }
            let link = try OBSMeterSocket(port: config.port)
            socket = link
            try await link.subscribe(password: config.password)
            while generation == ticket {
                let event = try await link.receive(op: 5)
                guard generation == ticket else { return }
                guard event["eventType"] as? String == "InputVolumeMeters",
                      let payload = event["eventData"] as? [String: Any],
                      let inputs = payload["inputs"] as? [Any] else { continue }
                // Each event contains the entire meter set. Convert only the
                // most recent frame when a client actually polls for it.
                lastProgress = now
                latest = (lastProgress, inputs)
            }
        } catch {
            guard generation == ticket else { return }
            disconnect()
            retryAfter = now + 5
        }
    }

    private static func input(_ raw: Any) -> [String: Any]? {
        guard let row = raw as? [String: Any],
              let name = row["inputName"] as? String, !name.isEmpty,
              let meters = row["inputLevelsMul"] as? [[Any]], !meters.isEmpty else { return nil }
        var channels: [[String: Any]] = []
        for values in meters {
            guard values.count >= 2, let level = db(values[0]), let peak = db(values[1]) else { return nil }
            channels.append(["level": level, "peak": peak])
        }
        let id = (row["inputUuid"] as? String).flatMap { UUID(uuidString: $0)?.uuidString }
            ?? SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        return ["id": id, "name": name, "channels": channels]
    }

    private static func db(_ raw: Any) -> Any? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0 else { return nil }
        if value == 0 { return NSNull() }
        return 20 * log10(value)
    }
}

private final class OBSMeterSocket {
    private enum Failure: Error { case incompatible }
    private let session: URLSession
    private let socket: URLSessionWebSocketTask

    // A separate delegate keeps the session and its owner from retaining one another.
    private final class LoopbackOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    init(port: Int) throws {
        guard (1...65535).contains(port), let url = URL(string: "ws://127.0.0.1:\(port)/") else { throw Failure.incompatible }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 3
        session = URLSession(configuration: config, delegate: LoopbackOnly(), delegateQueue: nil)
        socket = session.webSocketTask(with: url, protocols: ["obswebsocket.json"])
        socket.maximumMessageSize = 512 * 1024
        socket.resume()
    }

    func close() {
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func receive(op: Int) async throws -> [String: Any] {
        let bytes: Data
        switch try await socket.receive() {
        case .string(let text): bytes = Data(text.utf8)
        case .data(let data): bytes = data
        @unknown default: throw Failure.incompatible
        }
        guard let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              envelope["op"] as? Int == op, let data = envelope["d"] as? [String: Any] else { throw Failure.incompatible }
        return data
    }

    func subscribe(password: String) async throws {
        let hello = try await receive(op: 0)
        guard let version = hello["rpcVersion"] as? Int, version >= 1 else { throw Failure.incompatible }
        var identify: [String: Any] = ["rpcVersion": 1, "eventSubscriptions": 1 << 16]
        if let auth = hello["authentication"] {
            guard let parameters = auth as? [String: String], let salt = parameters["salt"],
                  let challenge = parameters["challenge"], !password.isEmpty else { throw Failure.incompatible }
            let secret = Data(SHA256.hash(data: Data((password + salt).utf8))).base64EncodedString()
            identify["authentication"] = Data(SHA256.hash(data: Data((secret + challenge).utf8))).base64EncodedString()
        }
        let message = try JSONSerialization.data(withJSONObject: ["op": 1, "d": identify])
        try await socket.send(.string(String(decoding: message, as: UTF8.self)))
        let answer = try await receive(op: 2)
        guard answer["negotiatedRpcVersion"] as? Int == 1 else { throw Failure.incompatible }
    }
}
