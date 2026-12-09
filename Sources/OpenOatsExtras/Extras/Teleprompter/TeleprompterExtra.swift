import AppKit

/// Shows the pasted script while OpenOats records and follows your voice through it. The script and your place are kept
/// across calls and launches (`teleprompter.script`, `teleprompter.place` in the app's defaults).
final class TeleprompterExtra: NSObject, Extra, PrompterPanelOwner {
    let id = "teleprompter"
    let name = "Teleprompter"
    let blurb = "Your script under the camera, hidden from screen share. It scrolls as you read aloud and keeps your place."
    let symbol = "text.viewfinder"
    let color: NSColor = .systemTeal
    var unavailable: String? { if #available(macOS 26, *) { nil } else { "Needs macOS 26" } }
    let steps = [
        "Choose Show Teleprompter in the menu bar and paste your script.",
        "Record in OpenOats. Your script appears in a strip under the camera.",
        "Read aloud. It follows your voice, and keeps your place when you reword or skip a line.",
    ]
    let needs = "macOS 26. A Claude API key is optional; it helps with lines you reword."
    let recording = false
    var onChange: (() -> Void)?

    /// A running capture leaves the panel out of its screenshots once the panel is on screen.
    let screenshots: ScreenshotsExtra
    private var prompterBox: AnyObject?   // a Teleprompter (macOS 26)
    private var panelBox: NSPanel?        // a PrompterPanel (macOS 26)
    private var live: URL?                // the meeting OpenOats is recording
    private var hiddenFor: String?        // a live meeting whose panel you closed
    private var problem: String?

    init(screenshots: ScreenshotsExtra) { self.screenshots = screenshots }

    @available(macOS 26, *) private var prompter: Teleprompter? { prompterBox as? Teleprompter }
    @available(macOS 26, *) private var panel: PrompterPanel? { panelBox as? PrompterPanel }

    var status: String {
        guard #available(macOS 26, *) else { return "Teleprompter: needs macOS 26" }
        if let problem { return "Teleprompter: \(problem)" }
        guard let p = loaded() else { return "Teleprompter: no script yet" }
        if p.meeting != nil { return "Teleprompter: following your voice" + (p.following ? "" : " (paused)") }
        if live != nil, hiddenFor != nil { return "Teleprompter: closed for this call" }
        return "Teleprompter: ready, \(p.state.script.words.count) words"
    }

    /// The saved script, loaded on first use.
    @available(macOS 26, *)
    private func loaded() -> Teleprompter? {
        if let prompter { return prompter }
        guard let text = defaults.string(forKey: "teleprompter.script") else { return nil }
        return use(Teleprompter(script: Script(text), place: defaults.integer(forKey: "teleprompter.place")))
    }

    @available(macOS 26, *)
    private func use(_ p: Teleprompter) -> Teleprompter {
        prompterBox = p
        p.onChange = { [weak self, weak p] before in
            guard let self, let p else { return }
            if p.state.place != before.place { defaults.set(p.state.place, forKey: "teleprompter.place") }
            self.panel?.update(from: before)
            self.onChange?()
        }
        p.onHeard = { [weak self] in self?.panel?.heard() }
        return p
    }

    func meetingChanged(_ live: URL?) {
        guard #available(macOS 26, *) else { return }
        if live?.path != hiddenFor { hiddenFor = nil }
        if let p = prompter, let listening = p.meeting, listening.path != live?.path { Task { await p.stopListening() } }
        if live == nil, self.live != nil { panelBox?.orderOut(nil); problem = nil }  // the recording ended
        self.live = live
        guard let live, hiddenFor == nil, let p = loaded() else { return }
        showPanel()
        listen(p, to: live)
    }

    @available(macOS 26, *)
    private func listen(_ p: Teleprompter, to meeting: URL) {
        guard p.meeting == nil else { return }
        Task { @MainActor in
            problem = await p.listen(to: meeting)
            onChange?()
        }
    }

    @available(macOS 26, *)
    private func showPanel() {
        let panel = self.panel ?? {
            let made = PrompterPanel()
            made.owner = self
            panelBox = made
            return made
        }()
        if panel.prompter !== prompter { panel.show(prompter) }
        guard !panel.isVisible else { return }
        panel.orderFrontRegardless()
        // A running capture can only leave the panel out once it is on screen: keep it see-through until then.
        if let s = screenshots.session {
            panel.alphaValue = 0
            Task { @MainActor in await s.update(region: self.screenshots.region); panel.alphaValue = 1 }
        }
    }

    // MARK: PrompterPanelOwner

    func paste(_ text: String) {
        guard #available(macOS 26, *), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        defaults.set(text, forKey: "teleprompter.script")
        defaults.set(0, forKey: "teleprompter.place")
        let old = prompter
        let p = use(Teleprompter(script: Script(text)))
        old?.onChange = nil
        Task { await old?.stopListening() }
        panel?.show(p)
        if let live, hiddenFor == nil { showPanel(); listen(p, to: live) }
        onChange?()
    }

    func restart() {
        guard #available(macOS 26, *) else { return }
        prompter?.send(.restart)
    }

    /// Close: hidden until you show it again; during a call it also stops listening for the rest of that call.
    func hidePanel() {
        guard #available(macOS 26, *) else { return }
        panelBox?.orderOut(nil)
        if let live { hiddenFor = live.path }
        if let p = prompter, p.meeting != nil { Task { await p.stopListening() } }
        onChange?()
    }

    // MARK: Menu

    func menuItems() -> [NSMenuItem] {
        var items: [(String, Selector)] = [(panelBox?.isVisible == true ? "Hide Teleprompter" : "Show Teleprompter", #selector(toggle)), ("Paste Script", #selector(pasteFromMenu))]
        if prompterBox != nil { items.append(("Start from the Top", #selector(restartFromMenu))) }
        if !hasAPIKey() { items.append(("Set Claude API Key…", #selector(setKey))) }
        return items.map { title, action in
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            return i
        }
    }

    @objc private func toggle() {
        guard #available(macOS 26, *) else { return }
        if panelBox?.isVisible == true { return hidePanel() }
        hiddenFor = nil
        _ = loaded()
        showPanel()
        if let live, let p = prompter { listen(p, to: live) }
        onChange?()
    }

    @objc private func pasteFromMenu() {
        guard #available(macOS 26, *), let text = NSPasteboard.general.string(forType: .string) else { return }
        paste(text)
        showPanel()
    }

    @objc private func restartFromMenu() { restart() }
    @objc private func setKey() { askForAPIKey() }

    func turnedOff() {
        guard #available(macOS 26, *) else { return }
        panelBox?.orderOut(nil)
        hiddenFor = nil
        if let p = prompter { Task { await p.stopListening() } }
    }

    func quit() async {
        guard #available(macOS 26, *) else { return }
        await prompter?.stopListening()
    }
}
