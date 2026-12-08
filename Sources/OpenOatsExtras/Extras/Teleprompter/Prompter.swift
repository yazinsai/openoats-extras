import Foundation
import Speech

// The teleprompter's data: the parsed script, where you are in it, and the one place that changes (`reduce`), the aligner
// that follows your voice, the model turn for paraphrase, the live listener and `--prompt`. The panel is PrompterPanel.swift.

let placeModel = ProcessInfo.processInfo.environment["OPENOATS_EXTRAS_PROMPT_MODEL"] ?? "claude-haiku-5-5"
let heardWindow = 10          // last heard words aligned each time
let nearBack = 6, nearAhead = 90  // the near window, in words around your place
let nearBar = 2.6, nearContent = 2, farContent = 6
let coveredShare = 0.6        // a passage said this far counts as covered
let passageMax = 45           // longer runs split at sentence ends

// MARK: - Script

enum CueKind: Equatable { case pause, longPause, click, screen, other }

enum Token: Equatable {
    case word(String)                     // as written, punctuation included
    case cue(CueKind, String)             // a [stage direction] and its label
    case heading(String, note: String)    // "PART 1 — OPENING", note "2 min" from a trailing "(2 min)"
    case lineBreak                        // the end of a script line
    case gap                              // a blank line or ---
}

struct Passage: Equatable {
    let id: String          // "p1"…
    let words: Range<Int>   // word numbers (indices into Script.words)
    let tokens: Range<Int>  // first word's token to just after the last word's
    let heading: String
}

/// Lowercased, accents and punctuation dropped, digits kept: "1,300" → "1300", "André" → "andre", "→" → "".
func norm(_ s: String) -> String {
    s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
}

let stopWords: Set<String> = ["the", "a", "an", "and", "to", "of", "it", "its", "is", "that", "so", "we", "you", "i", "in", "on", "for", "this",
    "be", "are", "was", "at", "or", "but", "with", "as", "by", "he", "she", "they", "them", "his", "her", "our", "my", "your", "their", "if",
    "not", "no", "do", "from", "what", "which", "there", "here", "can", "will", "just", "me", "us", "im", "ill", "were", "all", "up", "out", "then", "now"]

/// The pasted script, parsed once.
struct Script {
    let text: String
    let tokens: [Token]
    let words: [Int]          // token index of each word that can be matched against speech, in reading order
    let norms: [String]       // the matching form of each of those words
    let wordOf: [Int?]        // per token: its word number, nil for cues, headings, breaks and "—"
    let passages: [Passage]
    let passageOf: [Int]      // per word number: its passage

    init(_ text: String) {
        self.text = text
        var tokens: [Token] = [], words: [Int] = [], norms: [String] = []
        var passages: [Passage] = [], passageOf: [Int] = [], heading = ""
        var run: [Int] = []  // word numbers of the passage being built
        func flush() {
            guard !run.isEmpty else { return }
            // Split long runs at sentence ends, so a passage is one or a few sentences.
            var piece: [Int] = []
            var pieces: [[Int]] = []
            var sentence: [Int] = []
            for w in run {
                sentence.append(w)
                guard case let .word(display) = tokens[words[w]], let last = display.last(where: { !"\"”’')".contains($0) }), ".?!…:".contains(last) else { continue }
                if !piece.isEmpty, piece.count + sentence.count > passageMax { pieces.append(piece); piece = [] }
                piece += sentence
                sentence = []
            }
            if !piece.isEmpty, !sentence.isEmpty, piece.count + sentence.count > passageMax { pieces.append(piece); piece = [] }
            pieces.append(piece + sentence)
            for p in pieces where !p.isEmpty {
                passageOf += Array(repeating: passages.count, count: p.count)
                passages.append(Passage(id: "p\(passages.count + 1)", words: p.first!..<p.last! + 1, tokens: words[p.first!]..<words[p.last!] + 1, heading: heading))
            }
            run = []
        }
        func gap() { if let last = tokens.last, last != .gap { if last == .lineBreak { tokens.removeLast() }; tokens.append(.gap) } }
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.allSatisfy({ $0 == "-" }) && line.count >= 3 { flush(); gap(); continue }
            for noise in ["**", "*", "`", "_"] { line = line.replacingOccurrences(of: noise, with: "") }
            if line.hasPrefix("#") {
                flush(); gap()
                var title = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces), note = ""
                if let m = title.firstMatch(of: #/\s*\(([^)]*)\)\s*$/#) { note = String(m.1); title.removeSubrange(m.range) }
                heading = title
                tokens.append(.heading(title, note: note))
                continue
            }
            while line.hasPrefix(">") { line = line.dropFirst().trimmingCharacters(in: .whitespaces) }
            for piece in line.matches(of: #/\[[^\]]*\]|[^\s\[]+/#).map({ String($0.output) }) {
                if piece.hasPrefix("["), piece.hasSuffix("]") {
                    tokens.append(cue(String(piece.dropFirst().dropLast())))
                    continue
                }
                let n = norm(piece)
                if !n.isEmpty {
                    run.append(words.count)
                    words.append(tokens.count)
                    norms.append(n)
                }
                tokens.append(.word(piece))
            }
            tokens.append(.lineBreak)
        }
        flush()
        while let last = tokens.last, last == .gap || last == .lineBreak { tokens.removeLast() }
        var wordOf = [Int?](repeating: nil, count: tokens.count)
        for (w, t) in words.enumerated() { wordOf[t] = w }
        (self.tokens, self.words, self.norms, self.wordOf, self.passages, self.passageOf) = (tokens, words, norms, wordOf, passages, passageOf)
    }
}

