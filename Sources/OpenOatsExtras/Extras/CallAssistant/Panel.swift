import AppKit

// The Call Assistant's floating panel: a brief box until a brief is pasted, then the agenda clock, cards, the checklist
// and the last words heard.

private let panelWidth: CGFloat = 340
private let testHooks = ProcessInfo.processInfo.environment
/// Yellow that stays readable on a light panel.
private let amber = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .systemYellow : NSColor(srgbRed: 0.7, green: 0.45, blue: 0, alpha: 1) }
private let kindNames: [CardKind: (String, NSColor)] = [
    .askNext: ("Ask next", .systemBlue), .needsReply: ("Needs a reply", .systemOrange), .probe: ("Probe", .systemPurple),
    .fromBrief: ("From your brief", .systemGreen), .headsUp: ("Heads-up", amber),
]

/// Floats over the call without taking focus, and is marked to stay out of screen sharing and screenshots.
@available(macOS 26, *)
final class AssistantPanel: NSPanel {
    let meeting: URL
    var onClose: (() -> Void)?
    private(set) var assistant: CallAssistant?
    private let stack = NSStackView()
    private let hint = NSTextField(wrappingLabelWithString: "Paste a brief for this call to start the assistant. Lines starting with “- [ ]” become your checklist, "
                                   + "and “## Agenda” lines like “- 5m Demo” start a clock.")
    private let briefScroll = NSScrollView()
    private let clock = ClockView()
    private let cards = CardsView()
    private let checklist = ChecklistView()
    private var tick: Timer?
    private let heard = NSTextField(wrappingLabelWithString: "")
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
        for label in [hint, heard, status] { label.font = .systemFont(ofSize: 11); label.textColor = .secondaryLabelColor }
        status.textColor = .systemRed
        cards.onEvent = { [weak self] in self?.assistant?.send($0) }
        checklist.onToggle = { [weak self] in self?.assistant?.send(.toggle($0)) }

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        for view in [clock, hint, briefScroll, cards, checklist, heard, status] as [NSView] {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalToConstant: panelWidth - 20).isActive = true
        }
        contentView = stack
        refresh()
        if let screen = NSScreen.main?.visibleFrame { setFrameTopLeftPoint(NSPoint(x: screen.maxX - panelWidth - 20, y: screen.maxY - 20)) }
        setFrameAutosaveName("Call Assistant")  // back where you last put it, on whichever display
        fit()
        // Test hook: a brief file "pasted" on open, for checks on a Mac nobody is at.
        if let file = testHooks["OPENOATS_EXTRAS_TEST_BRIEF"], let text = try? String(contentsOfFile: file, encoding: .utf8) {
            DispatchQueue.main.async { self.begin(with: text) }
        }
    }

    override var canBecomeKey: Bool { true }  // for typing and pasting the brief

    override func close() {
        tick?.invalidate()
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
        if !assistant.brief.agenda.isEmpty {
            tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateClock()
                    self?.snapshot()
                }
            }
        }
        refresh()
    }

    private func updateClock() {
        guard let assistant else { return }
        clock.agenda = assistant.brief.agenda
        clock.pace = pace(assistant.brief, elapsed: assistant.elapsed, said: assistant.board.segment)
    }

    private func refresh() {
        if assistant?.done == true { return close() }  // the call is over: no recap, just go
        let started = assistant != nil
        hint.isHidden = started
        briefScroll.isHidden = started
        cards.isHidden = !started
        heard.isHidden = !started
        clock.isHidden = assistant?.brief.agenda.isEmpty ?? true
        cards.cards = assistant?.board.cards ?? []
        checklist.items = assistant?.board.items ?? []
        checklist.isHidden = checklist.items.isEmpty
        heard.attributedStringValue = heardText()
        let message = assistant?.status ?? ""
        status.stringValue = message
        status.isHidden = ["", "Listening", "Starting…"].contains(message)
        if started { updateClock() }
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

    /// The last two finished lines, then whatever is still being heard on each side.
    private func heardText() -> NSAttributedString {
        guard let assistant else { return NSAttributedString() }
        let out = NSMutableAttributedString()
        func add(_ speaker: Speaker, _ text: String, _ color: NSColor) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            let tail = text.count > 160 ? "…" + text.suffix(160) : text
            out.append(NSAttributedString(string: speaker.rawValue + ": ", attributes: [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: color]))
            out.append(NSAttributedString(string: tail, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: color]))
        }
        for line in assistant.lines.suffix(2) { add(line.speaker, line.text, .secondaryLabelColor) }
        for speaker in [Speaker.you, .them] {
            if let text = assistant.volatile[speaker], !text.isEmpty { add(speaker, text, .tertiaryLabelColor) }
        }
        return out.length > 0 ? out : NSAttributedString(string: "Listening…", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor])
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

