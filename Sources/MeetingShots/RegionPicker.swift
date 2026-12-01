import AppKit

private final class PickerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

private final class PickerView: NSView {
    var origin: NSPoint?
    var selection = NSRect.zero
    var done: ((NSRect?) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.4).setFill()
        bounds.fill()
        guard !selection.isEmpty else {
            let text = "Drag over the part of the screen to watch. Esc to cancel." as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 24, weight: .medium), .foregroundColor: NSColor.white]
            let size = text.size(withAttributes: attrs)
            text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY), withAttributes: attrs)
            return
        }
        NSColor.clear.setFill()
        selection.fill(using: .copy)
        NSColor.white.setStroke()
        NSBezierPath(rect: selection).stroke()
    }

    override func mouseDown(with event: NSEvent) { origin = convert(event.locationInWindow, from: nil) }

    override func mouseDragged(with event: NSEvent) {
        guard let o = origin else { return }
        let p = convert(event.locationInWindow, from: nil)
        selection = NSRect(x: min(o.x, p.x), y: min(o.y, p.y), width: abs(o.x - p.x), height: abs(o.y - p.y)).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { done?(selection.width >= 50 && selection.height >= 50 ? selection : nil) }

    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { done?(nil) } }
}

/// Dims every screen and lets the user drag a rectangle on one of them.
final class RegionPicker {
    private var windows: [NSWindow] = []

    func pick(_ completion: @escaping (Region?) -> Void) {
        for screen in NSScreen.screens {
            let window = PickerWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.isReleasedWhenClosed = false
            let view = PickerView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.done = { [weak self] rect in
                self?.windows.forEach { $0.close() }
                self?.windows = []
                guard let rect, let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else { return completion(nil) }
                // AppKit measures from the bottom-left, screen capture from the top-left.
                completion(Region(displayID: id, rect: CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)))
            }
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(view)
            windows.append(window)
        }
        NSCursor.crosshair.set()
        NSApp.activate(ignoringOtherApps: true)
    }
}
