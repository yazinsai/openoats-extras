import AppKit

// The Call Assistant's floating panel: a brief box until a brief is pasted, then what to say to the last question.

private let panelWidth: CGFloat = 400
private let testHooks = ProcessInfo.processInfo.environment

/// Floats over the call without taking focus, and is marked to stay out of screen sharing and screenshots.
@available(macOS 26, *)
final class AssistantPanel: NSPanel {
    let meeting: URL
    var onClose: (() -> Void)?
    private(set) var assistant: CallAssistant?
    private let stack = NSStackView()
    private let hint = NSTextField(wrappingLabelWithString: "Paste a brief for this call to start. When they ask something, what to say shows here. "
                                   + "Your own answers go under “## Answers”, each below a “### question” line.")
    private let briefScroll = NSScrollView()
    private let idle = NSTextField(wrappingLabelWithString: "Listening")
    private let question = NSTextField(wrappingLabelWithString: "")
    private let say = NSTextField(wrappingLabelWithString: "")
    private let points = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")

    init(meeting: URL) {
        self.meeting = meeting
        super.init(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 200),
                   styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Call Assistant"
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let brief = BriefView(frame: NSRect(x: 0, y: 0, width: panelWidth - 20, height: 110))
        brief.isRichText = false
        brief.font = .systemFont(ofSize: 12)
        brief.autoresizingMask = [.width]
        brief.onPaste = { [weak self, weak brief] in self?.begin(with: brief?.string ?? "") }
        briefScroll.documentView = brief
        briefScroll.hasVerticalScroller = true
        briefScroll.borderType = .bezelBorder
        briefScroll.heightAnchor.constraint(equalToConstant: 110).isActive = true
        for label in [hint, idle, question, status] { label.font = .systemFont(ofSize: 11); label.textColor = .secondaryLabelColor }
        status.textColor = .systemRed
        say.font = .systemFont(ofSize: 20, weight: .semibold)
        points.font = .systemFont(ofSize: 15)
        for label in [hint, idle, question, say, points, status] { label.preferredMaxLayoutWidth = panelWidth - 20 }

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        for view in [hint, briefScroll, idle, question, say, points, status] as [NSView] {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalToConstant: panelWidth - 20).isActive = true
        }
        contentView = stack
        refresh()
        if let screen = NSScreen.main?.visibleFrame { setFrameTopLeftPoint(NSPoint(x: screen.maxX - panelWidth - 20, y: screen.maxY - 20)) }
        // Back where you last put it. AppKit moves the saved frame to the display in use, so put it back on its own if that is connected.
        let saved = (defaults.string(forKey: "NSWindow Frame Call Assistant") ?? "").split(separator: " ").compactMap { Double($0) }
        setFrameAutosaveName("Call Assistant")
        if saved.count >= 4 {
            let topLeft = NSPoint(x: saved[0], y: saved[1] + saved[3])
            if NSScreen.screens.contains(where: { $0.frame.contains(NSPoint(x: topLeft.x + panelWidth / 2, y: topLeft.y - 10)) }) { setFrameTopLeftPoint(topLeft) }
        }
        fit()
        // Test hook: a brief file "pasted" on open, for checks on a Mac nobody is at.
        if let file = testHooks["OPENOATS_EXTRAS_TEST_BRIEF"], let text = try? String(contentsOfFile: file, encoding: .utf8) {
            DispatchQueue.main.async { self.begin(with: text) }
        }
    }

    override var canBecomeKey: Bool { true }  // for typing and pasting the brief

    override func close() {
        setFrameAutosaveName("")  // frees the name for the next call's panel; the position is already saved
        if let assistant, !assistant.done { Task { await assistant.stop() } }
        onClose?()
        onClose = nil
        super.close()
    }

    fileprivate func begin(with brief: String) {
        guard assistant == nil, !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let assistant = CallAssistant(meeting: meeting, brief: brief)
        self.assistant = assistant
        assistant.onChange = { [weak self] in self?.refresh() }
        Task { await assistant.start() }
        refresh()
    }

    private func refresh() {
        if assistant?.done == true { return close() }  // the call is over: no recap, just go
        let answer = assistant?.answer
        hint.isHidden = assistant != nil
        briefScroll.isHidden = assistant != nil
        idle.isHidden = assistant == nil || answer != nil
        question.stringValue = answer?.question ?? ""
        say.stringValue = answer?.say ?? ""
        points.stringValue = (answer?.points ?? []).map { "• " + $0 }.joined(separator: "\n")
        for label in [question, say, points] { label.isHidden = label.stringValue.isEmpty }
        let message = assistant?.status ?? ""
        status.stringValue = message
        status.isHidden = ["", "Listening", "Starting…"].contains(message)
        fit()
        snapshot()
    }

    /// Test hook: screen capture can't see this panel (sharingType .none), so it can draw itself to a PNG.
    private func snapshot() {
        guard let path = testHooks["OPENOATS_EXTRAS_TEST_SNAPSHOT"], let view = contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds), let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {  // the window's background under the views
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        view.displayIgnoringOpacity(view.bounds, in: context)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }

    /// Grows or shrinks to the content, keeping the top edge where it is.
    func fit() {
        let top = frame.maxY
        setContentSize(NSSize(width: panelWidth, height: stack.fittingSize.height))
        setFrameTopLeftPoint(NSPoint(x: frame.minX, y: top))
    }
}

/// Pasting is what starts the assistant; typing alone does not.
private final class BriefView: NSTextView {
    var onPaste: (() -> Void)?
    override func paste(_ sender: Any?) {
        super.paste(sender)
        onPaste?()
    }
}
