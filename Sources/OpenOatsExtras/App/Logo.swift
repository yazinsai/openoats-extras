import AppKit

/// The logo from assets/logo.svg as a template image: two rings, with a plus badge cut into them at the top right.
/// Drawn in the SVG's 1024 coordinates, framed on the art (132…857 × 167…892) with a little margin. Strokes are a little
/// thicker than the SVG so it reads at menu bar size.
func logoImage(size: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
        guard let context = NSGraphicsContext.current else { return false }
        let frame = NSAffineTransform()
        frame.scale(by: size / 816)
        frame.translateX(by: -86.5, yBy: -121.5)
        frame.concat()
        func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> NSBezierPath { NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)) }
        NSColor.black.set()
        let outer = circle(472, 552, 299), inner = circle(472, 552, 140)
        outer.lineWidth = 92
        inner.lineWidth = 80
        outer.stroke()
        inner.stroke()
        context.compositingOperation = .clear
        circle(745, 279, 150).fill()
        context.compositingOperation = .sourceOver
        circle(745, 279, 112).fill()
        context.compositingOperation = .clear
        let plus = NSBezierPath()
        plus.move(to: NSPoint(x: 745, y: 222))
        plus.line(to: NSPoint(x: 745, y: 336))
        plus.move(to: NSPoint(x: 688, y: 279))
        plus.line(to: NSPoint(x: 802, y: 279))
        plus.lineWidth = 52
        plus.lineCapStyle = .round
        plus.stroke()
        return true
    }
    image.isTemplate = true
    return image
}
