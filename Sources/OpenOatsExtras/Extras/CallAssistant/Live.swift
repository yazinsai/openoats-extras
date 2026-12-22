import AVFAudio
import Foundation
import Speech

// The live side of the Call Assistant: tail OpenOats' growing tracks, transcribe them on the Mac, and ask what to say.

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
    case shown(Answer, sinceWords: Double)  // an answer's first words reach the panel, seconds after Them's last new words
    case replied(String, seconds: Double, firstToken: Double, usage: Usage)
    case failed(String)
}

/// One meeting's assistant: two tracks in, one answer at a time out, files in `<meeting>/assistant/`.
@available(macOS 26, *)
@MainActor
final class CallAssistant {
    let meeting: URL
    let brief: Brief
    private(set) var lines: [Line] = []
    private(set) var answer: Answer?          // what's on the panel; stays until the next one
    private(set) var status = "Starting…"
    /// idle → starting → running → stopping → stopped. Stopped is terminal; a stop while starting is picked up by start().
    enum Phase: Comparable { case idle, starting, running, stopping, stopped }
    private(set) var phase = Phase.idle
    var done: Bool { phase == .stopped }
    var onChange: (() -> Void)?
    var onEvent: ((LiveEvent) -> Void)?

    private let pause = 0.5                   // seconds without new words from Them before asking
    private var tracks: [Track] = []
    private var hearing = ""                  // Them's words not finalised yet
    private var asked: [String] = []          // Them's words when the last request went out
    private var themAt = Date.distantPast     // when each side last said something new
    private var youAt = Date.distantPast
    private var timer: Task<Void, Never>?     // the wait for Them to pause
    private var turn: Task<Void, Never>?      // the one model turn allowed at a time
    private var showing = false               // the turn in flight has put its answer on the panel
    private var failures = 0                  // failed turns in a row
    private var retryAt = Date.distantPast
    private var watch: Timer?
    private var transcript: FileHandle?
    private var awake: NSObjectProtocol?

    init(meeting: URL, brief: String) {
        self.meeting = meeting
        self.brief = Brief(brief)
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
        // Without this macOS naps a menu bar app, and answers land seconds late.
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

    /// Sends nothing more to Claude (the turn in flight is cancelled), finishes transcribing what was
    /// recorded into transcript.md, and closes it.
    private func teardown() async {
        phase = .stopping
        watch?.invalidate()
        timer?.cancel()
        turn?.cancel()
        for track in tracks { await track.finish() }
        tracks = []
        await turn?.value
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
            if speaker == .them { hearing = "" }
            if !text.isEmpty { add(Line(speaker: speaker, start: start, text: text), readAt: readAt) }
        } else {
            if speaker == .them { hearing = text }
            onEvent?(.volatile(speaker, text))
        }
        guard !text.isEmpty else { return }
        if speaker == .you { youAt = Date() } else { themSpoke(finished: result.isFinal) }
    }

    private func add(_ line: Line, readAt: Date?) {
        lines.append(line)
        do {
            try transcript?.write(contentsOf: Data("[\(clock(line.start))] \(line.speaker.rawValue): \(line.text)\n".utf8))
        } catch {  // a full disk: stop writing the transcript, keep everything else running
            NSLog("OpenOats Extras: transcript.md no longer written: \(error.localizedDescription)")
            try? transcript?.close()
            transcript = nil
        }
        onEvent?(.line(line, sinceSpeechEnd: readAt.map { Date().timeIntervalSince($0) }))
    }

    /// Them's words so far, so a sentence that finalises just as it was heard is not asked about twice.
    private var themWords: [String] {
        Array(plainWords((lines.filter { $0.speaker == .them }.suffix(8).map(\.text) + [hearing]).joined(separator: " ")).suffix(60))
    }

    /// New words from Them: drop a turn that hasn't shown anything (it was asked too early), and ask once they pause.
    private func themSpoke(finished: Bool) {
        guard phase == .running, themWords != asked else { return }
        themAt = Date()
        if !showing, turn != nil { turn?.cancel(); turn = nil; asked = [] }
        ask(after: finished ? 0 : pause)
    }

    private func ask(after delay: Double) {
        timer?.cancel()
        timer = Task {
            var wait = max(delay, retryAt.timeIntervalSinceNow)
            // Hold while an answer is still being written, or while you are talking: the panel never changes under you.
            repeat {
                try? await Task.sleep(for: .seconds(max(0, wait)))
                if Task.isCancelled { return }
                wait = 0.2
            } while turn != nil || Date().timeIntervalSince(youAt) < 1
            ask()
        }
    }

