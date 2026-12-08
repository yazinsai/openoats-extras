import AppKit
import QuartzCore

// The teleprompter's floating strip: one dark, see-through window onto the script, scrolled so your place sits on the eye line.
// It only draws `Prompter` state; every change goes through `Teleprompter.send`.

private let hooks = ProcessInfo.processInfo.environment
private func white(_ alpha: CGFloat) -> NSColor { NSColor(white: 1, alpha: alpha) }
private let amber = NSColor(srgbRed: 1, green: 0xC5 / 255, blue: 0x6B / 255, alpha: 1)
private let sky = NSColor(srgbRed: 0x7C / 255, green: 0xC4 / 255, blue: 1, alpha: 1)
private let radius: CGFloat = 18, sidePadding: CGFloat = 28
private let eyeLine: CGFloat = 0.32, fadeTop: CGFloat = 0.22, fadeBottom: CGFloat = 0.18
/// The lens, bottom to top: clear at the edges, eased so text is nearly gone before it reaches them.
private let fadeStops: [(at: CGFloat, alpha: CGFloat)] = [(0, 0), (fadeBottom * 0.5, 0.2), (fadeBottom, 1), (1 - fadeTop, 1), (1 - fadeTop * 0.5, 0.2), (1, 0)]
private let unread = white(0.92), read = white(0.32)
private let pillFont = NSFont.systemFont(ofSize: 13, weight: .medium)
private extension NSAttributedString.Key { static let pill = NSAttributedString.Key("teleprompterPill") }

/// A cue pill's colours: text, background.
private func pillColors(_ kind: CueKind, dim: Bool) -> (NSColor, NSColor) {
    let base: NSColor = kind == .click ? amber : kind == .screen ? sky : white(0.7)
    let fill = kind == .other ? white(0.10) : base.withAlphaComponent(0.14)
    return dim ? (base.withAlphaComponent(base.alphaComponent * 0.45), fill.withAlphaComponent(fill.alphaComponent * 0.45)) : (base, fill)
}

var fontSize: CGFloat {
    get { CGFloat(defaults.object(forKey: "teleprompter.fontSize") as? Double ?? 26) }
    set { defaults.set(Double(min(40, max(18, newValue))), forKey: "teleprompter.fontSize") }
}

/// What the panel asks of whoever owns it.
@MainActor protocol PrompterPanelOwner: AnyObject {
    func paste(_ text: String)
    func restart()
    func hidePanel()
}

@available(macOS 26, *)
final class PrompterPanel: NSPanel {
    weak var owner: PrompterPanelOwner?
    private(set) var prompter: Teleprompter?
    private let root = NSVisualEffectView()
    private let lens = NSView()
    private let fade = CAGradientLayer()
    private let scroll = PromptScrollView()
    private let text: PromptTextView
    private let layoutManager = PillLayoutManager()
    private let progress = ProgressLine()
    private let dot = ListeningDot()
    private let controls = NSStackView()
    private let hairline = Hairline()
    private let empty = NSStackView()
    private var jumpButton: NSButton!
    private var followButton: NSButton!
    /// Each token's characters in the text (NSNotFound for tokens folded away), and each folded passage's line.
    private var ranges: [NSRange] = []
    private var folds: [(passage: Int, range: NSRange)] = []
    private var builtWidth: CGFloat = 0
    private var resume: DispatchWorkItem?

