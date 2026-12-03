import AppKit
import ApplicationServices

@main struct ControlsTests {
    static func main() throws {
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXButton", "AXCheckBox"]) == 1)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXCheckBox", "AXButton"]) == 0)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXButton"]) == 0)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXCheckBox", "AXCheckBox"]) == nil)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXButton", "AXButton"]) == nil)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: []) == nil)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXButton", "AXCheckBox"], proximity: [0, 6]) == 0)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXButton", "AXCheckBox"], proximity: [6, 0]) == 1)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXCheckBox", "AXCheckBox"], proximity: [0, 0]) == nil)
        precondition(DiscordMicSemantics.preferredControlIndex(roles: ["AXCheckBox"], proximity: [nil]) == nil)
        precondition(DiscordMicSemantics.controlLabel(["", "", "靜音"]) == "靜音")
        precondition(DiscordMicSemantics.controlLabel(["靜音", "", "解除靜音"]) == "靜音")
        precondition(DiscordMicSemantics.controlLabel(["靜音", "解除靜音", ""]).isEmpty)
        precondition(DiscordMicSemantics.state(label: "Mute (⌘⇧M)", role: "AXCheckBox", checked: 1) == "muted")
        precondition(DiscordMicSemantics.state(label: "静音", role: "AXCheckBox", checked: 0) == "live")
        precondition(DiscordMicSemantics.state(label: "Mute someone", role: "AXButton", checked: nil) == nil)
        precondition(DiscordMicSemantics.state(label: "Mute", role: "AXMenuItem", checked: 0) == nil)
        precondition(DiscordMicSemantics.state(label: "Unmute", role: "AXCheckBox", checked: 0) == nil)

        var presses = 0
        var result = DiscordMicSemantics.apply(expected: "live", starting: "muted", press: { presses += 1; return .success }, readback: { "muted" }, pause: { _ in })
        precondition(result.code == "ok" && result.state == "muted" && presses == 0)
        result = DiscordMicSemantics.apply(expected: "live", starting: "unknown", press: { presses += 1; return .success }, readback: { "unknown" }, pause: { _ in })
        precondition(result.code == "stale" && presses == 0)
        result = DiscordMicSemantics.apply(expected: "live", starting: "live", press: { presses += 1; return .cannotComplete }, readback: { "muted" }, pause: { _ in })
        precondition(result.code == "ok" && result.state == "muted" && presses == 1)
        result = DiscordMicSemantics.apply(expected: "muted", starting: "muted", press: { presses += 1; return .success }, readback: { "unknown" }, pause: { _ in })
        precondition(result.code == "unconfirmed" && presses == 2)

        var pose = PetPose()
        pose.tap(.left, mouse: false, at: 1)
        precondition(pose.paws == .left && pose.combo == 1 && !pose.mouse)
        pose.tap(.right, mouse: true, at: 1.1)
        precondition(pose.paws == .right && pose.combo == 2 && pose.mouse)
        pose.release()
        precondition(pose.paws.isEmpty && pose.combo == 2)
        pose.tap(.both, mouse: false, at: 3)
        precondition(pose.combo == 1 && pose.paws == .both)
        pose.rest()
        precondition(pose.combo == 0 && pose.paws.isEmpty)
        precondition(PetPose.keyboardPaw(49) == .both && PetPose.keyboardPaw(0) == .left)
        print("Discord control ambiguity, labels, idempotent mute, confirmation and pet activity tests passed")

        if CommandLine.arguments.count > 1 {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1104, pixelsHigh: 568, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!
            let context = NSGraphicsContext.current!.cgContext
            context.translateBy(x: 0, y: 568); context.scaleBy(x: 1, y: -1)
            PetDrawing.color(0x1e242b).setFill(); NSRect(x: 0, y: 0, width: 1104, height: 568).fill()
            for (row, style) in [PetStyle.keyboard, .bongo].enumerated() {
                for (column, theme) in PetTheme.allCases.enumerated() {
                    context.saveGState(); context.translateBy(x: CGFloat(column) * 368, y: CGFloat(row) * 284)
                    var preview = PetPose()
                    if column == 1 { preview.tap(.both, mouse: false, at: 1) }
                    PetDrawing.draw(in: NSRect(x: 0, y: 0, width: 368, height: 284), style: style, theme: theme, pose: preview, happy: column == 2)
                    context.restoreGState()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
    }
}
