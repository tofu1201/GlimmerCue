import AppKit

enum PetStyle: String, CaseIterable, Identifiable {
    case keyboard, bongo, pixel
    var id: Self { self }
    var name: String {
        switch self { case .keyboard: return "敲鍵盤貓"; case .bongo: return "邦鼓貓"; case .pixel: return "像素小貓" }
    }
    var canvas: NSSize { self == .pixel ? NSSize(width: 102, height: 90) : NSSize(width: 184, height: 142) }
}

enum PetTheme: String, CaseIterable, Identifiable {
    case cream, midnight, mint
    var id: Self { self }
    var name: String {
        switch self { case .cream: return "奶油"; case .midnight: return "夜貓"; case .mint: return "薄荷" }
    }
    var fur: NSColor {
        PetDrawing.color(self == .cream ? 0xfff2dd : self == .midnight ? 0x606477 : 0xcce8dc)
    }
    var ink: NSColor { PetDrawing.color(self == .midnight ? 0x242634 : 0x3b3949) }
    var face: NSColor { PetDrawing.color(self == .midnight ? 0xf6ebd7 : 0x3b3949) }
}

enum PetSize: String, CaseIterable, Identifiable {
    case small, regular, large
    var id: Self { self }
    var name: String {
        switch self { case .small: return "小巧"; case .regular: return "標準"; case .large: return "大隻" }
    }
    var factor: CGFloat { self == .small ? 0.8 : self == .large ? 1.25 : 1 }
}

struct PetPaw: OptionSet {
    let rawValue: Int
    static let left = Self(rawValue: 1)
    static let right = Self(rawValue: 2)
    static let both: Self = [.left, .right]
}

struct PetPose {
    private static let leftHandCodes: Set<UInt16> = [0,1,2,3,5,6,7,8,9,12,13,14,15,17,18,19,20,21,22,23,50]
    private(set) var paws: PetPaw = []
    private(set) var combo = 0
    private(set) var mouse = false
    private var lastTap = -Double.infinity

    mutating func tap(_ paws: PetPaw, mouse: Bool, at now: Double) {
        self.paws = paws
        self.mouse = mouse
        combo = now - lastTap < 1.2 ? min(999, combo + 1) : 1
        lastTap = now
    }
    mutating func release() { paws = [] }
    mutating func rest() { paws = []; combo = 0 }

    static func keyboardPaw(_ code: UInt16) -> PetPaw {
        if code == 49 { return .both }
        return leftHandCodes.contains(code) ? .left : .right
    }
}

