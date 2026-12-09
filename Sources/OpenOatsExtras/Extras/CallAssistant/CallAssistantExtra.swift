import AppKit

/// Opens the assistant's panel while OpenOats records. The same signal screenshots stop on (the call ended, or OpenOats
/// quit or crashed with its meeting still marked recording) closes the panel, which stops the assistant.
final class CallAssistantExtra: NSObject, Extra {
    let id = "call-assistant"
    let name = "Call Assistant"
    let blurb = "Live cue cards from Claude that help you steer the call. Paste a brief to start."
    let symbol = "text.bubble"
    let color: NSColor = .systemPurple
    var unavailable: String? { if #available(macOS 26, *) { nil } else { "Needs macOS 26" } }
    let steps = [
        "Record in OpenOats. A small panel floats beside your call.",
        "Paste a brief: who you're meeting, what you want from the call, what to ask. Without one it does nothing.",
        "Up to 3 cards appear as you talk: what to ask next, what needs a reply, a heads-up. Click a card to dismiss it.",
    ]
    let needs = "macOS 26 and a Claude API key. Add it with Set Claude API Key… in the menu."
    let recording = false
    var onChange: (() -> Void)?

    /// A running capture leaves the panel out of its screenshots once the panel is on screen.
    let screenshots: ScreenshotsExtra
    var panel: NSPanel?           // an AssistantPanel (macOS 26)
    var panelClosed: String?      // path of a live meeting whose panel the user closed

    init(screenshots: ScreenshotsExtra) { self.screenshots = screenshots }

    var status: String {
        guard #available(macOS 26, *), let p = panel as? AssistantPanel else {
            return "Call Assistant: " + (panelClosed == nil ? "waiting for an OpenOats call" : "stopped for this call")
        }
        return "Call Assistant: " + (p.assistant?.status ?? "waiting for a brief")
    }

    func meetingChanged(_ live: URL?) {
        guard #available(macOS 26, *) else { return }
        if live?.path != panelClosed { panelClosed = nil }
        if let p = panel as? AssistantPanel, p.meeting.path != live?.path { p.close() }
        guard panel == nil, let live, panelClosed == nil else { return }
        let p = AssistantPanel(meeting: live)
        p.onClose = { [weak self] in
            self?.panelClosed = live.path
            self?.panel = nil
        }
        panel = p
        p.orderFrontRegardless()
        // A running capture can only leave the panel out once it is on screen: keep it see-through until then.
        if let s = screenshots.session {
            p.alphaValue = 0
            Task { @MainActor in await s.update(region: self.screenshots.region); p.alphaValue = 1 }
        }
    }

    func turnedOff() {
        panel?.close()
        panelClosed = nil
    }

    func menuItems() -> [NSMenuItem] {
        var items: [(String, Selector)] = []
        if panel != nil {
            items.append(("Stop for This Call", #selector(stopForCall)))
        } else if panelClosed != nil {
            items.append(("Resume for This Call", #selector(resumeForCall)))
        }
        items.append((hasAPIKey() ? "Claude API Key Saved (Change…)" : "Set Claude API Key…", #selector(setKey)))
        return items.map { title, action in
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            return i
        }
    }

    /// Same as closing the panel: nothing more goes to Claude for this call.
    @objc func stopForCall() { panel?.close() }

    @objc func resumeForCall() {
        panelClosed = nil
        meetingChanged(liveOpenOatsMeeting())
    }

    func quit() async {}

    @objc func setKey() { askForAPIKey() }
}

/// The Claude API key dialog, shared by the extras that call Claude.
@MainActor func askForAPIKey() {
    let alert = NSAlert()
    alert.messageText = "Claude API Key"
    alert.informativeText = "The Call Assistant sends the brief and the call transcript to Claude to make its cards, and the Teleprompter sends your script "
        + "and the sentences it could not place. The key is kept in your login Keychain."
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    alert.accessoryView = field
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty, !setAPIKey(key) else { return }
    let failed = NSAlert()
    failed.messageText = "Could not save the Claude API key"
    failed.runModal()
}
