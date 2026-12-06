import AppKit
import Vision

// Tuning knobs. A "cell" is one pixel of the 480x270 grayscale thumbnail, fine enough that one changed word
// of small text moves about 25 cells. The pointer is not captured, so tiny changes are real content.
let cellDelta = 20            // gray levels a cell must move to count as changed
let liveChanged = 0.0002      // fraction of changed cells that means "the screen changed" (about 25 cells)
let sameShot = liveChanged    // cleanup: below this, two shots are the same picture
let sameShotSameText = 0.05   // cleanup: below this and with the same text, also the same
let buildUp = 0.30            // cleanup: below this and with text only added, the earlier shot is a partial

let peopleMargin = 12             // cells to ignore around a detected person
let cameraShare = 0.2             // a person filling more than this share of the picture...
let cameraTextChars = 120         // ...with less text than this (letters and digits; menus and name tags stay under it)
                                  // is a camera view, not content: never saved

let thumbW = 480, thumbH = 270

/// A small grayscale copy of a screenshot. Cells covered by a person are marked `ignore`, so someone moving
/// on camera never counts as the screen changing.
struct Thumb {
    var px: [UInt8]
    var ignore: [Bool]
    var people: Double  // share of the picture showing a person
}

/// A webcam picture of someone, as opposed to slides or a shared screen (which may have a small presenter inset).
func isCameraView(_ t: Thumb, lines: [String]) -> Bool {
    t.people > cameraShare && textKey(lines).joined().count < cameraTextChars
}

/// Which thumbnail cells show a person, grown outward by `peopleMargin` cells to cover soft edges and motion blur.
func peopleMask(_ image: CGImage) -> (mask: [Bool], share: Double) {
    var mask = [Bool](repeating: false, count: thumbW * thumbH)
    let request = VNGeneratePersonSegmentationRequest()
    request.qualityLevel = .balanced
    request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    try? VNImageRequestHandler(cgImage: image).perform([request])
    guard let buffer = request.results?.first?.pixelBuffer else { return (mask, 0) }
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return (mask, 0) }
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
    var found = 0
    for y in 0..<thumbH {
        for x in 0..<thumbW where base[(y * h / thumbH) * stride + x * w / thumbW] > 64 {
            mask[y * thumbW + x] = true
            found += 1
        }
    }
    guard found > 0 else { return (mask, 0) }
    // Grow the mask: first along rows, then along columns.
    var wide = mask
    for y in 0..<thumbH {
        for x in 0..<thumbW where mask[y * thumbW + x] {
            for i in max(0, x - peopleMargin)...min(thumbW - 1, x + peopleMargin) { wide[y * thumbW + i] = true }
        }
    }
    var grown = wide
    for y in 0..<thumbH {
        for x in 0..<thumbW where wide[y * thumbW + x] {
            for j in max(0, y - peopleMargin)...min(thumbH - 1, y + peopleMargin) { grown[j * thumbW + x] = true }
        }
    }
    return (grown, Double(found) / Double(mask.count))
}

func thumb(_ image: CGImage) -> Thumb {
    var px = [UInt8](repeating: 0, count: thumbW * thumbH)
    px.withUnsafeMutableBytes { buf in
        let ctx = CGContext(data: buf.baseAddress, width: thumbW, height: thumbH, bitsPerComponent: 8,
                            bytesPerRow: thumbW, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: thumbW, height: thumbH))
    }
    let people = peopleMask(image)
    return Thumb(px: px, ignore: people.mask, people: people.share)
}

func changedFraction(_ a: Thumb, _ b: Thumb) -> Double {
    var n = 0
    for i in 0..<a.px.count where !a.ignore[i] && !b.ignore[i] && abs(Int(a.px[i]) - Int(b.px[i])) > cellDelta { n += 1 }
    return Double(n) / Double(a.px.count)
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

let shotNameFormat: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return f
}()

func ocrLines(_ image: CGImage) -> [String] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    try? VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
}

/// Lines reduced to lowercase letters and digits, so small OCR jitter does not count as new text.
func textKey(_ lines: [String]) -> Set<String> {
    Set(lines.map { String($0.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)) }
        .filter { $0.count >= 3 })
}

private struct Shot {
    let url: URL
    let time: Date
    let thumb: Thumb
    let lines: [String]
    let key: Set<String>
    var alsoAt: [Date] = []
}

