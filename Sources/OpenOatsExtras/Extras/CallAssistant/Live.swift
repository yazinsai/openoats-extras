import AVFAudio
import Foundation
import Speech

// The live side of the Call Assistant: tail OpenOats' growing tracks, transcribe them on the Mac, and ask for cards.

/// OpenOats' live tracks: raw 16 kHz mono little-endian Int16 (ADR 0004, "Reading a Meeting while it records").
let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!

/// One growing track file fed to its own transcriber, starting from where the file ends now.
/// Sendable by hand: file state is touched only on `queue`, the rest is set in `start` before reading begins.
@available(macOS 26, *)
final class Track: @unchecked Sendable {
    let url: URL
    let speaker: Speaker
    private let queue = DispatchQueue(label: "com.yazinsai.openoats-extras.track")
    private var handle: FileHandle?
    private var watchers: [DispatchSourceProtocol] = []
    private var offset: UInt64                       // bytes read so far, always even
    private let base: Double                         // where in the recording reading started; the transcriber counts from here
    private var bufferFormat = pcmFormat
    private var arrivals: [(end: Double, at: Date)] = []  // when each stretch of audio was read, to time results
    private let (inputs, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let hints: [String]
    private var converter: AVAudioConverter?
    private var results: Task<Void, Never>?

    /// `hints`: names and terms from the brief, for the transcriber to favour.
    init(url: URL, speaker: Speaker, locale: Locale, hints: [String]) {
        self.url = url
        self.speaker = speaker
        self.hints = hints
        offset = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0) & ~1
        base = Double(offset / 2) / 16000
        transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
                                        attributeOptions: [.audioTimeRange])
        analyzer = SpeechAnalyzer(modules: [transcriber])
    }

    /// `heard` gets each volatile and final result, its start in the recording, and when its last audio was read off disk.
    func start(heard: @escaping @MainActor (SpeechTranscriber.Result, Double, Date?) -> Void) async throws {
        if await AssetInventory.status(forModules: [transcriber]) < .installed {
            try await AssetInventory.assetInstallationRequest(supporting: [transcriber])?.downloadAndInstall()
        }
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) ?? pcmFormat
        if format.sampleRate == 16000, format.commonFormat == .pcmFormatInt16, format.channelCount == 1 {
            bufferFormat = format  // the usual case: hand the file's samples over as they are
        } else {
            converter = AVAudioConverter(from: pcmFormat, to: format)
        }
        try await analyzer.prepareToAnalyze(in: format)
        if !hints.isEmpty {  // measured on macOS 26.6: accepted, but SpeechTranscriber's output does not change
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            try await analyzer.setContext(context)
        }
        results = Task { [transcriber] in
            do {
                for try await result in transcriber.results {
                    await heard(result, self.base + result.range.start.seconds, self.arrival(of: self.base + result.range.end.seconds))
                }
            } catch {
                NSLog("OpenOats Extras: transcriber stopped: \(error.localizedDescription)")
            }
        }
        try await analyzer.start(inputSequence: inputs)
        queue.async { self.read() }
        let poll = DispatchSource.makeTimerSource(queue: queue)  // fallback if a file event is missed
        poll.schedule(deadline: .now() + 1, repeating: 1)
        poll.setEventHandler { [weak self] in self?.read() }
        poll.resume()
        queue.sync { watchers.append(poll) }
    }

    /// Reads what's left, then lets the transcriber finalise everything it heard.
    func finish() async {
        queue.sync {
            read()
            watchers.forEach { $0.cancel() }
            watchers = []
        }
        input.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await results?.value
    }

    private func read() {
        if handle == nil {
            guard let h = try? FileHandle(forReadingFrom: url) else { return }  // OpenOats hasn't created it yet
            handle = h
            let grew = DispatchSource.makeFileSystemObjectSource(fileDescriptor: h.fileDescriptor, eventMask: .extend, queue: queue)
            grew.setEventHandler { [weak self] in self?.read() }
            grew.resume()
            watchers.append(grew)
        }
        guard let handle, let end = try? handle.seekToEnd(), end >= offset + 2 else { return }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.read(upToCount: Int((end - offset) & ~1)), data.count >= 2 else { return }
        let frames = data.count / 2
        let buffer = AVAudioPCMBuffer(pcmFormat: bufferFormat, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { _ = memcpy(buffer.int16ChannelData![0], $0.baseAddress!, frames * 2) }
        offset += UInt64(frames * 2)
        arrivals.append((Double(offset / 2) / 16000, Date()))
        input.yield(AnalyzerInput(buffer: convert(buffer) ?? buffer))  // contiguous, so no timestamps needed
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return nil }
        let ratio = converter.outputFormat.sampleRate / buffer.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32) else { return nil }
        var given = false
        converter.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        return out
    }

    private func arrival(of audioTime: Double) -> Date? {
        queue.sync {
            arrivals.removeAll { $0.end < audioTime - 120 }
            return arrivals.first { $0.end >= audioTime - 0.001 }?.at
        }
    }
}