/// "[pause]", "[long pause]", "[next]", "[→]", "[CLICK: …]", "[SCREEN: …]", anything else.
func cue(_ inner: String) -> Token {
    let text = inner.trimmingCharacters(in: .whitespaces), lower = text.lowercased()
    func rest(after word: String) -> String {
        String(text.dropFirst(word.count)).trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces))
    }
    if lower == "pause" { return .cue(.pause, "") }
    if lower == "long pause" { return .cue(.longPause, "") }
    if lower == "next" || lower == "→" { return .cue(.click, "Next") }
    if lower.hasPrefix("click") { let r = rest(after: "click"); return .cue(.click, r.isEmpty ? "Click" : r) }
    if lower.hasPrefix("screen") { let r = rest(after: "screen"); return .cue(.screen, r.isEmpty ? "Screen" : r) }
    return .cue(.other, text)
}

// MARK: - The aligner

/// How well a heard word matches a script word: exact 1 (0.3 for a stop word), close 0.7, else a mismatch.
func wordScore(_ heard: String, _ script: String) -> Double {
    if heard == script { return stopWords.contains(script) ? 0.3 : 1 }
    if heard.count >= 5, script.count >= 5, heard.prefix(5) == script.prefix(5) || withinOneEdit(heard, script) { return 0.7 }
    return -0.6
}

func withinOneEdit(_ a: String, _ b: String) -> Bool {
    let a = Array(a), b = Array(b)
    guard abs(a.count - b.count) <= 1 else { return false }
    var i = 0, j = 0, edits = 0
    while i < a.count, j < b.count {
        if a[i] == b[j] { i += 1; j += 1; continue }
        edits += 1
        if edits > 1 { return false }
        if a.count > b.count { i += 1 } else if b.count > a.count { j += 1 } else { i += 1; j += 1 }
    }
    return edits + (a.count - i) + (b.count - j) <= 1
}

struct Alignment: Equatable {
    var score: Double
    var lastHeard: Int        // the newest heard word in the match
    var matched: [Int]        // script positions matched, in order
    var content: Int          // matched words that are not stop words
}

/// Local alignment (Smith–Waterman) of the heard words against a run of script words. Skipping a script word costs less
/// than an extra heard word, since people skip script more than they add to it. Ties go to the lowest `rank`.
func align(_ heard: [String], _ script: [String], rank: (Int) -> Int = { $0 }) -> Alignment? {
    let n = heard.count, m = script.count
    guard n > 0, m > 0 else { return nil }
    let gapSpeech = 0.4, gapScript = 0.25, w = m + 1
    var score = [Double](repeating: 0, count: (n + 1) * w), step = [UInt8](repeating: 0, count: (n + 1) * w)  // 1 match, 2 extra heard, 3 skipped script
    var best = (score: 0.0, i: 0, j: 0)
    for i in 1...n {
        for j in 1...m {
            let options = [(score[(i - 1) * w + j - 1] + wordScore(heard[i - 1], script[j - 1]), UInt8(1)),
                           (score[(i - 1) * w + j] - gapSpeech, UInt8(2)), (score[i * w + j - 1] - gapScript, UInt8(3))]
            let pick = options.max { $0.0 < $1.0 }!
            guard pick.0 > 0 else { continue }
            score[i * w + j] = pick.0
            step[i * w + j] = pick.1
            if pick.0 > best.score + 1e-9 || abs(pick.0 - best.score) < 1e-9 && rank(j - 1) < rank(best.j - 1) { best = (pick.0, i, j) }
        }
    }
    guard best.score > 0 else { return nil }
    var (i, j) = (best.i, best.j), matched: [Int] = [], content = 0
    while i > 0, j > 0, step[i * w + j] != 0 {
        switch step[i * w + j] {
        case 1:
            if wordScore(heard[i - 1], script[j - 1]) > 0 {
                matched.append(j - 1)
                if !stopWords.contains(script[j - 1]) { content += 1 }
            }
            i -= 1; j -= 1
        case 2: i -= 1
        default: j -= 1
        }
    }
    return Alignment(score: best.score, lastHeard: best.i - 1, matched: matched.reversed(), content: content)
}