/// The cleanup step: drops duplicate and partial screenshots in `dir` (to the Trash), reads the text off the
/// rest, and writes `index.md`. Safe to run again on a folder that was already cleaned.
@discardableResult
func process(_ dir: URL) -> (kept: Int, dropped: Int) {
    let fm = FileManager.default
    let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "png" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

    var kept: [Shot] = []
    var dropped: [URL] = []
    var firstTime: Date?
    for url in files {
        guard let time = shotNameFormat.date(from: url.deletingPathExtension().lastPathComponent),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
        firstTime = firstTime ?? time
        let lines = ocrLines(image)
        let shot = Shot(url: url, time: time, thumb: thumb(image), lines: lines, key: textKey(lines))
        if isCameraView(shot.thumb, lines: lines) {
            dropped.append(url)
            continue
        }

        // Partial first: one added line moves so few pixels that it would otherwise pass as "the same".
        if let last = kept.last, isPartial(last, of: shot) {
            dropped.append(last.url)
            kept[kept.count - 1] = shot
        } else if let i = kept.firstIndex(where: { isSame($0, shot) }) {
            if i != kept.count - 1 { kept[i].alsoAt.append(time) }  // came back to it after something else
            dropped.append(url)
        } else {
            kept.append(shot)
        }
    }
    for url in dropped { try? fm.trashItem(at: url, resultingItemURL: nil) }

    let start = meetingStart(for: dir) ?? firstTime ?? Date()
    let clock = DateFormatter()
    clock.dateFormat = "HH:mm:ss"
    func offset(_ d: Date) -> String {
        let s = max(0, Int(d.timeIntervalSince(start)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
    var md = "# Meeting screenshots\n\n\(kept.count) screenshots, \(dropped.count) duplicates and camera views removed. "
    md += "Times are counted from the start of the meeting, so they line up with the transcript. "
    md += "The text under each one was read off the image automatically and may contain small errors.\n"
    for shot in kept {
        md += "\n## \(offset(shot.time)) · \(shot.url.lastPathComponent)\n\nClock time \(clock.string(from: shot.time))"
        if !shot.alsoAt.isEmpty { md += ". Shown again at " + shot.alsoAt.map(offset).joined(separator: ", ") }
        md += ".\n\n" + (shot.lines.isEmpty ? "(no text)" : shot.lines.joined(separator: "\n")) + "\n"
    }
    try? md.write(to: dir.appendingPathComponent("index.md"), atomically: true, encoding: .utf8)
    return (kept.count, dropped.count)
}

private func isSame(_ a: Shot, _ b: Shot) -> Bool {
    let d = changedFraction(a.thumb, b.thumb)
    if d < sameShot { return true }
    guard d < sameShotSameText, !a.key.isEmpty else { return false }
    return a.key == b.key  // any differing line could be the one change that matters
}

/// True when `a` is an earlier, less complete version of `b`: a slide building up, or text being typed.
private func isPartial(_ a: Shot, of b: Shot) -> Bool {
    guard !a.key.isEmpty, b.key.count > a.key.count, changedFraction(a.thumb, b.thumb) < buildUp else { return false }
    return Double(a.key.intersection(b.key).count) / Double(a.key.count) >= 0.9
}

/// An OpenOats meeting folder holds `meeting.json` next to our `screenshots` folder.
private func meetingStart(for dir: URL) -> Date? {
    let url = dir.deletingLastPathComponent().appendingPathComponent("meeting.json")
    guard let data = try? Data(contentsOf: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let started = json["startedAt"] as? String else { return nil }
    return ISO8601DateFormatter().date(from: started)
}

// MARK: - Self-check (`OpenOatsExtras --selftest`)

private func slide(_ lines: [String], noise: Bool = false, small: Bool = false) -> CGImage {
    let size = NSSize(width: 1600, height: 900)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 900, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    for (i, line) in lines.enumerated() {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: small ? 13 : (i == 0 ? 64 : 40)), .foregroundColor: NSColor.black]
        line.draw(at: NSPoint(x: 100, y: 760 - CGFloat(i) * (small ? 20 : 90)), withAttributes: attrs)
    }
    if noise {  // a mouse-pointer-sized blemish
        NSColor.gray.setFill()
        NSRect(x: 1400, y: 100, width: 14, height: 14).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage!
}

func selfTest() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openoats-extras-selftest-\(UUID().uuidString)/screenshots")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let a = ["Quarterly revenue", "North region grew 12 percent", "South region fell 3 percent"]
    let b = ["Hiring plan", "Four engineers by March", "Two designers by June"]
    let frames: [(String, CGImage)] = [
        ("10-00-00", slide(Array(a.prefix(2)))),          // slide A, still building
        ("10-00-05", slide(a)),                           // slide A, complete
        ("10-00-09", slide(a, noise: true)),              // same slide, tiny blemish
        ("10-01-00", slide(b)),                           // slide B, same layout
        ("10-02-00", slide(a)),                           // back to slide A
    ]
    let t = frames.map { thumb($0.1) }
    precondition(changedFraction(t[1], t[2]) < liveChanged, "a pointer-sized change must not trigger a screenshot")
    precondition(changedFraction(t[0], t[1]) >= liveChanged, "a new line of text must trigger a screenshot")
    precondition(changedFraction(t[1], t[3]) >= sameShot, "different text in the same layout must not be a duplicate")
    // Small text: a page of 13-point lines where a single number changes.
    let page = (1...30).map { "Line item \($0): budget approved for the next quarter" }
    var edited = page
    edited[14] = "Line item 15: budget rejected for the next quarter"
    let small = [slide(page, small: true), slide(edited, small: true)]
    precondition(changedFraction(thumb(small[0]), thumb(small[1])) >= liveChanged, "one changed word of small text must trigger a screenshot")
    let smallDir = dir.deletingLastPathComponent().appendingPathComponent("small")
    try! FileManager.default.createDirectory(at: smallDir, withIntermediateDirectories: true)
    writePNG(small[0], to: smallDir.appendingPathComponent("2026-01-01_11-00-00.png"))
    writePNG(small[1], to: smallDir.appendingPathComponent("2026-01-01_11-00-30.png"))
    precondition(process(smallDir).kept == 2, "a one-word change in small text must survive cleanup")
    precondition(try! String(contentsOf: smallDir.appendingPathComponent("index.md"), encoding: .utf8).contains("budget rejected"), "small text not read")

    for (name, image) in frames { writePNG(image, to: dir.appendingPathComponent("2026-01-01_\(name).png")) }

    let result = process(dir)
    let left = try! FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".png") }.sorted()
    let index = try! String(contentsOf: dir.appendingPathComponent("index.md"), encoding: .utf8)
    print(index)
    precondition(left == ["2026-01-01_10-00-05.png", "2026-01-01_10-01-00.png"], "kept the wrong shots: \(left)")
    precondition(result.kept == 2 && result.dropped == 3)
    precondition(index.contains("South region fell 3 percent") && index.contains("Four engineers by March"), "text missing from index")
    precondition(index.contains("again at 02:00"), "return to an earlier slide not noted")
    try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    print("selftest ok")
}
