import AppKit
import ScreenCaptureKit
import VideoToolbox

/// The watched area: a rectangle on one display, in points from that display's top-left corner.
struct Region: Codable {
    var displayID: UInt32
    var rect: CGRect
}

let settleDelay = 1.2      // seconds the screen must hold still before a screenshot is saved
let maxUnsettled = 30.0    // if it never holds still (video), save one this often anyway
let maxWidth = 2000.0      // saved screenshots are scaled down to this many pixels wide

/// One capture session. ScreenCaptureKit only delivers a frame when the watched area changes, so an
/// unchanging screen costs nothing.
final class Session: NSObject, SCStreamOutput, SCStreamDelegate {
    let dir: URL
    let auto: Bool
    var onStreamDied: (() -> Void)?

    private let queue = DispatchQueue(label: "com.yazinsai.openoats-extras.capture")
    private var stream: SCStream?
    private var lastSaved: Thumb?
    /// `since`: when the screen started changing. `at`: when this exact picture appeared, which names the file.
    private var pending: (image: CGImage, thumb: Thumb, since: Date, at: Date)?
    private var awake: NSObjectProtocol?
    private var settle: DispatchWorkItem?
    private var saved = 0

    var count: Int { queue.sync { saved } }

    init(dir: URL, auto: Bool) {
        self.dir = dir
        self.auto = auto
    }

    func start(region: Region?) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let (filter, config) = try await setup(region)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        // Without this macOS naps a windowless app and screenshots land seconds late.
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Capturing meeting screenshots")
    }

    /// Switches a running session to a newly picked area, or rebuilds its filter, straight away.
    func update(region: Region?) async {
        guard let stream, let (filter, config) = try? await setup(region) else { return }
        try? await stream.updateContentFilter(filter)
        try? await stream.updateConfiguration(config)
        queue.sync {
            settle?.cancel()
            pending = nil
            lastSaved = nil
        }
    }

    private func setup(_ region: Region?) async throws -> (SCContentFilter, SCStreamConfiguration) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == region?.displayID }) ?? content.displays.first else {
            throw NSError(domain: "OpenOatsExtras", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display to capture"])
        }
        // Leave out our own windows (the Call Assistant panel). ScreenCaptureKit only lists an app that has a window open,
        // so the panel opening mid-capture calls update(region:) to rebuild this filter.
        let us = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: us, exceptingWindows: [])
        let bounds = CGRect(x: 0, y: 0, width: display.width, height: display.height)
        // A saved area that no longer fits (display unplugged or resized) falls back to the whole display.
        let saved = region.flatMap { $0.displayID == display.displayID ? $0.rect.intersection(bounds) : nil }
        let rect = saved.flatMap { $0.width >= 50 && $0.height >= 50 ? $0 : nil } ?? bounds

        let config = SCStreamConfiguration()
        config.sourceRect = rect
        let scale = min(Double(filter.pointPixelScale), maxWidth / rect.width)
        config.width = Int(rect.width * scale)
        config.height = Int(rect.height * scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        return (filter, config)
    }

    /// Stops capturing, saves a screenshot still waiting to settle, and runs the cleanup step.
    func stop() async -> (kept: Int, dropped: Int) {
        try? await stream?.stopCapture()
        stream = nil
        queue.sync { savePending() }
        awake.map(ProcessInfo.processInfo.endActivity)
        awake = nil
        return process(dir)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let pixels = buffer.imageBuffer else { return }
        var made: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &made)
        guard let image = made else { return }
        let t = thumb(image)

        if let last = lastSaved, changedFraction(last, t) < liveChanged {  // back to what we already have
            pending = nil
            settle?.cancel()
            return
        }
        let moved = pending.map { changedFraction($0.thumb, t) >= liveChanged } ?? true
        let now = Date()
        pending = (image, t, pending?.since ?? now, moved ? now : pending!.at)
        if now.timeIntervalSince(pending!.since) > maxUnsettled {
            savePending()
        } else if moved {
            settle?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.savePending() }
            settle = work
            queue.asyncAfter(deadline: .now() + settleDelay, execute: work)
        }
    }

    private func savePending() {
        settle?.cancel()
        guard let p = pending else { return }
        pending = nil
        lastSaved = p.thumb
        if isCameraView(p.thumb, lines: p.thumb.people > cameraShare ? ocrLines(p.image) : []) { return }
        writePNG(p.image, to: dir.appendingPathComponent(shotNameFormat.string(from: p.at) + ".png"))
        saved += 1
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("OpenOats Extras: capture stopped: \(error.localizedDescription)")
        DispatchQueue.main.async { self.onStreamDied?() }
    }
}
