import AppKit
import Combine
import CoreGraphics

@MainActor
final class DesktopPet: ObservableObject {
    @Published private(set) var isEnabled = false
    @Published private(set) var style: PetStyle
    @Published private(set) var theme: PetTheme
    @Published private(set) var size: PetSize
    @Published private(set) var reactsToInput: Bool
    private let defaults: UserDefaults
    private var panel: CatPanel?
    private var displayObserver: NSObjectProtocol?
    private var globalInput: Any?
    private var localInput: Any?
    private static let enabledKey = "DesktopPetEnabled"
    private static let placementKey = "DesktopPetPlacement"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        style = PetStyle(rawValue: defaults.string(forKey: "DesktopPetStyle") ?? "") ?? .keyboard
        theme = PetTheme(rawValue: defaults.string(forKey: "DesktopPetTheme") ?? "") ?? .cream
        size = PetSize(rawValue: defaults.string(forKey: "DesktopPetSize") ?? "") ?? .regular
        reactsToInput = defaults.object(forKey: "DesktopPetReactsToInput") as? Bool ?? true
    }

    func setStyle(_ value: PetStyle) { style = value; defaults.set(value.rawValue, forKey: "DesktopPetStyle"); updateAppearance() }
    func setTheme(_ value: PetTheme) { theme = value; defaults.set(value.rawValue, forKey: "DesktopPetTheme"); updateAppearance() }
    func setSize(_ value: PetSize) { size = value; defaults.set(value.rawValue, forKey: "DesktopPetSize"); updateAppearance() }
    func setReactsToInput(_ value: Bool) { reactsToInput = value; defaults.set(value, forKey: "DesktopPetReactsToInput"); monitorInput() }

    private var panelSize: NSSize { NSSize(width: style.canvas.width * size.factor, height: style.canvas.height * size.factor) }

    private func updateAppearance() {
        guard let panel, let cat = panel.contentView as? CatView else { return }
        cat.style = style; cat.theme = theme
        panel.setContentSize(panelSize)
        restorePlacement()
        monitorInput()
    }

    private func monitorInput() {
        if let globalInput { NSEvent.removeMonitor(globalInput) }
        if let localInput { NSEvent.removeMonitor(localInput) }
        globalInput = nil; localInput = nil
        guard isEnabled, reactsToInput, style != .pixel else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown]
        globalInput = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.react(to: event) }
        }
        localInput = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.react(to: event) }
            return event
        }
    }

    private func react(to event: NSEvent) {
        guard let cat = panel?.contentView as? CatView else { return }
        if event.type == .keyDown {
            guard !event.isARepeat else { return }
            cat.tap(PetPose.keyboardPaw(event.keyCode), mouse: false)
        } else { cat.tap(.right, mouse: true) }
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled { restoreIfEnabled() } else { stop() }
    }

    func restoreIfEnabled() {
        guard defaults.bool(forKey: Self.enabledKey), panel == nil else { return }
        let size = panelSize
        let window = CatPanel(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        window.title = "桌面小貓"
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.isExcludedFromWindowsMenu = true
        let cat = CatView(frame: NSRect(origin: .zero, size: size))
        cat.style = style; cat.theme = theme
        cat.autoresizingMask = [.width, .height]
        cat.afterDrag = { [weak self] in self?.savePlacement() }
        cat.chooseStyle = { [weak self] in self?.setStyle($0) }
        cat.chooseTheme = { [weak self] in self?.setTheme($0) }
        cat.dismiss = { [weak self] in self?.setEnabled(false) }
        window.contentView = cat
        panel = window
        restorePlacement()
        window.orderFrontRegardless()
        isEnabled = true
        monitorInput()
        displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                 object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restorePlacement() }
        }
    }

    func stop() {
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil
        if let panel {
            (panel.contentView as? CatView)?.endReaction()
            panel.orderOut(nil)
            panel.close()
        }
        panel = nil
        isEnabled = false
        monitorInput()
    }

    func pat() -> Bool {
        guard isEnabled, let cat = panel?.contentView as? CatView else { return false }
        return cat.accessibilityPerformPress()
    }

    private func screenID(_ screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let id = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, id) as String
    }

    private func restorePlacement() {
        guard let panel else { return }
        let saved = defaults.dictionary(forKey: Self.placementKey)
        let preferred = saved?["screen"] as? String
        guard let screen = NSScreen.screens.first(where: { preferred != nil && screenID($0) == preferred }) ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame
        let width = max(0, bounds.width - panel.frame.width)
        let height = max(0, bounds.height - panel.frame.height)
        let x = (saved?["x"] as? Double).flatMap { $0.isFinite ? min(1, max(0, $0)) : nil } ?? 0.08
        let y = (saved?["y"] as? Double).flatMap { $0.isFinite ? min(1, max(0, $0)) : nil } ?? 0.04
        panel.setFrameOrigin(NSPoint(x: (bounds.minX + width * x).rounded(), y: (bounds.minY + height * y).rounded()))
    }

    private func savePlacement() {
        guard let panel, let screen = panel.screen ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame
        let frame = panel.frame
        let x = min(1, max(0, (frame.minX - bounds.minX) / max(1, bounds.width - frame.width)))
        let y = min(1, max(0, (frame.minY - bounds.minY) / max(1, bounds.height - frame.height)))
        var placement: [String: Any] = ["x": x, "y": y]
        placement["screen"] = screenID(screen)
        defaults.set(placement, forKey: Self.placementKey)
        restorePlacement()
    }
}

