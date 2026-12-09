import AppKit

/// Marked as a directory up front: otherwise the URL changes once the folder exists and no longer compares equal.
func shotsDir(in meeting: URL) -> URL { meeting.appendingPathComponent("screenshots", isDirectory: true) }

/// Captures while OpenOats records. Start and Stop in its menu section capture by hand.
final class ScreenshotsExtra: NSObject, Extra {
    let id = "screenshots"
    let name = "Screenshots"
    let blurb = "Catches every new slide and shared screen, so your notes come with the visuals."
    let symbol = "camera.viewfinder"
    let color: NSColor = .systemBlue
    let unavailable: String? = nil
    let steps = [
        "Choose Set Capture Area… in the menu bar and drag a box over where slides and shared screens show up.",
        "Record in OpenOats. Each time the picture in the box changes, a screenshot is saved. People moving on camera don't count.",
        "When the call ends, find them in the meeting's screenshots folder, with their text in index.md.",
    ]
    let needs = "Screen Recording permission. macOS asks the first time it runs; reopen the app after you allow it."
    var onChange: (() -> Void)?

    let picker = RegionPicker()
    private(set) var session: Session?
    var busy = false
    var note = ""                 // last outcome, shown in the status line
    var declined: String?         // path of a live meeting the user stopped by hand, so we do not restart it
    private var askedForAccess = false

    var region: Region? {
        get { defaults.data(forKey: "region").flatMap { try? JSONDecoder().decode(Region.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "region") }
    }

    var recording: Bool { session != nil }

    var status: String {
        if let s = session { return "Screenshots: capturing, \(s.count) so far" }
        if declined != nil, !busy { return "Screenshots: stopped for this call" }
        return "Screenshots: " + (busy ? "cleaning up…" : (note.isEmpty ? "idle" : note))
    }

    func meetingChanged(_ live: URL?) {
        if !askedForAccess {
            askedForAccess = true
            if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        }
        guard !busy else { return }
        if live?.path != declined { declined = nil }
        let target = live.map(shotsDir)
        if let s = session {
            if s.auto, s.dir.path != target?.path { stop() }
        } else if let target, declined == nil {
            start(dir: target, auto: true)
        }
    }

    func turnedOff() {
        declined = nil
        stop()
    }

    func menuItems() -> [NSMenuItem] {
        let area = region.map { " (\(Int($0.rect.width))×\(Int($0.rect.height)))" } ?? " (whole screen)"
        return [
            (session != nil ? "Stop Capturing" : declined != nil ? "Resume Capturing" : "Start Capturing", #selector(toggle)),
            ("Set Capture Area…" + area, #selector(setArea)),
            ("Open Last Screenshots", defaults.string(forKey: "lastDir") == nil ? nil : #selector(openLast)),
        ].map { title, action in
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            return i
        }
    }

    /// Finishes the cleanup step so a meeting is never left half-processed.
    func quit() async {
        guard let s = session else { return }
        session = nil
        _ = await s.stop()
    }

    func start(dir: URL, auto: Bool) {
        guard session == nil, !busy else { return }
        guard CGPreflightScreenCaptureAccess() else {
            note = "Needs Screen Recording permission (System Settings → Privacy & Security)"
            CGRequestScreenCaptureAccess()
            return
        }
        busy = true
        let s = Session(dir: dir, auto: auto)
        s.onStreamDied = { [weak self] in if self?.session === s { self?.stop() } }
        Task { @MainActor in
            do {
                try await s.start(region: self.region)
                self.session = s
                defaults.set(dir.path, forKey: "lastDir")
                self.note = ""
            } catch {
                self.note = "Could not start: \(error.localizedDescription)"
            }
            self.busy = false
            self.onChange?()
        }
    }

    func stop() {
        guard let s = session, !busy else { return }
        busy = true
        session = nil
        onChange?()
        Task { @MainActor in
            let result = await s.stop()
            self.note = "Last meeting: \(result.kept) screenshots, \(result.dropped) duplicates removed"
            self.busy = false
        }
    }

    @objc func toggle() {
        if let s = session {
            if s.auto { declined = s.dir.deletingLastPathComponent().path }
            stop()
        } else if let live = liveOpenOatsMeeting() {
            declined = nil  // back on for this call, and it stops when the call ends
            start(dir: shotsDir(in: live), auto: true)
        } else {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("OpenOats Extras/\(shotNameFormat.string(from: Date()))")
            start(dir: dir, auto: false)
        }
    }

    @objc func setArea() {
        picker.pick { [weak self] picked in
            guard let self, let picked else { return }
            self.region = picked
            if let s = self.session { Task { await s.update(region: picked) } }
        }
    }

    @objc func openLast() {
        if let path = defaults.string(forKey: "lastDir") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }
}