/// The top cards, "+N more", and what clicking and dragging do: a click dismisses, a drag onto a top slot pins there.
@available(macOS 26, *)
private final class CardsView: NSView {
    var cards: [Card] = [] {
        didSet {
            let known = Set(oldValue.map(\.id))
            let urgent = onScreen(cards).top.filter { !known.contains($0.id) && $0.urgency == 3 && !oldValue.isEmpty }
            if !urgent.isEmpty { highlight(urgent.map(\.id)) }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    var onEvent: ((BoardEvent) -> Void)?

    private var expanded = false
    private var fresh: [String: Date] = [:]  // new urgent cards, highlighted until the date
    private var pulseStart = Date.distantPast
    private var drag: (id: String, from: NSPoint, at: NSPoint)?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: layout().height) }

    private func textAttributes(small: Bool) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: small ? 11 : 13, weight: small ? .regular : .medium), .foregroundColor: NSColor.labelColor]
    }

    /// Where everything goes: the top cards (index = slot), the "+N more" row, and the folded cards when open.
    private func layout() -> (items: [(card: Card, rect: NSRect, slot: Int?)], more: NSRect, height: CGFloat) {
        let (top, rest) = onScreen(cards)
        let width = max(bounds.width, panelWidth - 20)
        var items: [(Card, NSRect, Int?)] = [], y: CGFloat = 0
        func place(_ card: Card, slot: Int?) {
            let text = NSAttributedString(string: card.text, attributes: textAttributes(small: slot == nil))
            let height = ceil(text.boundingRect(with: NSSize(width: width - 20, height: 400), options: [.usesLineFragmentOrigin]).height) + (slot == nil ? 26 : 30)
            items.append((card, NSRect(x: 0, y: y, width: width, height: height), slot))
            y += height + 6
        }
        for (i, card) in top.enumerated() { place(card, slot: i) }
        var more = NSRect.zero
        if !rest.isEmpty {
            more = NSRect(x: 0, y: y, width: width, height: 18)
            y += 22
            if expanded { rest.forEach { place($0, slot: nil) } }
        }
        if top.isEmpty { y = 18 }
        return (items, more, y)
    }

    override func draw(_ dirtyRect: NSRect) {
        let (items, more, _) = layout()
        if items.isEmpty {
            ("Cards appear as the call goes." as NSString).draw(at: .zero, withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor])
        }
        let pulse = max(0, 1 - Date().timeIntervalSince(pulseStart) / 0.9)
        for (card, rect, slot) in items where card.id != drag?.id {
            drawCard(card, in: rect, small: slot == nil, pulse: fresh[card.id].map { $0 > Date() } == true ? pulse : nil)
        }
        if more != .zero {
            let label = expanded ? "Hide" : "+\(onScreen(cards).more.count) more"
            (label as NSString).draw(at: NSPoint(x: more.minX + 2, y: more.minY + 2), withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor])
        }
        if let drag, let item = items.first(where: { $0.card.id == drag.id }) {
            if let slot = slot(at: drag.at, in: items) {
                NSColor.controlAccentColor.setStroke()
                let target = NSBezierPath(roundedRect: items[slot].rect.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
                target.lineWidth = 2
                target.stroke()
            }
            let moved = item.rect.offsetBy(dx: drag.at.x - drag.from.x, dy: drag.at.y - drag.from.y)
            drawCard(item.card, in: moved, small: item.slot == nil, pulse: nil, alpha: 0.85)
        }
    }

    /// `pulse`: nil for an ordinary card; otherwise a highlighted new urgent card, with the border pulse fading 1 → 0.
    private func drawCard(_ card: Card, in rect: NSRect, small: Bool, pulse: Double?, alpha: CGFloat = 1) {
        let (name, color) = kindNames[card.kind]!
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        NSColor.controlBackgroundColor.withAlphaComponent(alpha).setFill()
        shape.fill()
        // A heads-up is about you, not them, so it keeps a faint tint of its own.
        if pulse != nil || card.kind == .headsUp {
            color.withAlphaComponent((pulse != nil ? 0.16 : 0.1) * alpha).setFill()
            shape.fill()
        }
        (card.urgency == 3 ? color : NSColor.separatorColor).withAlphaComponent((pulse.map { 0.5 + 0.5 * $0 } ?? 0.6) * alpha).setStroke()
        shape.lineWidth = 1 + 2 * CGFloat(pulse ?? 0)
        shape.stroke()
        let label = ([name] + (card.who.isEmpty ? [] : [card.who]) + (card.state.isPinned ? ["pinned"] : [])).joined(separator: " · ").uppercased()
        (label as NSString).draw(at: NSPoint(x: rect.minX + 10, y: rect.minY + 6),
                                 withAttributes: [.font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: color.withAlphaComponent(alpha)])
        NSAttributedString(string: card.text, attributes: textAttributes(small: small))
            .draw(with: NSRect(x: rect.minX + 10, y: rect.minY + 20, width: rect.width - 20, height: rect.height - 24), options: [.usesLineFragmentOrigin])
    }

    /// The top slot under a point that takes a dropped card: one not holding a pinned card.
    private func slot(at point: NSPoint, in items: [(card: Card, rect: NSRect, slot: Int?)]) -> Int? {
        items.first { $0.slot != nil && !$0.card.state.isPinned && $0.rect.contains(point) }?.slot
    }

    private func highlight(_ ids: [String]) {
        let until = Date().addingTimeInterval(8)
        for id in ids { fresh[id] = until }
        pulseStart = Date()
        var ticks = 0
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            ticks += 1
            self?.needsDisplay = true
            if ticks > 30 { timer.invalidate() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.1) { [weak self] in self?.needsDisplay = true }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let (items, more, _) = layout()
        if more.contains(p) {
            expanded.toggle()
            invalidateIntrinsicContentSize()
            needsDisplay = true
            (window as? AssistantPanel)?.fit()
        } else if let item = items.first(where: { $0.rect.contains(p) }) {
            drag = (item.card.id, p, p)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard drag != nil else { return }
        drag!.at = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let d = drag else { return }
        drag = nil
        needsDisplay = true
        if hypot(d.at.x - d.from.x, d.at.y - d.from.y) < 4 {
            onEvent?(.dismiss(d.id))
        } else if let slot = slot(at: d.at, in: layout().items) {
            onEvent?(.pin(d.id, slot: slot))
        }
    }
}