enum LiveEvent {
    case volatile(Speaker, String)
    case line(Line, sinceSpeechEnd: Double?)
    case asking(newLines: Int)
    case cards(Reply, seconds: Double, firstToken: Double, usage: Usage, sinceLines: [Double])
    case failed(String)
}

/// One meeting's assistant: two tracks in, lines and cards out, files in `<meeting>/assistant/`.
@available(macOS 26, *)
@MainActor
final class CallAssistant {
    let meeting: URL
    let brief: Brief
    private(set) var lines: [Line] = []
    private(set) var volatile: [Speaker: String] = [:]
    private(set) var board: Board
    private(set) var status = "Starting…"
    /// idle → starting → running → stopping → stopped. Stopped is terminal; a stop while starting is picked up by start().
    enum Phase: Comparable { case idle, starting, running, stopping, stopped }
    private(set) var phase = Phase.idle
    var done: Bool { phase == .stopped }
    var onChange: (() -> Void)?
    var onEvent: ((LiveEvent) -> Void)?

    private var tracks: [Track] = []
    private var inFlight: Task<Void, Never>?  // the one model turn allowed at a time, including its wait after a failure
    private var failures = 0                  // failed turns in a row
    private var unsent: [Date] = []  // when each line not yet sent to the model was finalised
    private var watch: Timer?
    private var transcript: FileHandle?
    private var awake: NSObjectProtocol?

    init(meeting: URL, brief: String) {
        self.meeting = meeting
        self.brief = Brief(brief)
        board = Board(self.brief)
    }

    func send(_ event: BoardEvent) {
        board = reduce(board, event)
        onChange?()
    }

    /// Seconds into the recording, read off the mic track's size: the clock transcript lines are on.
    var elapsed: Double {
        Double((try? FileManager.default.attributesOfItem(atPath: meeting.appendingPathComponent("mic.pcm").path)[.size] as? UInt64) ?? 0) / 32000
    }

