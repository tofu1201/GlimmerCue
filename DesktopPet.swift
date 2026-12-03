import AppKit
import Combine
import CoreGraphics

@MainActor
final class DesktopPet: ObservableObject {
    @Published private(set) var isEnabled = false
    private let defaults: UserDefaults
    private var panel: CatPanel?
    private var displayObserver: NSObjectProtocol?
    private static let enabledKey = "DesktopPetEnabled"
    private static let placementKey = "DesktopPetPlacement"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled { restoreIfEnabled() } else { stop() }
    }

    func restoreIfEnabled() {
        guard defaults.bool(forKey: Self.enabledKey), panel == nil else { return }
        let size = NSSize(width: 102, height: 90)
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
        cat.afterDrag = { [weak self] in self?.savePlacement() }
        window.contentView = cat
        panel = window
        restorePlacement()
        window.orderFrontRegardless()
        isEnabled = true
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
    private var press: NSPoint?
    private var windowOrigin = NSPoint.zero
    private var dragging = false
    private var happy = false
    private var reset: DispatchWorkItem?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("桌面小貓")
        setAccessibilityHelp("點一下摸摸，按住拖曳移動。")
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

    private func react() {
        reset?.cancel()
        happy = true
        needsDisplay = true
        let work = DispatchWorkItem { [weak self] in self?.endReaction() }
        reset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(850), execute: work)
    }

    func endReaction() {
        reset?.cancel()
        reset = nil
        happy = false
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