    init() {
        let storage = NSTextStorage()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        text = PromptTextView(frame: .zero, textContainer: container)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 640, height: 200), styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        // A titled window with its title bar hidden: borderless windows get no resize edges from macOS.
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(b)?.isHidden = true }
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        appearance = NSAppearance(named: .darkAqua)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        minSize = NSSize(width: 360, height: 120)

        root.material = .hudWindow
        root.state = .active
        root.blendingMode = .behindWindow
        root.maskImage = NSImage(size: NSSize(width: radius * 2 + 1, height: radius * 2 + 1), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }.then { $0.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius); $0.resizingMode = .stretch }
        contentView = root

        lens.wantsLayer = true
        fade.colors = fadeStops.map { NSColor(white: 0, alpha: $0.alpha).cgColor }
        fade.locations = fadeStops.map { NSNumber(value: Double($0.at)) }  // layer y runs bottom up
        lens.layer?.mask = fade
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.documentView = text
        scroll.onUserScroll = { [weak self] in self?.userScrolled() }
        text.drawsBackground = false
        text.isEditable = false
        text.isSelectable = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.wantsLayer = true
        text.onClick = { [weak self] index in self?.clicked(at: index) }
        lens.addSubview(scroll)

        let title = NSTextField(labelWithString: "Paste your script")
        title.font = .systemFont(ofSize: 22)
        title.textColor = white(0.85)
        let hint = NSTextField(labelWithString: "⌘V · Headings, [pause] and [CLICK: …] cues are understood.")
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = white(0.45)
        empty.orientation = .vertical
        empty.spacing = 8
        empty.addArrangedSubview(title)
        empty.addArrangedSubview(hint)

        jumpButton = button("arrow.triangle.branch", #selector(toggleJump), tip: "Jump-around: when you skip ahead or back, the teleprompter follows, and a passage you cover early folds away. Off: a strictly line-by-line read.")
        followButton = button("pause.fill", #selector(toggleFollow), tip: "Pause following")
        for b in [jumpButton!, button("textformat.size.smaller", #selector(smaller), tip: "Smaller text"), button("textformat.size.larger", #selector(larger), tip: "Larger text"),
                  followButton!, button("ellipsis", #selector(more(_:)), tip: "More")] { controls.addArrangedSubview(b) }
        controls.spacing = 2
        controls.alphaValue = hooks["OPENOATS_EXTRAS_TEST_HOVER"] == nil ? 0 : 1

        for v in [lens, progress, dot, controls, empty, hairline] as [NSView] { root.addSubview(v) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        root.addTrackingArea(tracking)

        if let screen = NSScreen.screens.first?.visibleFrame {  // first time: top centre of the menu bar display, near the camera
            setFrameTopLeftPoint(NSPoint(x: screen.midX - frame.width / 2, y: screen.maxY - 6))
        }
        setFrameAutosaveName("Teleprompter")
        layoutViews()
        show(nil)
    }

    private func button(_ symbol: String, _ action: Selector, tip: String) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: action)
        b.isBordered = false
        b.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        b.contentTintColor = white(0.7)
        b.toolTip = tip
        b.widthAnchor.constraint(equalToConstant: 26).isActive = true
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    /// Typing goes nowhere; the panel takes key focus only while empty, for ⌘V.
    override var canBecomeKey: Bool { prompter == nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if prompter == nil, event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v",
           let pasted = NSPasteboard.general.string(forType: .string) {
            owner?.paste(pasted)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: State in

    /// The script to show, or nil for the empty state.
    func show(_ prompter: Teleprompter?) {
        self.prompter = prompter
        empty.isHidden = prompter != nil
        lens.isHidden = prompter == nil
        progress.isHidden = prompter == nil
        if prompter == nil, isKeyWindow { resignKey() }
        refreshControls()
        rebuild()
        scrollToPlace(animated: false)
        snapshot()
    }

    /// After a state change: recolour what changed, refold if folds changed, glow a cue you just reached, glide to your place.
    func update(from before: Prompter) {
        guard let s = prompter?.state else { return }
        dot.listening = prompter?.meeting != nil
        if s.covered != before.covered || s.unfolded != before.unfolded || s.script.text != before.script.text {
            text.layer?.add(transition(0.25), forKey: "fold")
            rebuild()
        } else {
            recolour(from: before)
        }
        progress.share = s.progress
        refreshControls()
        if s.place != before.place {
            if s.place > before.place, s.place > 0 { glowCues(after: s.script.words[s.place - 1], before: s.placeToken) }
            scrollToPlace(animated: true)
        } else {
            snapshot()
        }
    }

    func heard() { dot.pulse() }

    // MARK: Text

    private func transition(_ seconds: Double) -> CATransition {
        let t = CATransition()
        t.type = .fade
        t.duration = seconds
        return t
    }

    private func paragraph(lineHeight: CGFloat, before: CGFloat = 0, after: CGFloat = 0) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = lineHeight
        p.maximumLineHeight = lineHeight
        p.paragraphSpacingBefore = before
        p.paragraphSpacing = after
        return p
    }

    /// The whole text from the tokens, with folded passages as one line each. Runs on paste, fold, resize and font size only.
    private func rebuild() {
        guard let s = prompter?.state else { text.textStorage?.setAttributedString(NSAttributedString()); return }
        let script = s.script, size = fontSize
        let font = NSFont.systemFont(ofSize: size)
        let body = paragraph(lineHeight: (size * 1.35).rounded())
        let cueLine = paragraph(lineHeight: 32, before: 4, after: 4), pauseLine = paragraph(lineHeight: (size * 0.6).rounded())
        let gapLine = paragraph(lineHeight: (size * 0.55).rounded())
        let headingStyle = NSMutableParagraphStyle()
        headingStyle.paragraphSpacingBefore = 18
        headingStyle.paragraphSpacing = 6
        let width = max(100, scroll.bounds.width - sidePadding * 2)
        headingStyle.tabStops = [NSTextTab(textAlignment: .right, location: width)]
        let foldStyle = paragraph(lineHeight: 26, before: 4, after: 4).mutableCopy() as! NSMutableParagraphStyle
        foldStyle.lineBreakMode = .byTruncatingTail
        builtWidth = scroll.bounds.width

        let out = NSMutableAttributedString()
        ranges = Array(repeating: NSRange(location: NSNotFound, length: 0), count: script.tokens.count)
        folds = []
        var atLineStart = true, style: NSParagraphStyle = body, wordsEndedLastLine = false
        let foldAt = Dictionary(uniqueKeysWithValues: script.passages.indices.filter(s.folded).map { (script.passages[$0].tokens.lowerBound, $0) })
        func add(_ string: String, _ attributes: [NSAttributedString.Key: Any]) {
            var a = attributes
            a[.paragraphStyle] = a[.paragraphStyle] ?? style
            out.append(NSAttributedString(string: string, attributes: a))
        }
        func endLine() { if !atLineStart { add("\n", [.font: font]); atLineStart = true } }
        /// A line with no words gets a shorter line height: just room for its pills, or a sliver for a lone pause.
        func lineStyle(from i: Int) -> NSParagraphStyle {
            var j = i, pills = false
            while j < script.tokens.count {
                switch script.tokens[j] {
                case .word: return body
                case .lineBreak, .gap, .heading: return pills ? cueLine : pauseLine
                case let .cue(kind, _): pills = pills || (kind != .pause && kind != .longPause); j += 1
                }
            }
            return pills ? cueLine : pauseLine
        }
        var i = 0
        while i < script.tokens.count {
            if let p = foldAt[i] {
                endLine()
                let first = script.tokens[script.passages[p].tokens].compactMap { if case let .word(w) = $0 { w } else { nil } }.prefix(12).joined(separator: " ")
                let start = out.length
                add("✓ Covered · \(first)…\n", [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: white(0.4), .paragraphStyle: foldStyle])
                folds.append((p, NSRange(location: start, length: out.length - start)))
                i = script.passages[p].tokens.upperBound
                continue
            }
            let dim = s.dim(i)
            switch script.tokens[i] {
            case .word(let w):
                if atLineStart { style = lineStyle(from: i) } else { add(" ", [.font: font]) }
                ranges[i] = NSRange(location: out.length, length: (w as NSString).length)
                add(w, [.font: font, .foregroundColor: dim ? read : unread])
                atLineStart = false
                wordsEndedLastLine = true
            case let .cue(kind, label):
                // A pause on its own line joins the end of the line before it, so it reads as a beat, not a stray speck.
                if atLineStart, kind == .pause || kind == .longPause, wordsEndedLastLine, out.string.hasSuffix("\n") {
                    out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1))
                    atLineStart = false
                }
                if kind != .pause && kind != .longPause { wordsEndedLastLine = false }
                if atLineStart { style = lineStyle(from: i) } else { add(" ", [.font: font]) }
                let start = out.length
                if kind == .pause || kind == .longPause {
                    let small = style === pauseLine ? NSFont.systemFont(ofSize: (size * 0.5).rounded()) : font  // a lone pause gets a slim line
                    add(kind == .pause ? "·" : "· ·", [.font: small, .foregroundColor: white(dim ? 0.18 : 0.35), .kern: size * 0.25])
                } else {
                    out.append(pill(kind, label, dim: dim, style: style))
                }
                ranges[i] = NSRange(location: start, length: out.length - start)
                atLineStart = false
            case let .heading(title, note):
                endLine()
                wordsEndedLastLine = false
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: white(0.45),
                                                                 .kern: 11 * 0.08, .paragraphStyle: headingStyle]
                add(title.uppercased() + (note.isEmpty ? "" : "\t" + note.uppercased()) + "\n", attributes)
            case .lineBreak:
                endLine()
            case .gap:
                endLine()
                wordsEndedLastLine = false
                if out.length > 0 { add("\n", [.font: NSFont.systemFont(ofSize: 4), .paragraphStyle: gapLine]) }
            }
            i += 1
        }
        text.textStorage?.setAttributedString(out)
        layoutText()
    }

    /// `[CLICK: …]` as a rounded pill: a symbol, then the label, in the cue's colour.
    private func pill(_ kind: CueKind, _ label: String, dim: Bool, style: NSParagraphStyle) -> NSAttributedString {
        let (color, fill) = pillColors(kind, dim: dim)
        let out = NSMutableAttributedString()
        let base: [NSAttributedString.Key: Any] = [.font: pillFont, .foregroundColor: color, .pill: fill, .paragraphStyle: style]
        out.append(NSAttributedString(string: "\u{2002}", attributes: base))
        if kind != .other, let symbol = NSImage(systemSymbolName: kind == .screen ? "rectangle.on.rectangle" : "cursorarrow.click", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium).applying(.init(paletteColors: [color]))) {
            let attachment = NSTextAttachment()
            attachment.image = symbol
            attachment.bounds = NSRect(x: 0, y: -2, width: symbol.size.width, height: symbol.size.height)
            let a = NSMutableAttributedString(attachment: attachment)
            a.addAttributes(base, range: NSRange(location: 0, length: a.length))
            out.append(a)
            out.append(NSAttributedString(string: "\u{00A0}", attributes: base))
        }
        out.append(NSAttributedString(string: label + "\u{2002}", attributes: base))
        return out
    }

    /// Only the words (and cues) whose read state changed get a new colour, under one 180 ms crossfade.
    private func recolour(from before: Prompter) {
        guard let s = prompter?.state, let storage = text.textStorage else { return }
        var changed: [Int] = []
        for i in ranges.indices where ranges[i].location != NSNotFound && s.dim(i) != before.dim(i) { changed.append(i) }
        guard !changed.isEmpty else { return }
        text.layer?.add(transition(0.18), forKey: "read")
        storage.beginEditing()
        for i in changed {
            let dim = s.dim(i)
            switch s.script.tokens[i] {
            case .word: storage.addAttribute(.foregroundColor, value: dim ? read : unread, range: ranges[i])
            case let .cue(kind, _) where kind == .pause || kind == .longPause:
                storage.addAttribute(.foregroundColor, value: white(dim ? 0.18 : 0.35), range: ranges[i])
            case let .cue(kind, _):
                let (color, fill) = pillColors(kind, dim: dim)
                storage.addAttributes([.foregroundColor: color, .pill: fill], range: ranges[i])
            default: break
            }
        }
        storage.endEditing()
    }

    // MARK: Scrolling

    /// Insets so the first and last lines can both sit on the eye line.
    private func layoutText() {
        let h = scroll.bounds.height
        text.textContainerInset = NSSize(width: sidePadding, height: (h * (1 - eyeLine)).rounded())
        layoutManager.ensureLayout(for: text.textContainer!)
        text.sizeToFit()
    }

    /// Where the clip view's top must be for a character's line to sit on the eye line.
    private func eyeOrigin(for character: Int) -> CGFloat {
        let length = text.textStorage?.length ?? 0
        guard length > 0 else { return 0 }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(character, length - 1))
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return max(0, (text.textContainerOrigin.y + line.minY - scroll.bounds.height * eyeLine).rounded())
    }

    private var placeCharacter: Int {
        guard let s = prompter?.state else { return 0 }
        var t = s.placeToken
        while t < ranges.count, ranges[t].location == NSNotFound { t += 1 }
        return t < ranges.count ? ranges[t].location : (text.textStorage?.length ?? 1) - 1
    }

    /// Eases the page so your place sits on the eye line, unless you are scrolling it yourself.
    private func scrollToPlace(animated: Bool) {
        guard prompter != nil, resume == nil else { return snapshot() }
        let target = NSPoint(x: 0, y: eyeOrigin(for: placeCharacter))
        guard target != scroll.contentView.bounds.origin else { return snapshot() }
        guard animated else {
            scroll.contentView.setBoundsOrigin(target)
            scroll.reflectScrolledClipView(scroll.contentView)
            return snapshot()
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            scroll.contentView.animator().setBoundsOrigin(target)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scroll.reflectScrolledClipView(self.scroll.contentView)
                self.snapshot()
            }
        })
    }

    /// Scrolling by hand holds the page; following glides back 3 s after you stop.
    private func userScrolled() {
        resume?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.resume = nil
            self?.scrollToPlace(animated: true)
        }
        resume = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// One soft pulse on each pill you just reached: your cue to act.
    private func glowCues(after lastRead: Int, before next: Int) {
        guard lastRead + 1 < next, let layer = text.layer else { return }
        for t in lastRead + 1..<next {
            guard case let .cue(kind, _) = prompter?.state.script.tokens[t], kind != .pause, kind != .longPause, ranges[t].location != NSNotFound else { continue }
            let glyphs = layoutManager.glyphRange(forCharacterRange: ranges[t], actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: text.textContainer!)
            rect = rect.offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y).insetBy(dx: -2, dy: 2)
            let color = pillColors(kind, dim: false).0
            let glow = CALayer()
            glow.frame = rect
            glow.cornerRadius = 7
            glow.borderWidth = 1
            glow.borderColor = color.withAlphaComponent(0.8).cgColor
            glow.shadowColor = color.cgColor
            glow.shadowRadius = 10
            glow.shadowOpacity = 0.9
            glow.shadowOffset = .zero
            glow.opacity = 0
            layer.addSublayer(glow)
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [0, 1, 0]
            pulse.keyTimes = [0, 0.35, 1]
            pulse.duration = 0.6
            CATransaction.begin()
            CATransaction.setCompletionBlock { glow.removeFromSuperlayer() }
            glow.add(pulse, forKey: "glow")
            CATransaction.commit()
        }
    }

    // MARK: Input

    private func clicked(at character: Int) {
        guard let prompter else { return }
        if let fold = folds.first(where: { NSLocationInRange(character, $0.range) }) { return prompter.send(.unfold(fold.passage)) }
        // The word under the pointer, or the next one after a cue or the end of a line.
        let s = prompter.state
        guard let token = ranges.indices.first(where: { ranges[$0].location != NSNotFound && ranges[$0].location + ranges[$0].length > character }) else { return }
        guard let word = (token..<s.script.tokens.count).lazy.compactMap({ s.script.wordOf[$0] }).first else { return }
        prompter.send(.click(word: word))
    }

    override func mouseEntered(with event: NSEvent) { fadeControls(in: true) }
    override func mouseExited(with event: NSEvent) { fadeControls(in: false) }

    private func fadeControls(in visible: Bool) {
        guard hooks["OPENOATS_EXTRAS_TEST_HOVER"] == nil else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            controls.animator().alphaValue = visible ? 1 : 0
        }
    }

    private func refreshControls() {
        let s = prompter?.state
        for b in [jumpButton!, followButton!] { b.isEnabled = s != nil }
        jumpButton.contentTintColor = s?.jump == false ? white(0.35) : white(0.85)
        followButton.image = NSImage(systemSymbolName: prompter?.following == false ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        followButton.toolTip = prompter?.following == false ? "Resume following" : "Pause following"
        dot.listening = prompter?.meeting != nil
    }

    @objc private func toggleJump() { prompter.map { $0.send(.jump(!$0.state.jump)) } }
    @objc private func toggleFollow() {
        guard let prompter else { return }
        prompter.following.toggle()
        refreshControls()
        snapshot()
    }
    @objc private func smaller() { resize(by: -2) }
    @objc private func larger() { resize(by: 2) }
    private func resize(by step: CGFloat) {
        fontSize += step
        rebuild()
        scrollToPlace(animated: false)
    }

    @objc private func more(_ sender: NSButton) {
        let menu = NSMenu()
        for (title, action) in [("Paste Script", #selector(pasteFromMenu)), ("Start from the Top", #selector(restartFromMenu)), ("Close", #selector(closeFromMenu))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = title == "Close" || title == "Paste Script" || prompter != nil
        }
        if !hasAPIKey() {
            menu.addItem(.separator())
            menu.addItem(withTitle: "No Claude API key: paraphrase is not followed", action: nil, keyEquivalent: "").isEnabled = false
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }
    @objc private func pasteFromMenu() { NSPasteboard.general.string(forType: .string).map { owner?.paste($0) } }
    @objc private func restartFromMenu() { owner?.restart() }
    @objc private func closeFromMenu() { owner?.hidePanel() }

    // MARK: Layout

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        layoutViews()
    }

    private func layoutViews() {
        let b = root.bounds
        lens.frame = b
        scroll.frame = b
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = lens.bounds
        CATransaction.commit()
        hairline.frame = b
        progress.frame = NSRect(x: radius, y: 1, width: b.width - radius * 2, height: 2)
        dot.frame = NSRect(x: 14, y: b.height - 20, width: 6, height: 6)
        let size = controls.fittingSize
        controls.frame = NSRect(x: b.width - size.width - 10, y: b.height - size.height - 8, width: size.width, height: size.height)
        let e = empty.fittingSize
        empty.frame = NSRect(x: (b.width - e.width) / 2, y: (b.height - e.height) / 2, width: e.width, height: e.height)
        guard prompter != nil else { return }
        if abs(builtWidth - scroll.bounds.width) > 0.5 { rebuild() } else { layoutText() }
        if inLiveResize || resume == nil { scrollToPlace(animated: false) }
    }

    // MARK: Test hook

    /// Screen capture can't see this panel (sharingType .none), so it can draw itself to a PNG: the material as a dark fill,
    /// the text through the same fade as the lens, then the dot, progress line, controls and hairline.
    private func snapshot() {
        guard let path = hooks["OPENOATS_EXTRAS_TEST_SNAPSHOT"], let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        let b = root.bounds
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor(srgbRed: 0.09, green: 0.09, blue: 0.1, alpha: 1).setFill()
        b.fill()
        NSColor(srgbRed: 0.16, green: 0.16, blue: 0.17, alpha: 1).setFill()
        NSBezierPath(roundedRect: b, xRadius: radius, yRadius: radius).fill()
        func draw(_ view: NSView, masked: Bool = false) {
            guard !view.isHidden, view.alphaValue > 0, let r = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: r)
            let cg = context.cgContext
            cg.saveGState()
            if masked, let mask = fadeMask(size: view.bounds.size) { cg.clip(to: view.frame, mask: mask) }
            r.draw(in: view.frame, from: .zero, operation: .sourceOver, fraction: view.alphaValue, respectFlipped: true, hints: nil)
            cg.restoreGState()
        }
        draw(scroll, masked: true)
        for v in [progress, dot, controls, empty, hairline] as [NSView] { draw(v) }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    private func fadeMask(size: NSSize) -> CGImage? {
        let w = Int(size.width), h = Int(size.height)
        guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let gradient = CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(), colorComponents: fadeStops.flatMap { [$0.alpha, 1] },
                                        locations: fadeStops.map(\.at), count: fadeStops.count) else { return nil }
        cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        return cg.makeImage()
    }
}