/// The agenda clock: time into the call against the plan, the segment the talk is in, and how far over it runs.
/// Neutral on time, amber when the segment runs clearly over, red in the last minutes of the plan and past it.
@available(macOS 26, *)
private final class ClockView: NSView {
    var pace: Pace? { didSet { if pace != oldValue { needsDisplay = true } } }
    var agenda: [Brief.Segment] = []

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 24) }

    override func draw(_ dirtyRect: NSRect) {
        guard let p = pace else { return }
        let tone: NSColor = p.late ? .systemRed : p.behind ? amber : .secondaryLabelColor
        let time = NSAttributedString(string: "\(clock(p.elapsed)) / \(clock(p.planned))", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: p.late ? NSColor.systemRed : NSColor.labelColor])
        time.draw(at: .zero)
        var right = ""
        if p.behind { right = "+" + (p.over >= 60 ? "\(Int(p.over / 60))m" : "\(Int(p.over))s") + " over" }
        let overText = NSAttributedString(string: right, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: tone])
        overText.draw(at: NSPoint(x: bounds.width - overText.size().width, y: 1))
        let titleX = time.size().width + 10
        let name = agenda[p.segment].title.split(separator: ":").first ?? ""  // "Reveal" of "Reveal: the walkthrough"
        let title = NSAttributedString(string: "\(p.segment + 1)/\(agenda.count)  \(name)", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: p.behind || p.late ? tone : NSColor.secondaryLabelColor,
            .paragraphStyle: { let s = NSMutableParagraphStyle(); s.lineBreakMode = .byTruncatingTail; return s }()])
        title.draw(with: NSRect(x: titleX, y: 1, width: bounds.width - titleX - overText.size().width - 8, height: 15), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        // The bar: the whole planned call, with a notch where each segment ends.
        let bar = NSRect(x: 0, y: 19, width: bounds.width, height: 3)
        NSColor.separatorColor.setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        (p.late || p.behind ? tone : NSColor.controlAccentColor).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: bar.minY, width: bar.width * min(1, p.elapsed / max(1, p.planned)), height: 3), xRadius: 1.5, yRadius: 1.5).fill()
        NSColor.windowBackgroundColor.setFill()
        var end = 0.0
        for segment in agenda.dropLast() {
            end += segment.minutes * 60
            NSRect(x: bar.width * end / p.planned - 1, y: bar.minY, width: 2, height: 3).fill()
        }
    }
}