    func start() async {
        guard phase == .idle else { return }
        phase = .starting
        let dir = meeting.appendingPathComponent("assistant", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? brief.text.write(to: dir.appendingPathComponent("brief.md"), atomically: true, encoding: .utf8)
        let file = dir.appendingPathComponent("transcript.md")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        transcript = try? FileHandle(forWritingTo: file)
        _ = try? transcript?.seekToEnd()
        // Set first, so the call ending always closes things down, even if transcription never started.
        watch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !isRecording(self.meeting) else { return }
                self.watch?.invalidate()
                Task { await self.stop() }
            }
        }
        let problem = await startTracks()
        guard phase == .starting else { return await teardown() }  // stopped while starting up
        phase = .running
        if let problem { return fail(problem) }
        // Without this macOS naps a menu bar app, and lines and cards land seconds late.
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Call Assistant")
        status = apiKey() == nil ? "No Claude API key: use Set Claude API Key… in the menu" : "Listening"
        onChange?()
    }

    /// Starts one track per side, keeping each that started in `tracks`; gives up early once a stop comes in.
    private func startTracks() async -> String? {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            return "English speech recognition is not available on this Mac"
        }
        for (name, speaker) in [("mic.pcm", Speaker.you), ("system.pcm", .them)] where phase == .starting {
            let track = Track(url: meeting.appendingPathComponent(name), speaker: speaker, locale: locale, hints: brief.vocabulary)
            do {
                try await track.start { [weak self] result, start, at in self?.heard(result, from: speaker, start: start, readAt: at) }
            } catch {
                return "Could not start transcription: \(error.localizedDescription)"
            }
            tracks.append(track)
        }
        return nil
    }

    func stop() async {
        switch phase {
        case .idle, .running: await teardown()
        case .starting: phase = .stopping  // start() tears down once its current step returns
        case .stopping, .stopped: break
        }
    }

    /// Sends nothing more to Claude (the turn in flight is cancelled, queued lines dropped), finishes transcribing what was
    /// recorded into transcript.md, and closes it.
    private func teardown() async {
        phase = .stopping
        watch?.invalidate()
        unsent = []
        inFlight?.cancel()
        for track in tracks { await track.finish() }
        tracks = []
        await inFlight?.value
        try? transcript?.close()
        transcript = nil
        awake.map(ProcessInfo.processInfo.endActivity)
        awake = nil
        phase = .stopped
        onChange?()
    }

    private func fail(_ message: String) {
        status = message
        onEvent?(.failed(message))
        onChange?()
    }

    /// `readAt`: when the result's last audio was read, so the command line can time lines against speech.
    private func heard(_ result: SpeechTranscriber.Result, from speaker: Speaker, start: Double, readAt: Date?) {
        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isFinal {
            volatile[speaker] = nil
            guard !text.isEmpty else { onChange?(); return }
            let line = Line(speaker: speaker, start: start, text: text)
            lines.append(line)
            do {
                try transcript?.write(contentsOf: Data("[\(clock(line.start))] \(speaker.rawValue): \(text)\n".utf8))
            } catch {  // a full disk: stop writing the transcript, keep everything else running
                NSLog("OpenOats Extras: transcript.md no longer written: \(error.localizedDescription)")
                try? transcript?.close()
                transcript = nil
            }
            unsent.append(Date())
            onEvent?(.line(line, sinceSpeechEnd: readAt.map { Date().timeIntervalSince($0) }))
            ask()
        } else {
            volatile[speaker] = text
            onEvent?(.volatile(speaker, text))
        }
        onChange?()
    }

    /// One turn in flight at a time; lines that finalise meanwhile go out together in the next turn.
    private func ask() {
        guard phase < .stopping, inFlight == nil, !unsent.isEmpty, let key = apiKey() else { return }
        let waiting = unsent
        unsent = []
        let request = cardRequest(brief: brief, lines: lines, board: board, elapsed: elapsed)
        let sent = Date()
        onEvent?(.asking(newLines: waiting.count))
        inFlight = Task {
            do {
                let answer = try await askClaude(request, key: key)
                let now = Date()
                failures = 0
                board = reduce(board, .reply(answer.reply))
                status = "Listening"
                onEvent?(.cards(answer.reply, seconds: now.timeIntervalSince(sent), firstToken: answer.firstToken,
                                usage: answer.usage, sinceLines: waiting.map { now.timeIntervalSince($0) }))
            } catch where !Task.isCancelled {
                failures += 1
                status = error.localizedDescription
                onEvent?(.failed(error.localizedDescription))
                try? await Task.sleep(for: .seconds(backoff(failures: failures, retryAfter: (error as? ModelError)?.retryAfter)))
            } catch {}
            inFlight = nil
            onChange?()
            ask()
        }
    }
}