private extension NSImage {
    func then(_ change: (NSImage) -> Void) -> NSImage { change(self); return self }
}

/// Draws each cue's background as a rounded pill around its text, one per line it wraps onto.
private final class PillLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        storage.enumerateAttribute(.pill, in: characters) { value, range, _ in
            guard let fill = value as? NSColor else { return }
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            enumerateLineFragments(forGlyphRange: glyphs) { line, _, container, lineGlyphs, _ in
                var part = NSIntersectionRange(glyphs, lineGlyphs)
                // Leave out the space a wrapped pill ends a line with.
                while part.length > 0, let c = storage.string.utf16.dropFirst(self.characterIndexForGlyph(at: NSMaxRange(part) - 1)).first, c == 32 { part.length -= 1 }
                guard part.length > 0 else { return }
                let r = self.boundingRect(forGlyphRange: part, in: container)
                let baseline = line.minY + self.location(forGlyphAt: part.location).y
                let pill = NSRect(x: origin.x + r.minX, y: origin.y + baseline - pillFont.ascender - 4, width: r.width, height: pillFont.ascender - pillFont.descender + 8)
                fill.setFill()
                NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
            }
        }
    }
}

/// A click is "I'm here" (or unfolds a fold); a drag moves the window.
private final class PromptTextView: NSTextView {
    var onClick: ((Int) -> Void)?
    private var down: NSPoint?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { down = event.locationInWindow }
    override func mouseDragged(with event: NSEvent) {
        guard let d = down, hypot(event.locationInWindow.x - d.x, event.locationInWindow.y - d.y) > 3 else { return }
        down = nil
        window?.performDrag(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        guard down != nil else { return }
        down = nil
        let point = convert(event.locationInWindow, from: nil)
        let container = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        guard let layout = layoutManager, let tc = textContainer else { return }
        let glyph = layout.glyphIndex(for: container, in: tc)
        onClick?(layout.characterIndexForGlyph(at: glyph))
    }
    override func resetCursorRects() { addCursorRect(visibleRect, cursor: .arrow) }
}

private final class PromptScrollView: NSScrollView {
    var onUserScroll: (() -> Void)?
    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        onUserScroll?()
    }
}