private final class CatPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class CatView: NSView {
    var afterDrag: (() -> Void)?
    var chooseStyle: ((PetStyle) -> Void)?
    var chooseTheme: ((PetTheme) -> Void)?
    var dismiss: (() -> Void)?
    var style: PetStyle = .keyboard { didSet { needsDisplay = true } }
    var theme: PetTheme = .cream { didSet { needsDisplay = true } }
    private var press: NSPoint?
    private var windowOrigin = NSPoint.zero
    private var dragging = false
    private var happy = false
    private var reset: DispatchWorkItem?
    private var releasePaws: DispatchWorkItem?
    private var restCombo: DispatchWorkItem?
    private var pose = PetPose()
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("桌面小貓")
        setAccessibilityHelp("點一下摸摸，按住拖曳移動；按右鍵更換玩法與配色。")
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        press = NSEvent.mouseLocation
        windowOrigin = window?.frame.origin ?? .zero
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let window else { return }
        let point = NSEvent.mouseLocation
        let dx = point.x - press.x, dy = point.y - press.y
        if !dragging && hypot(dx, dy) < 3 { return }
        dragging = true
        window.setFrameOrigin(NSPoint(x: (windowOrigin.x + dx).rounded(), y: (windowOrigin.y + dy).rounded()))
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil else { return }
        press = nil
        if dragging { afterDrag?() } else { react() }
    }

    override func accessibilityPerformPress() -> Bool {
        react()
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for style in PetStyle.allCases {
            let item = NSMenuItem(title: style.name, action: #selector(selectStyle(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = style.rawValue
            item.state = self.style == style ? .on : .off; menu.addItem(item)
        }
        if style != .pixel {
            menu.addItem(.separator())
            for theme in PetTheme.allCases {
                let item = NSMenuItem(title: theme.name, action: #selector(selectTheme(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = theme.rawValue
                item.state = self.theme == theme ? .on : .off; menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let hide = NSMenuItem(title: "收起桌寵", action: #selector(hidePet), keyEquivalent: "")
        hide.target = self; menu.addItem(hide)
        return menu
    }

    @objc private func selectStyle(_ sender: NSMenuItem) { if let raw = sender.representedObject as? String, let value = PetStyle(rawValue: raw) { chooseStyle?(value) } }
    @objc private func selectTheme(_ sender: NSMenuItem) { if let raw = sender.representedObject as? String, let value = PetTheme(rawValue: raw) { chooseTheme?(value) } }
    @objc private func hidePet() { dismiss?() }

    func tap(_ paws: PetPaw, mouse: Bool) {
        pose.tap(paws, mouse: mouse, at: ProcessInfo.processInfo.systemUptime)
        needsDisplay = true
        releasePaws?.cancel(); restCombo?.cancel()
        let release = DispatchWorkItem { [weak self] in self?.pose.release(); self?.needsDisplay = true }
        releasePaws = release
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(135), execute: release)
        let rest = DispatchWorkItem { [weak self] in self?.pose.rest(); self?.needsDisplay = true }
        restCombo = rest
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1200), execute: rest)
    }

    private func react() {
        reset?.cancel()
        happy = true
        needsDisplay = true
        let work = DispatchWorkItem { [weak self] in self?.happy = false; self?.needsDisplay = true }
        reset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(850), execute: work)
    }

    func endReaction() {
        reset?.cancel()
        reset = nil
        happy = false
        releasePaws?.cancel(); releasePaws = nil
        restCombo?.cancel(); restCombo = nil
        pose.rest()
        needsDisplay = true
    }

    // One cell is three points. A transparent panel lets the desktop show through
    // the silhouette; the picture repaints only when AppKit invalidates the view.
    private static let fur = [
        "       ##              ##",
        "       #a#            #t#",
        "       #pa#          #pt#",
        "       #ppa##########ptt#",
        "       #paaaoocccctttttt#",
        "      #aaaaaooccccttttttt#",
        "      #aaaaoocccccttttttt#",
        "     #aoooowwwwwcccctttttt#",
        "     #ooowwwwwwwwwcccttttt#",
        "     #ccceecwwwwwwceectttt#",
        "     #wcceecwwwwwwceeccttw#",
        "    #wwccccwwwpwwwwwcccwww#",
        "   ##wwwwwwwcwwwcwwwwwwwww##",
        "     #wwwwwwwcccwwwwwwwww#",
        "      ##wwwwwwwwwwwwwww##",
        "        #GGGggggggggGG#",
        "        #ogGGGGGGGGggc#     ###",
        "        #oogGggGwwccctt#   #oaa#",
        "       #ooowGggGwwwccctt#  #caa#",
        "       #aowwGGGwwwwccctt#  #cct#",
        "      #aaoowwwwwwwwcccttt###ccc#",
        "      #aaocwwwwwwwcccctttt#tttc#",
        "      #aoocccwwccccccttttttttt#",
        "      #oocc#ccwwccc#ctttttooo#",
        "      #cwww#ccwwccc#wwccaaaa#",
        "      #wwcw#cwccccc#wcw#####",
        "       ################"
    ]
    private static let palette: [Character: NSColor] = [
        "#": color(0x34303d), "a": color(0xc47c48), "o": color(0xf0ae6e),
        "c": color(0xe8cdb4), "w": color(0xffecce), "t": color(0x797b87),
        "e": color(0x373440), "p": color(0xe59a97), "g": color(0x8ed6bc),
        "G": color(0x487e74)
    ]

    private static func color(_ rgb: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        if style != .pixel { PetDrawing.draw(in: bounds, style: style, theme: theme, pose: pose, happy: happy); return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current?.cgContext.scaleBy(x: bounds.width / 102, y: bounds.height / 90)
        let size: CGFloat = 3
        func pixel(_ x: Int, _ y: Int, _ ink: Character) {
            Self.palette[ink]?.setFill()
            NSRect(x: CGFloat(x) * size, y: CGFloat(y) * size, width: size, height: size).fill()
        }
        for (row, line) in Self.fur.enumerated() {
            for (column, ink) in line.enumerated() where ink != " " {
                pixel(column, row + 2, happy && ink == "e" && row == 9 ? "c" : ink)
            }
        }
        if happy {
            for (row, bits) in [" pp pp", "ppppppp", " ppppp", "  ppp", "   p"].enumerated() {
                for (column, ink) in bits.enumerated() where ink == "p" { pixel(27 + column, row, ink) }
            }
        } else {
            pixel(9, 11, "w")
            pixel(19, 11, "w")
        }
    }
}