/// The checklist ledger: ○ open, ◐ raised with no owner or date yet, ✓ done, with the outcome on the right.
/// A click ticks or unticks a row, and the model leaves that row alone from then on.
private final class ChecklistView: NSView {
    var items: [Item] = [] { didSet { if items != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    var onToggle: ((String) -> Void)?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: layout().height) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private let font = NSFont.systemFont(ofSize: 11)
    private let wrap: NSParagraphStyle = { let s = NSMutableParagraphStyle(); s.lineBreakMode = .byWordWrapping; return s }()

    /// Each row's rect and its text and outcome. What's still open comes first, at most two lines a row; done rows sink to one line.
    private func layout() -> (rows: [(item: Item, rect: NSRect, text: NSAttributedString, outcome: NSAttributedString)], height: CGFloat) {
        let width = max(bounds.width, panelWidth - 20)
        var rows: [(Item, NSRect, NSAttributedString, NSAttributedString)] = [], y: CGFloat = 18
        for item in items.filter({ $0.status != .done }) + items.filter({ $0.status == .done }) {
            let outcome = NSAttributedString(string: item.outcome, attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor])
            let text = NSAttributedString(string: item.text, attributes: [.font: font, .paragraphStyle: wrap,
                                                                          .foregroundColor: item.status == .done ? NSColor.secondaryLabelColor : NSColor.labelColor])
            let textWidth = width - 16 - (item.outcome.isEmpty ? 0 : min(120, ceil(outcome.size().width)) + 8)
            let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
            let height = min(ceil(text.boundingRect(with: NSSize(width: textWidth, height: 400), options: [.usesLineFragmentOrigin]).height), lineHeight * (item.status == .done ? 1 : 2)) + 5
            rows.append((item, NSRect(x: 0, y: y, width: width, height: height), text, outcome))
            y += height
        }
        return (rows, y)
    }

    override func draw(_ dirtyRect: NSRect) {
        let (rows, _) = layout()
        let done = items.filter { $0.status == .done }.count
        ("CHECKLIST  \(done)/\(items.count) DONE" as NSString).draw(at: NSPoint(x: 0, y: 2), withAttributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor])
        let marks: [Item.Status: (String, NSColor)] = [.open: ("○", .tertiaryLabelColor), .raised: ("◐", amber), .done: ("✓", .systemGreen)]
        for (item, rect, text, outcome) in rows {
            let (mark, color) = marks[item.status]!
            (mark as NSString).draw(at: NSPoint(x: rect.minX, y: rect.minY + 1), withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: color])
            let outcomeWidth = item.outcome.isEmpty ? 0 : min(120, ceil(outcome.size().width))
            if outcomeWidth > 0 {
                outcome.draw(with: NSRect(x: rect.maxX - outcomeWidth, y: rect.minY + 2, width: outcomeWidth, height: 14), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
            text.draw(with: NSRect(x: rect.minX + 16, y: rect.minY + 1, width: rect.width - 16 - (outcomeWidth > 0 ? outcomeWidth + 8 : 0), height: rect.height - 1),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let row = layout().rows.first(where: { $0.rect.contains(p) }) { onToggle?(row.item.id) }
    }
}
