import AppKit

/// The logo as a template image: OpenOats' menu bar glyph (same canvas, outer ring and stroke) with a plus where its
/// inner ring is, so the two sit side by side at the same size and weight. `size` is the width; 18 is the menu bar.
func logoImage(size: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size * 16 / 18), flipped: false) { _ in
        let scale = NSAffineTransform()
        scale.scale(by: size / 18)
        scale.concat()
        NSColor.black.set()
        let ring = NSBezierPath(ovalIn: NSRect(x: 2.25, y: 1.25, width: 13.5, height: 13.5))
        ring.lineWidth = 1.5
        ring.stroke()
        // Same span as OpenOats' inner ring (5.5 wide plus its stroke).
        NSRect(x: 8.25, y: 4.5, width: 1.5, height: 7).fill()
        NSRect(x: 5.5, y: 7.25, width: 7, height: 1.5).fill()
        return true
    }
    image.isTemplate = true
    return image
}