// MARK: - Where you are

/// Everything about your place, changed only by `reduce`.
struct Prompter {
    let script: Script
    var place = 0                 // the next unread word (a word number; words.count at the end)
    var spoken: [Bool]            // per word: heard said
    var covered: Set<Int> = []    // passages said out of order, folded until you unfold them
    var unfolded: Set<Int> = []
    var jump = true               // far moves and far folds allowed

    init(_ script: Script, place: Int = 0) {
        self.script = script
        spoken = Array(repeating: false, count: script.words.count)
        self.place = min(max(0, place), script.words.count)
    }

    func folded(_ passage: Int) -> Bool { covered.contains(passage) && !unfolded.contains(passage) }
    /// The token your place is on: the next unread word's, or the end.
    var placeToken: Int { place < script.words.count ? script.words[place] : script.tokens.count }
    func dim(_ token: Int) -> Bool { token < placeToken || script.wordOf[token].map { spoken[$0] } == true }
    var progress: Double { script.words.isEmpty ? 0 : Double(place) / Double(script.words.count) }
    var currentPassage: Int? { place < script.words.count ? script.passageOf[place] : nil }

    /// 6 words back to 90 ahead of your place, leaving out folded passages.
    var nearWindow: [Int] {
        var back: [Int] = [], ahead: [Int] = [], w = place - 1
        while w >= 0, back.count < nearBack { if !folded(script.passageOf[w]) { back.append(w) }; w -= 1 }
        w = place
        while w < script.words.count, ahead.count < nearAhead { if !folded(script.passageOf[w]) { ahead.append(w) }; w += 1 }
        return back.reversed() + ahead
    }

    /// After a move: passages ahead that are mostly said fold, then the place glides past folded passages and words you
    /// already said out of order, so the eye line lands on something still to say.
    fileprivate mutating func settle() {
        for (i, p) in script.passages.enumerated() where p.words.lowerBound >= place && !covered.contains(i) && !unfolded.contains(i) {
            if Double(p.words.filter { spoken[$0] }.count) >= coveredShare * Double(p.words.count) { covered.insert(i) }
        }
        while place < script.words.count {
            if folded(script.passageOf[place]) { place = script.passages[script.passageOf[place]].words.upperBound } else if spoken[place] { place += 1 } else { break }
        }
    }
}

enum PrompterEvent {
    case heard([String])                       // the last words heard, normalised, oldest first
    case model(covered: [String], at: String?) // passage ids from the model
    case click(word: Int)                      // "I'm here"
    case unfold(Int)                           // a passage
    case jump(Bool)
    case restart
}

