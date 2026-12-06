import AppKit

/// The logo from assets/logo.svg as a template image: the OpenOats outer ring with a plus where the inner ring was.
/// Drawn in the SVG's 1024 coordinates, framed on the ring (172…852) with a little margin.
func logoImage(size: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
        let frame = NSAffineTransform()
        frame.scale(by: size / 740)
        frame.translateX(by: -142, yBy: -142)
        frame.concat()
        NSColor.black.set()
        let ring = NSBezierPath(ovalIn: NSRect(x: 213, y: 213, width: 598, height: 598))
        ring.lineWidth = 88
        ring.stroke()
        let plus = NSBezierPath()
        plus.move(to: NSPoint(x: 512, y: 362))
        plus.line(to: NSPoint(x: 512, y: 662))
        plus.move(to: NSPoint(x: 362, y: 512))
        plus.line(to: NSPoint(x: 662, y: 512))
        plus.lineWidth = 88
        plus.lineCapStyle = .round
        plus.stroke()
        return true
    }
    image.isTemplate = true
    return image
}