/// Part of `--selftest`: a stop that lands while start() waits ends the assistant for good, and stopped stays stopped.
@available(macOS 26, *)
@MainActor
func lifecycleSelfTest() async {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openoats-extras-lifecycle-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { preconditionFailure("lifecycle selftest never reached stopped") }
    let a = CallAssistant(meeting: dir, brief: "B")
    let starting = Task { await a.start() }
    while a.phase == .idle { await Task.yield() }
    precondition(a.phase == .starting, "start did not wait on the speech model")
    await a.stop()
    await starting.value
    precondition(a.phase == .stopped && a.status == "Starting…", "start resumed after a stop: \(a.phase) \(a.status)")
    let b = CallAssistant(meeting: dir, brief: "B")
    await b.stop()
    await b.start()
    precondition(b.phase == .stopped, "start ran after a stop")
    print("assistant lifecycle selftest ok")
}

// MARK: - Command line

func percentile(_ xs: [Double], _ p: Double) -> String {
    guard !xs.isEmpty else { return "-" }
    let s = xs.sorted()
    return String(format: "%.2f", s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))])
}

func printBoard(_ board: Board, _ brief: Brief, elapsed: Double) {
    let (top, more) = onScreen(board.cards)
    for c in top { print("    [\(c.urgency)] \(c.kind.rawValue)\(c.who.isEmpty ? "" : " · \(c.who)") \(c.id)\(c.state.isPinned ? " (pinned)" : ""): \(c.text)") }
    if !more.isEmpty { print("    +\(more.count) more: " + more.map(\.id).joined(separator: ", ")) }
    let mark: [Item.Status: String] = [.open: "○", .raised: "◐", .done: "✓"]
    for item in board.items where item.status != .open || item.byUser { print("    \(mark[item.status]!) \(item.id): \(item.text)\(item.outcome.isEmpty ? "" : "  [\(item.outcome)]")") }
    print("    \(callTime(brief, elapsed: elapsed, said: board.segment))")
}

/// `OpenOatsExtras --assist <meetingDir> [--brief <file>]`: runs the assistant without UI, prints lines and cards as they come,
/// and the measured delays when the meeting stops recording. `scripts/fake-meeting.py --score` times the output against speech.
@available(macOS 26, *)
@MainActor
func assistHeadless(meeting: URL, briefFile: URL?) async {
    let brief = (try? String(contentsOf: briefFile ?? meeting.appendingPathComponent("assistant/brief.md"), encoding: .utf8)) ?? ""
    guard !brief.isEmpty else { print("no brief: pass --brief <file>"); exit(1) }
    let assistant = CallAssistant(meeting: meeting, brief: brief)
    let t0 = Date()
    var lineLag: [Double] = [], cardLag: [Double] = [], turn: [Double] = [], firstToken: [Double] = [], total = Usage()
    func stamp() -> String { String(format: "%7.2f", Date().timeIntervalSince(t0)) }
    func lagText(_ lag: Double?) -> String { lag.map { String(format: " (+%.2fs)", $0) } ?? "" }
    assistant.onEvent = { event in
        switch event {
        case let .volatile(speaker, text):
            print("\(stamp()) \(speaker.rawValue) ~ \(text)")
        case let .line(line, lag):
            if let lag { lineLag.append(lag) }
            print("\(stamp()) \(line.speaker.rawValue) = [\(clock(line.start))] \(line.text)\(lagText(lag))")
        case let .asking(n):
            print("\(stamp()) request sent (\(n) new lines)")
        case let .cards(reply, seconds, first, usage, since):
            turn.append(seconds)
            total.fresh += usage.fresh; total.written += usage.written; total.read += usage.read; total.out += usage.out
            firstToken.append(first)
            cardLag += since
            print("\(stamp()) cards in \(String(format: "%.2f", seconds))s (first token \(String(format: "%.2f", first))s, \(usage.out) tokens out, in: \(usage.fresh) new, \(usage.written) cached now, \(usage.read) from cache, "
                  + "\(since.map { String(format: "%.1f", $0) }.joined(separator: "/"))s after the lines); handled: \(reply.handled), segment: \(reply.segment)")
            printBoard(assistant.board, assistant.brief, elapsed: assistant.elapsed)
        case let .failed(message):
            print("\(stamp()) error: \(message)")
        }
    }
    print("started \(t0.timeIntervalSince1970), model \(cardModel), brief \(brief.count) chars, checklist: \(assistant.brief.checklist.count) items, \(assistant.brief.agenda.count) agenda segments, hints: \(assistant.brief.vocabulary.joined(separator: ", "))")
    // Ctrl-C stops the way closing the panel does.
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler { print("\(stamp()) stopping (Ctrl-C)"); Task { await assistant.stop() } }
    interrupt.resume()
    await assistant.start()
    while !assistant.done { try? await Task.sleep(nanoseconds: 200_000_000) }
    interrupt.cancel()
    print("""
    measured (seconds)            n    p50    p90
    speech end -> final line     \(lineLag.count)  \(percentile(lineLag, 0.5))  \(percentile(lineLag, 0.9))
    final line -> cards          \(cardLag.count)  \(percentile(cardLag, 0.5))  \(percentile(cardLag, 0.9))
    model turn                   \(turn.count)  \(percentile(turn, 0.5))  \(percentile(turn, 0.9))
    model first token            \(firstToken.count)  \(percentile(firstToken, 0.5))  \(percentile(firstToken, 0.9))
    tokens in: \(total.fresh) new, \(total.written) cached now, \(total.read) from cache; \(total.out) out
    """)
    exit(0)
}