func reduce(_ state: Prompter, _ event: PrompterEvent) -> Prompter {
    var s = state
    let script = s.script
    switch event {
    case .heard(let heard):
        let near = s.nearWindow
        if let m = align(heard, near.map { script.norms[$0] }), m.score >= nearBar, m.content >= nearContent {
            let end = near[m.matched.last!]
            if end + 1 > s.place {
                s.place = end + 1
                m.matched.forEach { s.spoken[near[$0]] = true }
            }
            // It explains what you just said: you are here.
            if m.lastHeard >= heard.count - 3 { break }
        }
        // Nothing near explains the newest words: look across the whole script, with a much higher bar.
        guard s.jump else { break }
        let all = script.words.indices.filter { !s.folded(script.passageOf[$0]) }
        guard let m = align(heard, all.map { script.norms[$0] }, rank: { abs(all[$0] - s.place) }), m.content >= farContent else { break }
        let end = all[m.matched.last!]
        guard end + 1 > s.place || end + 1 < s.place - nearBack else { break }
        s.place = end + 1
        m.matched.forEach { s.spoken[all[$0]] = true }
    case let .model(covered, at):
        let ids = Dictionary(uniqueKeysWithValues: script.passages.enumerated().map { ($1.id, $0) })
        let reach = s.place + nearAhead
        let said = covered.compactMap { ids[$0] }
        for p in said {
            let words = script.passages[p].words
            guard words.upperBound > s.place else { continue }  // behind you
            if words.lowerBound <= reach {  // read in your own words: move past it
                words.forEach { s.spoken[$0] = true }
                s.place = max(s.place, words.upperBound)
            } else if s.jump, !s.unfolded.contains(p) {
                s.covered.insert(p)
            }
        }
        // A folded passage stays folded: saying its first line again is not a reason to go back to it.
        if let a = at.flatMap({ ids[$0] }), !said.contains(a), !s.folded(a) {
            let words = script.passages[a].words
            let near = words.lowerBound >= s.place - nearBack && words.lowerBound <= reach
            if !words.contains(s.place), words.lowerBound != s.place, near || s.jump { s.place = words.lowerBound }
        }
    case .click(let word):
        s.place = min(max(0, word), script.words.count)
        // Everything after where you said you are is unread again, so passages you read earlier don't fold. Folds stay.
        for w in s.place..<script.words.count { s.spoken[w] = false }
        return s
    case .unfold(let p):
        s.unfolded.insert(p)
        return s
    case .jump(let on):
        s.jump = on
        return s
    case .restart:
        s = Prompter(script)
        s.jump = state.jump
    }
    s.settle()
    return s
}

// MARK: - The model turn (only for paraphrase)

let placePrompt = """
You follow a speaker reading a script aloud on a live call, so a teleprompter keeps their place. They paraphrase, skip lines, \
ad-lib, and sometimes answer a question with a passage from later in the script.

You get the script's PASSAGES (id, the heading it sits under, text), CURRENT (the passage the teleprompter thinks they are in), \
FOLDED (passages already marked as said), and their LATEST SPEECH (on-device speech-to-text, expect errors).

Return:
- covered: ids of passages the LATEST SPEECH said in substance, verbatim or in other words: most of the passage's points, \
not one shared word or topic. Usually CURRENT or a passage shortly after it; a later passage only when the speech clearly says it. \
[] when the speech is off script (small talk, an answer of their own, an aside).
- at: the id of a passage the speaker is part way through saying now, when it is not CURRENT and not in covered. Otherwise "".
"""

let placeSchema: [String: Any] = [
    "type": "object", "additionalProperties": false, "required": ["at", "covered"],
    "properties": ["covered": ["type": "array", "items": ["type": "string"]], "at": ["type": "string"]],
]

struct PlaceReply: Decodable { var covered: [String]; var at: String }

/// The passages (cached: they never change for a script), then where you are and the last two sentences you said.
func placeRequest(_ s: Prompter, said: [String]) -> [String] {
    let passages = s.script.passages.map { p -> String in
        let text = s.script.tokens[p.tokens].compactMap { if case let .word(w) = $0 { w } else { nil } }.joined(separator: " ")
        return "\(p.id)\(p.heading.isEmpty ? "" : " [\(p.heading)]"): \(text)"
    }
    let folded = s.covered.sorted().filter(s.folded).map { s.script.passages[$0].id }
    return ["PASSAGES:\n" + passages.joined(separator: "\n"),
            """
            CURRENT: \(s.currentPassage.map { s.script.passages[$0].id } ?? "(the end)")
            FOLDED: \(folded.isEmpty ? "(none)" : folded.joined(separator: ", "))
            LATEST SPEECH:
            \(said.map { "- " + $0 }.joined(separator: "\n"))
            """]
}

// MARK: - Listening

/// One loaded script and your place in it, plus the mic listener while a call records.
@available(macOS 26, *)
@MainActor
final class Teleprompter {
    private(set) var state: Prompter
    private(set) var meeting: URL?
    var following = true                       // off: heard words move nothing
    var onChange: ((_ before: Prompter) -> Void)?
    var onHeard: (() -> Void)?                 // words arrived (the listening dot)
    /// Each move of your place: from, to, what moved it, and seconds since the audio that moved it was read.
    var onMove: ((_ from: Int, _ to: Int, _ by: String, _ lag: Double?) -> Void)?
    var onModel: ((_ reply: PlaceReply?, _ error: String?, _ seconds: Double) -> Void)?
    var problem: String?

