import AppKit

/// Menu bar glyph: the app icon's three bars reduced to a one-colour template image (18pt, drawn as vectors so it is
/// crisp at every scale). Template rendering lets the menu bar tint it for light, dark and wallpaper-tinted bars.
/// Shapes carry the meaning because colour is gone: filled = running, longest = attention, hollow = unknown.
/// Attention adds a dot at the top right, where the short first bar leaves room.
enum MenuBarIcon {
    static let size = NSSize(width: 18, height: 18)
    static let normal = make(attention: false)
    static let attention = make(attention: true)

    static func image(attention: Bool) -> NSImage { attention ? Self.attention : normal }

    private static func make(attention: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            // Whole-point edges keep the glyph sharp on 1x displays; the hollow bar's hole stays 2px tall there.
            NSColor.black.setFill()
            NSBezierPath(roundedRect: NSRect(x: 2, y: 2, width: 9, height: 4), xRadius: 2, yRadius: 2).fill()
            NSBezierPath(roundedRect: NSRect(x: 2, y: 7, width: 14, height: 4), xRadius: 2, yRadius: 2).fill()
            let ring = NSBezierPath(roundedRect: NSRect(x: 2, y: 12, width: 8, height: 4), xRadius: 2, yRadius: 2)
            ring.append(NSBezierPath(roundedRect: NSRect(x: 3, y: 13, width: 6, height: 2), xRadius: 1, yRadius: 1))
            ring.windingRule = .evenOdd
            ring.fill()
            if attention { NSBezierPath(ovalIn: NSRect(x: 13, y: 1, width: 4, height: 4)).fill() }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = attention ? "Launch Board, 주의 필요" : "Launch Board"
        return image
    }
}