/// `OpenOatsExtras --cards <brief> <transcript> [cards.json]`: one model turn on a saved transcript, to tune the prompt.
/// The transcript has `[mm:ss] You|Them: text` lines; cards.json is `[{id, kind, who, text, urgency, state}]`.
func cardsOnce(brief: URL, transcript: URL, cards file: URL?) async {
    struct Planted: Decodable { var id: String; var kind: CardKind; var who: String?; var text: String; var urgency: Int; var state: String }
    guard let briefText = try? String(contentsOf: brief, encoding: .utf8), let text = try? String(contentsOf: transcript, encoding: .utf8) else {
        print("cannot read the brief or transcript"); exit(1)
    }
    let lines = text.split(separator: "\n").compactMap { row -> Line? in
        guard let m = row.wholeMatch(of: #/\[([\d:]+)\] (You|Them): (.*)/#) else { return nil }
        let seconds = m.1.split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
        return Line(speaker: Speaker(rawValue: String(m.2))!, start: seconds, text: String(m.3))
    }
    let parsed = Brief(briefText), elapsed = lines.last?.start ?? 0
    var board = Board(parsed)
    if let file, let planted = try? JSONDecoder().decode([Planted].self, from: Data(contentsOf: file)) {
        board.cards = planted.enumerated().map { i, p in
            Card(id: p.id, kind: p.kind, who: p.who ?? "", text: p.text, urgency: p.urgency,
                 state: p.state == "pinned" ? .pinned(slot: i % topSlots) : p.state == "handled" ? .handled : .live)
        }
    }
    guard let key = apiKey() else { print("no Claude API key"); exit(1) }
    let started = Date()
    do {
        let answer = try await askClaude(cardRequest(brief: parsed, lines: lines, board: board, elapsed: elapsed), key: key)
        print(String(format: "%@: %.2fs, first token %.2fs, %d tokens out, %d lines in", cardModel, Date().timeIntervalSince(started), answer.firstToken, answer.usage.out, lines.count))
        print("  returned: " + answer.reply.cards.map { "[\($0.urgency)] \($0.kind.rawValue) \($0.who) \($0.id): \($0.text)" }.joined(separator: "\n            "))
        print("  handled: \(answer.reply.handled), items: \(answer.reply.items.map { "\($0.id) \($0.status.rawValue) \($0.outcome)" }), segment: \(answer.reply.segment)")
        print("  on screen:")
        printBoard(reduce(board, .reply(answer.reply)), parsed, elapsed: elapsed)
        exit(0)
    } catch {
        print("error: \(error.localizedDescription)")
        exit(1)
    }
}