    private var track: Track?
    private var finals: [String] = [], volatile: [String] = [], said: [String] = []
    private var movedThisSentence = false
    private var inFlight: Task<Void, Never>?
    private var failures = 0
    private var awake: NSObjectProtocol?
    var modelTurns = 0

    init(script: Script, place: Int = 0) { state = Prompter(script, place: place) }

    func send(_ event: PrompterEvent, by: String = "you", lag: Double? = nil) {
        let before = state
        state = reduce(state, event)
        if state.place != before.place { onMove?(before.place, state.place, by, lag) }
        onChange?(before)
    }

    /// Starts transcribing the meeting's mic track from where it is now. Returns why it could not, or nil.
    func listen(to meeting: URL) async -> String? {
        guard self.meeting == nil else { return nil }
        self.meeting = meeting
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            return "English speech recognition is not available on this Mac"
        }
        let track = Track(url: meeting.appendingPathComponent("mic.pcm"), speaker: .you, locale: locale, hints: terms(state.script.text, names: []))
        do {
            try await track.start { [weak self] result, _, readAt in self?.heard(result, readAt: readAt) }
        } catch {
            self.meeting = nil
            return "Could not start transcription: \(error.localizedDescription)"
        }
        guard self.meeting == meeting else { await track.finish(); return nil }  // stopped while starting
        self.track = track
        // Without this macOS naps a menu bar app, and the place lands seconds late.
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Teleprompter")
        onChange?(state)
        return nil
    }

    func stopListening() async {
        meeting = nil
        inFlight?.cancel()
        inFlight = nil
        awake.map(ProcessInfo.processInfo.endActivity)
        awake = nil
        let t = track
        track = nil
        finals = []; volatile = []; said = []
        onChange?(state)
        await t?.finish()
    }

    private func heard(_ result: SpeechTranscriber.Result, readAt: Date?) {
        guard track != nil else { return }
        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        let words = text.split(whereSeparator: \.isWhitespace).map { norm(String($0)) }.filter { !$0.isEmpty }
        if result.isFinal { finals = Array((finals + words).suffix(heardWindow)); volatile = [] } else { volatile = words }
        if !words.isEmpty { onHeard?() }
        guard following else { return }
        let before = state.place
        send(.heard(Array((finals + volatile).suffix(heardWindow))), by: "voice", lag: readAt.map { Date().timeIntervalSince($0) })
        if state.place != before { movedThisSentence = true }
        guard result.isFinal, !words.isEmpty else { return }
        said = Array((said + [text]).suffix(2))
        if !movedThisSentence, words.count >= 4 { ask(readAt: readAt) }
        movedThisSentence = false
    }

    /// One request at a time, only for a finished sentence that did not move your place.
    private func ask(readAt: Date?) {
        guard inFlight == nil, let key = apiKey() else { return }
        let request = placeRequest(state, said: said)
        let sent = Date()
        modelTurns += 1
        inFlight = Task {
            do {
                let answer = try await streamClaude(system: placePrompt, schema: placeSchema, parts: request, key: key, model: placeModel, maxTokens: 300)
                guard let reply = try? JSONDecoder().decode(PlaceReply.self, from: Data(answer.text.utf8)) else { throw ModelError("Claude sent a reply that does not parse") }
                failures = 0
                onModel?(reply, nil, Date().timeIntervalSince(sent))
                if following, track != nil {
                    send(.model(covered: reply.covered, at: reply.at.isEmpty ? nil : reply.at), by: "model", lag: readAt.map { Date().timeIntervalSince($0) })
                }
            } catch where !Task.isCancelled {
                failures += 1
                onModel?(nil, error.localizedDescription, Date().timeIntervalSince(sent))
                try? await Task.sleep(for: .seconds(backoff(failures: failures, retryAfter: (error as? ModelError)?.retryAfter)))
            } catch {}
            inFlight = nil
        }
    }
}

// MARK: - Command line