/// The share of the script behind your place, as a hairline.
private final class ProgressLine: NSView {
    var share = 0.0 { didSet { if share != oldValue { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        white(0.22).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width * share, height: bounds.height), xRadius: 1, yRadius: 1).fill()
    }
}

/// Hollow with no call, filled while listening, and a brief brightening as words arrive.
private final class ListeningDot: NSView {
    var listening = false { didSet { if listening != oldValue { needsDisplay = true } } }
    private var lastPulse = Date.distantPast
    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        if listening { white(0.35).setFill(); circle.fill() } else { white(0.35).setStroke(); circle.lineWidth = 1; circle.stroke() }
    }
    func pulse() {
        guard listening, Date().timeIntervalSince(lastPulse) > 0.5 else { return }
        lastPulse = Date()
        wantsLayer = true
        let flash = CALayer()
        flash.frame = bounds
        flash.cornerRadius = bounds.width / 2
        flash.backgroundColor = white(0.9).cgColor
        flash.opacity = 0
        layer?.addSublayer(flash)
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1
        a.toValue = 0
        a.duration = 0.5
        CATransaction.begin()
        CATransaction.setCompletionBlock { flash.removeFromSuperlayer() }
        flash.add(a, forKey: "pulse")
        CATransaction.commit()
    }
}

/// The 1 px inner edge at white 8%.
private final class Hairline: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
        edge.lineWidth = 1
        white(0.08).setStroke()
        edge.stroke()
    }
}
