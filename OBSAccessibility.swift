import AppKit
import ApplicationServices

// Read only OBS's native Controls dock. Menus, web sources, audio controls and
// scene/source lists are deliberately outside the traversal.
actor OBSAccessibility {
    private var cachedDock: AXUIElement?
    private var cachedWindow: AXUIElement?
    private let groups: Set<String> = ["AXGroup", "AXSplitGroup", "AXLayoutArea", "AXScrollArea",
                                       "AXToolbar", "AXDrawer", "AXLayoutItem", "AXPane"]
    private let buttons: Set<String> = ["AXButton", "AXCheckBox", "AXToggle"]
    private static let labels = [
        "obs-record-start": ["Start Recording", "開始錄製", "开始录制"],
        "obs-record-stop": ["Stop Recording", "停止錄製", "停止录制"],
        "obs-record-pause": ["Pause Recording", "暫停錄影", "暂停录制"],
        "obs-record-resume": ["Unpause Recording", "繼續錄製", "恢复录制"]
    ]
    private let dockLabels: Set<String> = ["Controls", "控制項", "控制按钮"]
    private let deadlineInterval: Double = 0.4
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private struct Observed {
        let state: String
        let controls: [String: AXUIElement]
    }

    func snapshot() -> [String: Any]? {
        guard let observed = observe() else { return nil }
        return ["status": "ready", "record": observed.state, "transport": "accessibility",
                "actions": observed.controls.keys.sorted(), "scenes": [[String: Any]]()]
    }

    func perform(_ action: String, expected: String) async -> Bool {
        guard let before = observe(), before.state == expected, let button = before.controls[action],
              let target = ["obs-record-start":"recording", "obs-record-stop":"idle",
                            "obs-record-pause":"paused", "obs-record-resume":"recording"][action],
              let info = attributes(button), control(info) == action, info.enabled,
              hasPress(button), !Task.isCancelled else { return false }
        guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { return false }
        for delay in [0, 150, 300, 600, 750] {
            if delay > 0 { do { try await Task.sleep(for: .milliseconds(delay)) } catch { return false } }
            guard !Task.isCancelled else { return false }
            if observe()?.state == target { return true }
        }
        return false
    }

    static func recordingState(actions: Set<String>) -> String? {
        if actions == ["obs-record-start"] { return "idle" }
        if actions == ["obs-record-stop", "obs-record-resume"] { return "paused" }
        if actions == ["obs-record-stop", "obs-record-pause"] || actions == ["obs-record-stop"] { return "recording" }
        return nil
    }

    private func observe() -> Observed? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio")
            .filter { !$0.isTerminated }
        guard apps.count == 1, AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(apps[0].processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let window = element(app, kAXMainWindowAttribute),
              let win = attributes(window), win.role == "AXWindow",
              win.names.contains(where: { $0 == "OBS Studio" || $0.range(of: #"^OBS(?: Studio)? [0-9]+\.[0-9]+"#, options: .regularExpression) != nil }),
              attribute(window, kAXMinimizedAttribute) as? Bool != true else { return nil }
        if let focused = element(app, kAXFocusedWindowAttribute), !CFEqual(focused, window) { return nil }
        guard (attribute(window, "AXSheets") as? [Any] ?? []).isEmpty else { return nil }
        let deadline = now + deadlineInterval
        if let cachedDock, let cachedWindow, CFEqual(window, cachedWindow), belongs(cachedDock, to: window),
           let observed = inspect(cachedDock, until: deadline) { return observed }
        cachedDock = nil
        cachedWindow = nil
        var queue = children(window) ?? []
        var index = 0
        while index < queue.count, index < 160, now < deadline {
            let node = queue[index]
            index += 1
            guard let info = attributes(node), groups.contains(info.role) else { continue }
            if isControls(info), let observed = inspect(node, until: deadline) {
                cachedDock = node
                cachedWindow = window
                return observed
            }
            if queue.count < 180, let descendants = children(node) { queue += descendants }
        }
        return nil
    }

    private func inspect(_ dock: AXUIElement, until deadline: Double) -> Observed? {
        guard let dockInfo = attributes(dock), isControls(dockInfo), let direct = children(dock) else { return nil }
        var queue = direct, found: [String: AXUIElement] = [:]
        var index = 0
        while index < queue.count {
            guard index < 80, now < deadline else { return nil }
            let node = queue[index]
            index += 1
            guard let info = attributes(node) else { return nil }
            if let action = control(info) {
                guard info.enabled, found[action] == nil, hasPress(node) else { return nil }
                found[action] = node
            } else if groups.contains(info.role) {
                guard let descendants = children(node) else { return nil }
                queue += descendants
            }
        }
        guard let state = Self.recordingState(actions: Set(found.keys)) else { return nil }
        return Observed(state: state, controls: found)
    }

    private func belongs(_ node: AXUIElement, to window: AXUIElement) -> Bool {
        var parent: AXUIElement? = node
        for _ in 0..<16 {
            guard let current = parent else { return false }
            if CFEqual(current, window) { return true }
            parent = element(current, kAXParentAttribute)
        }
        return false
    }

    private struct Info {
        let role: String
        let names: Set<String>
        let identifier: String
        let enabled: Bool
    }

    private func isControls(_ info: Info) -> Bool {
        let name = info.identifier.split(separator: ".").last.map(String.init)
        return groups.contains(info.role) && (!dockLabels.isDisjoint(with: info.names) || name == "controlsDock")
    }

    private func control(_ info: Info) -> String? {
        guard buttons.contains(info.role) else { return nil }
        let id = info.identifier.lowercased()
        guard !id.contains("streambutton"), !id.contains("replaybuffer"), !id.contains("virtualcam") else { return nil }
        let streaming = ["Start Streaming", "Stop Streaming", "開始串流", "停止串流", "开始直播", "停止直播"]
        guard info.names.isDisjoint(with: streaming) else { return nil }
        let matches = Self.labels.filter { !info.names.isDisjoint(with: $0.value) }
        return matches.count == 1 ? matches.first?.key : nil
    }

    private func attributes(_ node: AXUIElement) -> Info? {
        let keys = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXIdentifierAttribute, kAXEnabledAttribute]
        AXUIElementSetMessagingTimeout(node, 0.08)
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(node, keys as CFArray, [], &result) == .success,
              let values = result as? [Any], values.count == keys.count, let role = values[0] as? String else { return nil }
        let names = Set(values[1...3].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) })
        return Info(role: role, names: names, identifier: values[4] as? String ?? "", enabled: values[5] as? Bool == true)
    }

    private func children(_ node: AXUIElement) -> [AXUIElement]? {
        var count = 0
        guard AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &count) == .success,
              count <= 100 else { return nil }
        guard count > 0 else { return [] }
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, count, &values) == .success else { return nil }
        return values as? [AXUIElement]
    }

    private func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(node, key as CFString, &result) == .success ? result : nil
    }

    private func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value as AnyObject, to: AXUIElement.self)
    }

    private func hasPress(_ node: AXUIElement) -> Bool {
        var list: CFArray?
        return AXUIElementCopyActionNames(node, &list) == .success && (list as? [String])?.contains(kAXPressAction as String) == true
    }
}