/// `OpenOatsExtras --prompt <script> <meeting dir>`: follows a recording meeting without the panel and prints each move of your
/// place with its delay behind speech. `scripts/fake-meeting.py --score-prompt` checks the moves against what was said.
@available(macOS 26, *)
@MainActor
func promptHeadless(script file: URL, meeting: URL) async {
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { print("cannot read \(file.path)"); exit(1) }
    let prompter = Teleprompter(script: Script(text))
    let script = prompter.state.script
    let t0 = Date()
    var lags: [Double] = []
    func stamp() -> String { String(format: "%7.2f", Date().timeIntervalSince(t0)) }
    func words(before w: Int) -> String { script.norms[max(0, w - 4)..<w].joined(separator: " ") }
    prompter.onMove = { from, to, by, lag in
        if let lag { lags.append(lag) }
        print("\(stamp()) move \(from) -> \(to) by \(by)\(lag.map { String(format: " (+%.2fs)", $0) } ?? "") after \"\(words(before: to))\"")
    }
    prompter.onChange = { before in
        for p in prompter.state.covered.subtracting(before.covered) {
            print("\(stamp()) fold \(script.passages[p].id): \(script.norms[script.passages[p].words].prefix(6).joined(separator: " "))…")
        }
    }
    prompter.onModel = { reply, error, seconds in
        print("\(stamp()) model in \(String(format: "%.2f", seconds))s: " + (reply.map { "covered \($0.covered), at \"\($0.at)\"" } ?? "error \(error ?? "")"))
    }
    print("started \(t0.timeIntervalSince1970), \(script.words.count) words, \(script.passages.count) passages, model \(placeModel)\(apiKey() == nil ? " (no API key: local only)" : "")")
    for p in script.passages { print("passage \(p.id) words \(p.words.lowerBound)-\(p.words.upperBound): \(script.norms[p.words].prefix(8).joined(separator: " "))…") }
    if let problem = await prompter.listen(to: meeting) { print(problem); exit(1) }
    while isRecording(meeting) { try? await Task.sleep(for: .milliseconds(200)) }
    try? await Task.sleep(for: .seconds(2))
    await prompter.stopListening()
    print("""
    measured (seconds)          n    p50    p90
    audio read -> place move    \(lags.count)  \(percentile(lags, 0.5))  \(percentile(lags, 0.9))
    model turns: \(prompter.modelTurns); ended at word \(prompter.state.place) of \(script.words.count); folded: \(prompter.state.covered.sorted().map { script.passages[$0].id })
    """)
    exit(0)
}

// MARK: - Self-check (part of `OpenOatsExtras --selftest`)