enum PetDrawing {
    static func color(_ rgb: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    static func draw(in bounds: NSRect, style: PetStyle, theme: PetTheme, pose: PetPose, happy: Bool) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: bounds.width / 184, y: bounds.height / 142)
        let ink = theme.ink, fur = theme.fur
        func shape(_ path: NSBezierPath, fill: NSColor, line: CGFloat = 2.6) {
            fill.setFill(); path.fill(); ink.setStroke(); path.lineWidth = line; path.lineJoinStyle = .round; path.stroke()
        }
        func oval(_ rect: NSRect, fill: NSColor, outline: Bool = true) {
            let path = NSBezierPath(ovalIn: rect)
            if outline { shape(path, fill: fill) } else { fill.setFill(); path.fill() }
        }
        func line(_ points: [NSPoint], color: NSColor, width: CGFloat = 2) {
            guard let first = points.first else { return }
            let path = NSBezierPath(); path.move(to: first)
            for point in points.dropFirst() { path.line(to: point) }
            path.lineWidth = width; path.lineCapStyle = .round; color.setStroke(); path.stroke()
        }
        color(0x111522).withAlphaComponent(0.16).setFill()
        NSBezierPath(ovalIn: NSRect(x: 15, y: 125, width: 154, height: 12)).fill()
        let body = NSBezierPath()
        body.move(to: NSPoint(x: 33, y: 106))
        body.curve(to: NSPoint(x: 30, y: 42), controlPoint1: NSPoint(x: 24, y: 86), controlPoint2: NSPoint(x: 24, y: 58))
        body.line(to: NSPoint(x: 35, y: 15)); body.line(to: NSPoint(x: 60, y: 30))
        body.curve(to: NSPoint(x: 112, y: 30), controlPoint1: NSPoint(x: 76, y: 24), controlPoint2: NSPoint(x: 97, y: 24))
        body.line(to: NSPoint(x: 136, y: 13)); body.line(to: NSPoint(x: 143, y: 44))
        body.curve(to: NSPoint(x: 145, y: 106), controlPoint1: NSPoint(x: 153, y: 62), controlPoint2: NSPoint(x: 151, y: 89))
        body.close(); shape(body, fill: fur)
        let ear = NSBezierPath()
        ear.move(to: NSPoint(x: 37, y: 24)); ear.line(to: NSPoint(x: 39, y: 42)); ear.line(to: NSPoint(x: 51, y: 33)); ear.close()
        color(0xeaa6b2).setFill(); ear.fill()
        let ear2 = NSBezierPath()
        ear2.move(to: NSPoint(x: 131, y: 24)); ear2.line(to: NSPoint(x: 121, y: 34)); ear2.line(to: NSPoint(x: 137, y: 42)); ear2.close(); ear2.fill()
        if happy {
            line([.init(x: 58,y: 62),.init(x: 63,y: 58),.init(x: 68,y: 62)], color: theme.face, width: 2.5)
            line([.init(x: 106,y: 62),.init(x: 111,y: 58),.init(x: 116,y: 62)], color: theme.face, width: 2.5)
        } else {
            oval(NSRect(x: 61,y: 55,width: 5,height: 9),fill:theme.face,outline:false)
            oval(NSRect(x: 109,y: 55,width: 5,height: 9),fill:theme.face,outline:false)
        }
        oval(NSRect(x: 45,y: 68,width: 15,height: 6),fill:color(0xe3a1aa).withAlphaComponent(0.6),outline:false)
        oval(NSRect(x: 116,y: 68,width: 15,height: 6),fill:color(0xe3a1aa).withAlphaComponent(0.6),outline:false)
        line([.init(x: 81,y: 68),.init(x: 87,y: 72),.init(x: 93,y: 68)],color:theme.face)
        line([.init(x: 87,y: 72),.init(x: 87,y: 76),.init(x: 82,y: 79),.init(x: 77,y: 76)],color:theme.face)
        line([.init(x: 87,y: 76),.init(x: 92,y: 79),.init(x: 97,y: 76)],color:theme.face)
        if style == .bongo {
            for (x,width) in [(CGFloat(19),CGFloat(67)),(CGFloat(98),CGFloat(66))] {
                shape(NSBezierPath(roundedRect:NSRect(x:x+3,y:102,width:width-6,height:29),xRadius:9,yRadius:9),fill:color(0xb88467))
                oval(NSRect(x:x,y:92,width:width,height:22),fill:color(0xefd1a4))
                line([.init(x:x+13,y:115),.init(x:x+15,y:128)],color:color(0xf8ddbc),width:2)
                line([.init(x:x+width-13,y:115),.init(x:x+width-15,y:128)],color:color(0xf8ddbc),width:2)
            }
        } else {
            let keys = NSBezierPath()
            keys.move(to:.init(x:18,y:103));keys.line(to:.init(x:133,y:103));keys.line(to:.init(x:145,y:130));keys.line(to:.init(x:7,y:130));keys.close()
            shape(keys,fill:color(0x414959))
            for row in 0..<3 {
                for column in 0..<10 {
                    let pressed = column<5 ? pose.paws.contains(.left) : pose.paws.contains(.right) && !pose.mouse
                    (pressed ? color(0xa7e5c9) : color(0x798291)).setFill()
                    NSBezierPath(roundedRect:NSRect(x:20+CGFloat(column)*11-CGFloat(row)*2,y:108+CGFloat(row)*6,width:8,height:4),xRadius:1,yRadius:1).fill()
                }
            }
            shape(NSBezierPath(roundedRect:NSRect(x:153,y:101,width:23,height:30),xRadius:11,yRadius:11),fill:pose.mouse && !pose.paws.isEmpty ? color(0xa7e5c9) : color(0xd8dfdf))
            line([.init(x:164.5,y:105),.init(x:164.5,y:114)],color:ink,width:1.5)
        }
        let leftDown = pose.paws.contains(.left), rightDown = pose.paws.contains(.right)
        let rightX: CGFloat = style == .keyboard && pose.mouse ? 144 : 115
        oval(NSRect(x: 36,y:leftDown ? 89 : 79,width:31,height:24),fill:fur)
        oval(NSRect(x:rightX,y:rightDown ? 89 : 78,width:31,height:24),fill:fur)
        for x in [CGFloat(45),rightX+9] {
            let down = x<80 ? leftDown : rightDown
            line([.init(x:x,y:(down ? 104 : 94)),.init(x:x,y:(down ? 108 : 98))],color:ink,width:1.1)
            line([.init(x:x+7,y:(down ? 104 : 94)),.init(x:x+7,y:(down ? 108 : 98))],color:ink,width:1.1)
        }
        if leftDown { line([.init(x:23,y:84),.init(x:18,y:78)],color:color(0xa4e2c4),width:3) }
        if rightDown { line([.init(x:157,y:84),.init(x:163,y:78)],color:color(0xa4e2c4),width:3) }
        if happy {
            let heart=NSBezierPath()
            heart.move(to:.init(x:157,y:34));heart.curve(to:.init(x:157,y:21),controlPoint1:.init(x:140,y:24),controlPoint2:.init(x:149,y:13))
            heart.curve(to:.init(x:157,y:34),controlPoint1:.init(x:167,y:12),controlPoint2:.init(x:175,y:23));heart.close()
            color(0xefb2c2).setFill();heart.fill()
        } else if pose.combo >= 5 {
            let text="×\(pose.combo)" as NSString
            text.draw(at:NSPoint(x:145,y:44),withAttributes:[.font:NSFont.roundedPetFont,.foregroundColor:color(0xcde9df)])
        }
    }
}

private extension NSFont {
    static var roundedPetFont: NSFont { .monospacedDigitSystemFont(ofSize: 11, weight: .semibold) }
}