    private func ask() {
        guard phase == .running, themWords != asked, let key = apiKey() else { return }
        asked = themWords
        showing = false
        let request = answerRequest(brief: brief, lines: lines, hearing: hearing, onScreen: answer)
        let sent = Date(), spoke = themAt
        turn = Task {
            do {
                let reply = try await streamClaude(system: answerPrompt, parts: request, key: key, model: answerModel, maxTokens: 300) { [weak self] text in
                    if !Task.isCancelled { self?.show(text, done: false, spoke: spoke) }
                }
                if Task.isCancelled { return }
                show(reply.text, done: true, spoke: spoke)
                failures = 0
                status = "Listening"
                onEvent?(.replied(reply.text, seconds: Date().timeIntervalSince(sent), firstToken: reply.firstToken, usage: reply.usage))
            } catch {
                if Task.isCancelled { return }  // replaced by a newer turn, or stopped
                failures += 1
                retryAt = Date().addingTimeInterval(backoff(failures: failures, retryAfter: (error as? ModelError)?.retryAfter))
                asked = []
                fail(error.localizedDescription)
                ask(after: 0)
            }
            showing = false
            turn = nil
            onChange?()
        }
    }

    private func show(_ reply: String, done: Bool, spoke: Date) {
        guard let new = readAnswer(reply, done: done, prepared: brief.answers) else { return }
        if !showing { onEvent?(.shown(new, sinceWords: Date().timeIntervalSince(spoke))) }
        showing = true
        guard new != answer else { return }
        answer = new
        onChange?()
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

/// `OpenOatsExtras --assist <meetingDir> [--brief <file>]`: runs the assistant without UI, prints lines and answers as they
/// come, and the measured delays when the meeting stops recording. `scripts/fake-meeting.py --score` times them against speech.
@available(macOS 26, *)
@MainActor
func assistHeadless(meeting: URL, briefFile: URL?) async {
    let brief = (try? String(contentsOf: briefFile ?? meeting.appendingPathComponent("assistant/brief.md"), encoding: .utf8)) ?? ""
    guard !brief.isEmpty else { print("no brief: pass --brief <file>"); exit(1) }
    let assistant = CallAssistant(meeting: meeting, brief: brief)
    let t0 = Date()
    var lineLag: [Double] = [], shownLag: [Double] = [], turn: [Double] = [], firstToken: [Double] = [], total = Usage()
    func stamp() -> String { String(format: "%7.2f", Date().timeIntervalSince(t0)) }
    assistant.onEvent = { event in
        switch event {
        case let .volatile(speaker, text):
            print("\(stamp()) \(speaker.rawValue) ~ \(text)")
        case let .line(line, lag):
            if let lag { lineLag.append(lag) }
            print("\(stamp()) \(line.speaker.rawValue) = [\(clock(line.start))] \(line.text)\(lag.map { String(format: " (+%.2fs)", $0) } ?? "")")
        case let .shown(answer, since):
            shownLag.append(since)
            print("\(stamp()) shown (+\(String(format: "%.2f", since))s): \(answer.question)")
        case let .replied(text, seconds, first, usage):
            turn.append(seconds)
            firstToken.append(first)
            total.fresh += usage.fresh; total.written += usage.written; total.read += usage.read; total.out += usage.out
            print("\(stamp()) reply in \(String(format: "%.2f", seconds))s (first token \(String(format: "%.2f", first))s): \(text.split(separator: "\n").joined(separator: " | "))")
        case let .failed(message):
            print("\(stamp()) error: \(message)")
        }
    }
    print("started \(t0.timeIntervalSince1970), model \(answerModel), brief \(brief.count) chars, \(assistant.brief.answers.count) prepared answers")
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
    last words -> answer shown   \(shownLag.count)  \(percentile(shownLag, 0.5))  \(percentile(shownLag, 0.9))
    model turn                   \(turn.count)  \(percentile(turn, 0.5))  \(percentile(turn, 0.9))
    model first token            \(firstToken.count)  \(percentile(firstToken, 0.5))  \(percentile(firstToken, 0.9))
    tokens in: \(total.fresh) new, \(total.written) cached now, \(total.read) from cache; \(total.out) out
    """)
    exit(0)
}

/// `OpenOatsExtras --answer <brief> <transcript>`: one model turn on a saved transcript (`[mm:ss] You|Them: text` lines), to tune the prompt.
func answerOnce(brief: URL, transcript: URL) async {
    guard let briefText = try? String(contentsOf: brief, encoding: .utf8), let text = try? String(contentsOf: transcript, encoding: .utf8) else {
        print("cannot read the brief or transcript"); exit(1)
    }
    let lines = text.split(separator: "\n").compactMap { row -> Line? in
        guard let m = row.wholeMatch(of: #/\[([\d:]+)\] (You|Them): (.*)/#) else { return nil }
        let seconds = m.1.split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
        return Line(speaker: Speaker(rawValue: String(m.2))!, start: seconds, text: String(m.3))
    }
    guard let key = apiKey() else { print("no Claude API key"); exit(1) }
    let started = Date()
    do {
        let reply = try await streamClaude(system: answerPrompt, parts: answerRequest(brief: Brief(briefText), lines: lines, hearing: "", onScreen: nil),
                                           key: key, model: answerModel, maxTokens: 300)
        print(String(format: "%@: %.2fs, first token %.2fs\n", answerModel, Date().timeIntervalSince(started), reply.firstToken) + reply.text)
        exit(0)
    } catch {
        print("error: \(error.localizedDescription)")
        exit(1)
    }
}