func prompterSelfTest() {
    let filler = (1...15).map { "Filler sentence number \($0) goes right here." }.joined(separator: " ")
    let script = Script("""
    # Opening (2 min)

    Thanks for making time, **everyone**. [pause] Quick plan for today.
    [long pause]
    > A recap of where we are, then the data map.

    ---
    ## The map
    [SCREEN: share screen → Tab 1]
    This is the data map. The core idea is simple. Every person is one record. [next]
    [CLICK: journey "A talk"] [→] [DATE] Someone pitches a talk — and co-speakers get added for 1,300 fields at André's.

    ## Middle
    \(filler)

    ## Later
    Lia, this one's for you. Every sponsor gets a report of exactly what they got, with real numbers and booth leads.
    """)
    let headings = script.tokens.compactMap { if case let .heading(t, n) = $0 { "\(t)|\(n)" } else { nil } }
    precondition(headings == ["Opening|2 min", "The map|", "Middle|", "Later|"], "headings wrong: \(headings)")
    let cues = script.tokens.compactMap { if case let .cue(k, l) = $0 { "\(k):\(l)" } else { nil } }
    precondition(cues == ["pause:", "longPause:", "screen:share screen → Tab 1", "click:Next", "click:journey \"A talk\"", "click:Next", "other:DATE"], "cues wrong: \(cues)")
    precondition(script.tokens.contains(.word("everyone.")) && !script.tokens.contains(.word(">")) && script.norms.contains("1300") && script.norms.contains("andres")
                 && !script.norms.contains(""), "markdown noise or norms wrong: \(script.norms)")
    let later = script.passages.count - 1, laterID = script.passages[later].id
    precondition(script.passages.count == 6 && script.passages[0].heading == "Opening" && script.passages[later].heading == "Later"
                 && script.passages.allSatisfy { $0.words.count <= passageMax } && script.norms[script.passages[1].words].prefix(3) == ["this", "is", "the"],
                 "passages wrong: \(script.passages)")

    func heard(_ text: String) -> [String] { text.split(separator: " ").map { norm(String($0)) } }
    func word(_ n: String, from: Int = 0) -> Int { script.norms[from...].firstIndex(of: n)! }
    var s = Prompter(script)
    // A verbatim read moves the place to just after the last word said.
    s = reduce(s, .heard(heard("thanks for making time everyone quick plan")))
    precondition(s.place == word("plan") + 1 && s.spoken[word("making")], "verbatim read: \(s.place)")
    // An ad-lib holds still.
    let held = s.place
    s = reduce(s, .heard(heard("plan oh by the way my camera is a bit dark sorry")))
    precondition(s.place == held, "ad-lib moved the place to \(s.place)")
    // A paraphrase holds still (the model handles it).
    s = reduce(s, .heard(heard("so where we are and then we look at that map thing")))
    precondition(s.place == held, "paraphrase moved the place to \(s.place)")
    // A skipped sentence: reading picks up after it.
    s = reduce(s, .heard(heard("this is the data map the core idea is simple")))
    precondition(s.place == word("simple") + 1, "skipped sentence not followed: \(s.place)")
    // Speaking a later passage folds it once you come back; reading then glides straight past it.
    var t = reduce(s, .heard(heard("every sponsor gets a report of exactly what they got with real numbers and booth leads")))
    precondition(t.place == word("leads") + 1, "far forward move missing: \(t.place)")
    t = reduce(t, .heard(heard("every person is one record someone pitches a talk and co-speakers")))
    precondition(t.place == word("cospeakers") + 1 && t.covered == [later], "far move back or fold wrong: \(t.place) \(t.covered)")
    t = reduce(t, .click(word: script.passages[later].words.lowerBound - 4))
    precondition(t.covered == [later], "a click before a folded passage unfolded it")
    t = reduce(t, .heard(heard("number 15 goes right here")))
    precondition(t.place == script.words.count, "folded passage not skipped: \(t.place)")
    precondition(reduce(t, .model(covered: [], at: laterID)).place == t.place, "the model's `at` reopened a folded passage")
    var said = Prompter(script)
    for w in 3..<6 { said.spoken[w] = true }
    said.place = 3
    precondition(reduce(said, .heard([])).place == 6, "words already said out of order not glided past")
    // A far move needs 6 content words in order; jump-around off refuses it.
    precondition(reduce(s, .heard(heard("every sponsor gets a report"))).place == s.place, "far jump on too few words")
    var linear = reduce(s, .jump(false))
    linear = reduce(linear, .heard(heard("every sponsor gets a report of exactly what they got with real numbers and booth leads")))
    precondition(linear.place == s.place && linear.covered.isEmpty, "linear mode made a far move")
    // The model: a paraphrased near passage moves you past it; a far one folds; `at` jumps only near unless jump-around.
    var m = reduce(Prompter(script), .model(covered: ["p1"], at: nil))
    precondition(m.place == script.passages[1].words.lowerBound, "near paraphrase not passed: \(m.place)")
    m = reduce(m, .model(covered: [laterID], at: nil))
    precondition(m.covered == [later] && m.place == script.passages[1].words.lowerBound, "far paraphrase not folded")
    precondition(reduce(linear, .model(covered: [laterID], at: "p1")).covered.isEmpty && reduce(linear, .model(covered: [], at: "p1")).place == linear.place,
                 "linear mode took a far model answer")
    precondition(reduce(m, .model(covered: [], at: "p2")).place == m.place && reduce(m, .model(covered: [], at: "p3")).place == script.passages[2].words.lowerBound,
                 "model `at` wrong")
    // Unfolding, clicking back and restart.
    m = reduce(m, .unfold(later))
    precondition(!m.folded(later) && reduce(m, .click(word: 2)).place == 2 && reduce(t, .restart).place == 0 && reduce(t, .restart).covered.isEmpty, "click, unfold or restart wrong")
    let request = placeRequest(t, said: ["Lia the sponsor report"]).joined(separator: "\n")
    precondition(request.contains("\(laterID) [Later]: Lia, this one's for you.") && request.contains("FOLDED: \(laterID)") && request.contains("- Lia the sponsor report"),
                 "model request wrong:\n\(request)")
    precondition(withinOneEdit("sessionboard", "sessionboards") && withinOneEdit("rehersal", "rehearsal") && !withinOneEdit("sponsor", "sponsors2"), "edit distance wrong")
    print("teleprompter selftest ok")
}
