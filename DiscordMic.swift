import AppKit
@preconcurrency import ApplicationServices

private enum AudioControl {
    case microphone, headphones
    var active: String { self == .microphone ? "muted" : "on" }
    var inactive: String { self == .microphone ? "live" : "off" }
    func accepts(_ state: String) -> Bool { state == active || state == inactive }
}

enum DiscordMicSemantics {
    static func normalized(_ label: String) -> String {
        var value = label.folding(options: [.widthInsensitive, .caseInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Ignore only a recognized keyboard binding, never a user or channel qualifier.
        if let opening = value.lastIndex(of: "("), value.hasSuffix(")") {
            let chord = value[value.index(after: opening)..<value.index(before: value.endIndex)]
                .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "+", with: "")
            if ["cmdshiftm", "commandshiftm", "ctrlshiftm", "controlshiftm", "⌘⇧m", "⇧⌘m",
                "cmdshiftd", "commandshiftd", "ctrlshiftd", "controlshiftd", "⌘⇧d", "⇧⌘d"].contains(chord) {
                value = value[..<opening].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return value
    }

    static let mute: Set<String> = ["mute", "mute microphone", "mute your microphone",
        "靜音", "靜音麥克風", "將麥克風靜音", "麥克風靜音", "關閉麥克風"]
    static let unmute: Set<String> = ["unmute", "unmute microphone", "unmute your microphone",
        "解除靜音", "取消靜音", "解除麥克風靜音", "取消麥克風靜音", "開啟麥克風"]
    static let silenceHeadphones: Set<String> = ["deafen", "deafen audio", "拒聽", "耳機靜音", "關閉耳機", "靜聽", "關閉聲音"]
    static let restoreHeadphones: Set<String> = ["undeafen", "undeafen audio", "解除拒聽", "取消拒聽", "解除耳機靜音", "開啟耳機", "取消靜聽", "開啟聲音"]
    static let deafen = silenceHeadphones.union(restoreHeadphones)
    static let settings: Set<String> = ["user settings", "使用者設定", "用戶設定"]
    static let userArea: Set<String> = ["user area", "user panel", "user controls", "account controls",
        "使用者區域", "使用者面板", "使用者控制", "使用者控制項", "用戶區域", "用戶面板"]

    static func state(label: String, role: String, checked: Int?) -> String? {
        let label = normalized(label)
        return toggleState(label, role: role, checked: checked, kind: .microphone)
    }

    fileprivate static func toggleState(_ label: String, role: String, checked: Int?, kind: AudioControl) -> String? {
        let enable = kind == .microphone ? mute : silenceHeadphones
        let disable = kind == .microphone ? unmute : restoreHeadphones
        guard isControl(role), enable.contains(label) || disable.contains(label) else { return nil }
        if let checked {
            guard checked == 0 || checked == 1 else { return nil }
            if disable.contains(label), checked != 1 { return nil }
            return checked == 1 ? kind.active : kind.inactive
        }
        guard role == "AXButton" else { return nil }
        return disable.contains(label) ? kind.active : kind.inactive
    }

    static func knownLabel(_ text: String) -> Bool {
        mute.contains(text) || unmute.contains(text) || deafen.contains(text) ||
            settings.contains(text) || userArea.contains(text)
    }

    static func apply(expected: String, starting: String, press: () -> AXError,
                      readback: () -> String, pause: (TimeInterval) -> Void) -> DiscordMicResult {
        apply(expected: expected, starting: starting, kind: .microphone, press: press, readback: readback, pause: pause)
    }

    fileprivate static func apply(expected: String, starting: String, kind: AudioControl,
                                  press: () -> AXError, readback: () -> String, pause: (TimeInterval) -> Void) -> DiscordMicResult {
        guard kind.accepts(expected), starting == expected else { return (starting, "stale") }
        let sent = press()
        guard sent == .success || sent == .cannotComplete else { return (starting, "unknown") }
        let desired = starting == kind.active ? kind.inactive : kind.active
        var observed = starting
        // AXPress may return before Electron has updated its accessibility tree.
        for delay in [0.04, 0.10, 0.20, 0.32] {
            pause(delay)
            observed = readback()
            if observed == desired { return (observed, "ok") }
            if observed == "offline" || observed == "permission" { return (observed, observed) }
        }
        return (observed, "unconfirmed")
    }

    static func isControl(_ role: String) -> Bool {
        ["AXButton", "AXCheckBox", "AXSwitch", "AXToggle"].contains(role)
    }
}

typealias DiscordMicResult = (state: String, code: String)

@MainActor
final class DiscordMic {
    private let worker = DiscordMicWorker(kind: .microphone)
    private let headphones = DiscordMicWorker(kind: .headphones)

    private var lastHeadphones = "unknown"
    private var headphoneObservedAt = -Double.infinity
    private var headphoneRead: Task<Void, Never>?
    private var headphoneGeneration = 0
    private var changingHeadphones = false

    func readHeadphones() -> String {
        let now = ProcessInfo.processInfo.systemUptime
        if headphoneRead == nil, !changingHeadphones, !acting, now - headphoneObservedAt >= 2 {
            let generation = headphoneGeneration
            headphoneRead = Task {
                let observation = await headphones.read()
                if generation == headphoneGeneration {
                    lastHeadphones = observation.state
                    headphoneObservedAt = ProcessInfo.processInfo.systemUptime
                }
                headphoneRead = nil
            }
        }
        return now - headphoneObservedAt < 5 ? lastHeadphones : "unknown"
    }

    func headphoneState() async -> String {
        let cached = readHeadphones()
        guard let headphoneRead else { return cached }
        await headphoneRead.value
        return readHeadphones()
    }

    func changeHeadphones(expected: String) async -> DiscordMicResult {
        guard AudioControl.headphones.accepts(expected) else { return ("unknown", "stale") }
        guard !changingHeadphones, !acting else { return ("unknown", "busy") }
        changingHeadphones = true
        headphoneGeneration += 1
        headphoneObservedAt = -.infinity
        // Discord can mute the microphone when headphones are deafened.
        generation += 1
        observedAt = -.infinity
        defer { changingHeadphones = false }
        let result = await headphones.change(expected: expected)
        lastHeadphones = result.state
        headphoneObservedAt = result.code == "unconfirmed" ? -.infinity : ProcessInfo.processInfo.systemUptime
        return (result.state, result.code)
    }
    private var state = "unknown"
    private(set) var diagnostic = "idle"
    private var observedAt = -Double.infinity
    private var refreshing = false
    private var acting = false
    private var generation = 0

    func requestAccess() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    // Serving the control page and the lyrics must never wait for another application's AX IPC.
    func read() -> String {
        let now = ProcessInfo.processInfo.systemUptime
        if !refreshing && !acting && !changingHeadphones && now - observedAt > 0.35 {
            refreshing = true
            let current = generation
            Task {
                let observation = await worker.read()
                refreshing = false
                if generation == current && !acting {
                    state = observation.state
                    diagnostic = observation.reason
                    observedAt = ProcessInfo.processInfo.systemUptime
                }
            }
        }
        return now - observedAt < 3 ? state : "unknown"
    }

    func toggle(expected: String) async -> DiscordMicResult {
        guard expected == "muted" || expected == "live" else { return (state, "stale") }
        guard !acting, !changingHeadphones else { return (state, "busy") }
        acting = true
        generation += 1
        headphoneGeneration += 1
        headphoneObservedAt = -.infinity
        defer { acting = false }
        let result = await worker.change(expected: expected)
        state = result.state
        diagnostic = result.reason
        observedAt = ProcessInfo.processInfo.systemUptime
        return (result.state, result.code)
    }
}

private actor DiscordMicWorker {
    private let kind: AudioControl
    init(kind: AudioControl) { self.kind = kind }
    private var diagnostic = "idle"
    private var cachedButton: AXUIElement?
    private var lastUnconfirmed: (expected: String, time: TimeInterval)?
    private var pid: pid_t?
    private var application: AXUIElement?
    private var lastWindow: AXUIElement?
    private var context: AXUIElement?
    private var lastSearch: TimeInterval = -.infinity
    private var searchQueue: [(AXUIElement, Int)] = []
    private var searchIndex = 0
    private let processID = "com.hnc.Discord"

    func read() -> (state: String, reason: String) {
        let current = resolve()
        return (current.state, diagnostic)
    }

    func change(expected: String) -> (state: String, code: String, reason: String) {
        let target = resolve()
        guard kind.accepts(target.state), let button = target.button else {
            return (target.state, target.state, diagnostic)
        }
        guard target.state == expected else { return (target.state, "stale", "stateChanged") }
        if let prior = lastUnconfirmed, prior.expected == expected,
           ProcessInfo.processInfo.systemUptime - prior.time < 2 {
            return (target.state, "busy", "awaitingDiscord")
        }
        guard let panel = context, belongs(button, to: panel) else {
            cachedButton = nil
            return ("unknown", "unknown", "panelChanged")
        }
        var list: CFArray?
        guard AXUIElementCopyActionNames(button, &list) == .success,
              let actions = list as? [String], actions.contains(kAXPressAction as String) else {
            return (target.state, "unknown", "pressUnavailable")
        }

        let result = DiscordMicSemantics.apply(expected: expected, starting: target.state, kind: kind, press: {
            AXUIElementPerformAction(button, kAXPressAction as CFString)
        }, readback: { resolve().state }, pause: { Thread.sleep(forTimeInterval: $0) })
        if result.code == "unconfirmed" { lastUnconfirmed = (expected, ProcessInfo.processInfo.systemUptime) }
        else { lastUnconfirmed = nil }
        return (result.state, result.code, result.code == "ok" ? "observed" : result.code)
    }

    private func belongs(_ button: AXUIElement, to panel: AXUIElement) -> Bool {
        var current: AXUIElement? = button
        for _ in 0..<10 {
            guard let item = current else { return false }
            if CFEqual(item, panel) { return true }
            current = element(item, kAXParentAttribute)
        }
        return false
    }

    private func resolve() -> (state: String, button: AXUIElement?) {
        guard let process = NSRunningApplication.runningApplications(withBundleIdentifier: processID)
            .first(where: { !$0.isTerminated }) else {
            pid = nil
            context = nil
            cachedButton = nil
            diagnostic = "discordClosed"
            return ("offline", nil)
        }
        guard AXIsProcessTrusted() else { diagnostic = "accessibility"; return ("permission", nil) }
        if process.processIdentifier != pid {
            pid = process.processIdentifier
            let app = AXUIElementCreateApplication(process.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.12)
            // Electron documents this opt-in for assistive applications.
            _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            application = app
            lastWindow = nil
            context = nil
            cachedButton = nil
            lastSearch = -.infinity
            searchQueue.removeAll()
        }
        guard let app = application,
              let window = element(app, kAXMainWindowAttribute) ?? element(app, kAXFocusedWindowAttribute)
        else { diagnostic = "noDiscordWindow"; return ("unknown", nil) }
        if lastWindow.map({ !CFEqual($0, window) }) ?? true {
            context = nil
            cachedButton = nil
            lastWindow = window
            lastSearch = -.infinity
            searchQueue.removeAll()
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let button = cachedButton, let state = controlState(button) {
            diagnostic = "observed"
            return (state, button)
        }
        cachedButton = nil
        if let panel = context, let found = inspect(panel, deadline: now + 0.26) {
            cachedButton = found.1
            diagnostic = "observed"
            return found
        }
        context = nil
        if searchQueue.isEmpty {
            guard now - lastSearch >= 2 else { return ("unknown", nil) }
            lastSearch = now
            searchIndex = 0
            searchQueue = [(window, 0)]
        }
        diagnostic = "searchingControls"
        let deadline = now + 0.20
        while searchIndex < searchQueue.count, ProcessInfo.processInfo.systemUptime < deadline {
            let (node, depth) = searchQueue[searchIndex]
            searchIndex += 1
            let info = metadata(node)
            if info.isContainer {
                if DiscordMicSemantics.userArea.contains(info.label),
                   let result = inspect(node, deadline: ProcessInfo.processInfo.systemUptime + 0.25) {
                    context = node
                    cachedButton = result.1
                    diagnostic = "observed"
                    searchQueue.removeAll()
                    return result
                }
                let room = 1200 - searchQueue.count
                if depth < 23, room > 0 {
                    searchQueue += children(node, cap: min(48, room)).map { ($0, depth + 1) }
                }
            } else if DiscordMicSemantics.settings.contains(info.label), DiscordMicSemantics.isControl(info.role) {
                // Some Electron builds flatten the named region. Require all three
                // adjacent controls before accepting an unnamed button group.
                var ancestor = element(node, kAXParentAttribute)
                for _ in 0..<3 {
                    guard let panel = ancestor, !CFEqual(panel, window) else { break }
                    if let result = inspect(panel, deadline: ProcessInfo.processInfo.systemUptime + 0.15) {
                        context = panel
                        cachedButton = result.1
                        diagnostic = "observed"
                        searchQueue.removeAll()
                        return result
                    }
                    ancestor = element(panel, kAXParentAttribute)
                }
            }
        }
        if searchIndex == searchQueue.count {
            diagnostic = "accountControlsUnavailable"
            searchQueue.removeAll()
        }
        return ("unknown", nil)
    }

    private struct Metadata {
        let role: String
        let subrole: String
        let label: String

        var isContainer: Bool {
            let roles = ["AXWindow", "AXWebArea", "AXGroup", "AXScrollArea", "AXSplitGroup",
                         "AXToolbar", "AXLayoutArea", "AXLayoutItem", "AXTabGroup", "AXSection", "AXPane", "AXLandmark"]
            let excluded = ["AXDocumentArticle", "AXApplicationLog",
                            "AXLandmarkSearch", "AXApplicationAlert", "AXApplicationDialog"]
            return roles.contains(role) && !excluded.contains(subrole)
        }
    }

    private func metadata(_ node: AXUIElement) -> Metadata {
        let values = attributes(node, [kAXRoleAttribute, kAXSubroleAttribute, kAXDescriptionAttribute, kAXTitleAttribute])
        let description = (values[safeDiscordIndex: 2] as? String) ?? ""
        let title = (values[safeDiscordIndex: 3] as? String) ?? ""
        let labels = [description, title].map(DiscordMicSemantics.normalized)
        let known = labels.filter { DiscordMicSemantics.knownLabel($0) }
        let label = Set(known).count == 1 ? known[0] : ""
        return Metadata(role: values[safeDiscordIndex: 0] as? String ?? "",
                        subrole: values[safeDiscordIndex: 1] as? String ?? "", label: label)
    }

    private func inspect(_ panel: AXUIElement, deadline: TimeInterval) -> (String, AXUIElement)? {
        let rootInfo = metadata(panel)
        guard rootInfo.isContainer, rootInfo.role != "AXWebArea", rootInfo.role != "AXWindow" else { return nil }
        let named = DiscordMicSemantics.userArea.contains(rootInfo.label)
        var queue = children(panel, cap: 48).map { ($0, 1) }
        var index = 0
        var hasSettings = false
        var hasDeafen = false
        var micCount = 0
        var targets: [(String, AXUIElement)] = []
        while index < queue.count {
            guard index < 105, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let (node, depth) = queue[index]
            index += 1
            let info = metadata(node)
            if info.isContainer, depth < (named ? 7 : 4) {
                queue += children(node, cap: 32).map { ($0, depth + 1) }
            } else if DiscordMicSemantics.isControl(info.role) {
                hasSettings = hasSettings || DiscordMicSemantics.settings.contains(info.label)
                let isMic = DiscordMicSemantics.mute.contains(info.label) || DiscordMicSemantics.unmute.contains(info.label)
                let isHeadphones = DiscordMicSemantics.deafen.contains(info.label)
                if isMic { micCount += 1 }
                hasDeafen = hasDeafen || isHeadphones
                if kind == .microphone ? isMic : isHeadphones {
                    guard let state = controlState(node) else { return nil }
                    targets.append((state, node))
                }
            }
        }
        guard micCount == 1, targets.count == 1, hasSettings && (named || hasDeafen) else { return nil }
        return targets.first
    }

    private func controlState(_ node: AXUIElement) -> String? {
        let info = metadata(node)
        let props = attributes(node, [kAXEnabledAttribute, kAXValueAttribute])
        guard (props[safeDiscordIndex: 0] as? NSNumber)?.boolValue == true else { return nil }
        let value = props[safeDiscordIndex: 1]
        var checked = (value as? NSNumber)?.intValue
        if let string = value as? String, !string.isEmpty {
            switch string.lowercased() {
            case "1", "true", "on": checked = 1
            case "0", "false", "off": checked = 0
            default: return nil
            }
        }
        return DiscordMicSemantics.toggleState(info.label, role: info.role, checked: checked, kind: kind)
    }

    private func attributes(_ node: AXUIElement, _ keys: [String]) -> [AnyObject] {
        AXUIElementSetMessagingTimeout(node, 0.10)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(node, keys as CFArray, [], &values) == .success else { return [] }
        return values as? [AnyObject] ?? []
    }

    private func children(_ node: AXUIElement, cap: Int) -> [AXUIElement] {
        var list: CFArray?
        guard AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, cap, &list) == .success
        else { return [] }
        return (list as? [AnyObject] ?? []).compactMap {
            guard CFGetTypeID($0) == AXUIElementGetTypeID() else { return nil }
            return unsafeDowncast($0, to: AXUIElement.self)
        }
    }

    private func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value as AnyObject, to: AXUIElement.self)
    }
}

private extension Array {
    subscript(safeDiscordIndex index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
