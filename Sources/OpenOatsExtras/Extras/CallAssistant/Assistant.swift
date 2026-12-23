import Foundation
import Security

// The Call Assistant's brief and its one model turn. Tailing and transcription are in Live.swift, the panel in Panel.swift.

let answerModel = ProcessInfo.processInfo.environment["OPENOATS_EXTRAS_MODEL"] ?? "claude-sonnet-5-5"
let transcriptWindow = 15.0 * 60  // seconds of transcript sent each turn
let maxLineChars = 400             // longer lines are split at sentence ends before sending

enum Speaker: String { case you = "You", them = "Them" }

struct Line {
    var speaker: Speaker
    var start: Double  // seconds into the recording
    var text: String
}

/// What to say to one question: the words to open with, then a few points.
struct Answer: Equatable {
    var question: String
    var say: String
    var points: [String] = []
}

/// The pasted brief, read once. Under "## Answers", each "### question" holds a prepared answer: its first line is what to
/// say, the lines after it are the points. Everything else is background.
struct Brief {
    let text: String
    let background: String
    let answers: [Answer]
    let vocabulary: [String]  // names and unusual terms, hints for speech recognition

    init(_ text: String) {
        self.text = text
        var background: [String] = [], answers: [Answer] = [], section: Int?  // the depth of the "Answers" heading we're under
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let depth = line.prefix { $0 == "#" }.count
            let title = line.dropFirst(depth).trimmingCharacters(in: .whitespaces)
            if depth > 0, depth <= section ?? .max {
                section = title.lowercased() == "answers" ? depth : nil
                if section != nil { continue }
            }
            if section == nil {
                background.append(raw)
            } else if depth > 0 {
                answers.append(Answer(question: title, say: ""))
            } else if !line.isEmpty, !answers.isEmpty {
                let words = line.hasPrefix("- ") ? String(line.dropFirst(2)) : line
                if answers[answers.count - 1].say.isEmpty { answers[answers.count - 1].say = words } else { answers[answers.count - 1].points.append(words) }
            }
        }
        self.background = background.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        self.answers = answers.filter { !$0.say.isEmpty }
        vocabulary = terms(text)
    }
}

private let commonCapitals: Set<String> = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Sept", "Oct", "Nov", "Dec",
    "January", "February", "March", "April", "June", "July", "August", "September", "October", "November", "December",
    "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

/// Words a speech model is likely to miss: capitalised mid-sentence (QuickBooks), all capitals (NWB),
/// or letters then digits (NW12, not 12:50pm). In order of first use, at most 100.
func terms(_ text: String) -> [String] {
    var out: [String] = [], seen = Set<String>()
    for raw in text.split(separator: "\n") {
        let line = raw.replacing(#/^\s*(#+|- (\[.\] )?(\d+(\.\d+)? ?m )?)/#, with: "")
        var sentenceStart = true
        for token in line.matches(of: #/[\p{L}\p{N}'’]+|[.!?:;"“”(]/#).map({ String($0.output) }) {
            guard token.first!.isLetter || token.first!.isNumber else { sentenceStart = true; continue }
            defer { sentenceStart = false }
            let word = token.replacing(#/['’]s$/#, with: "")
            let letters = word.filter(\.isLetter).count, digits = word.filter(\.isNumber).count
            let term = !word.contains { "'’".contains($0) }
                && (letters >= 2 && digits > 0 && word.first!.isLetter
                    || digits == 0 && letters >= 2 && word.allSatisfy(\.isUppercase)
                    || !sentenceStart && word.count >= 3 && word.first!.isUppercase && !commonCapitals.contains(word))
            if term, seen.insert(word.lowercased()).inserted { out.append(word) }
        }
    }
    return Array(out.prefix(100))
}

/// Model text for a glance: no arrows, dashes, markdown or stray tags like `</br>`.
func clean(_ s: String) -> String {
    var t = s.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
        .replacingOccurrences(of: " — ", with: ", ").replacingOccurrences(of: " – ", with: ", ")
    t.unicodeScalars.removeAll { "↔→←⇒—–•*#`_~".unicodeScalars.contains($0) }
    return t.split(separator: " ").joined(separator: " ")
}

func clock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
}

/// Splits a long line at sentence ends so questions inside it are not lost.
func split(_ line: Line) -> [Line] {
    guard line.text.count > maxLineChars else { return [line] }
    var parts: [String] = [], current = ""
    line.text.enumerateSubstrings(in: line.text.startIndex..., options: .bySentences) { sentence, _, _, _ in
        guard let sentence else { return }
        if current.count + sentence.count > maxLineChars, !current.isEmpty { parts.append(current); current = "" }
        current += sentence
    }
    if !current.isEmpty { parts.append(current) }
    return parts.map { Line(speaker: line.speaker, start: line.start, text: $0.trimmingCharacters(in: .whitespaces)) }
}

/// Lowercase words without punctuation, to tell whether speech recognition changed anything that matters.
func plainWords(_ s: String) -> [String] {
    s.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
}

// MARK: - The model turn

let answerPrompt = """
You help the user ("You") on a live call. When "Them" (the far side) asks something, You glance at a small panel that shows \
one answer, and say it. The transcript is raw speech-to-text: expect errors, missing punctuation and mangled names, and the \
last line may stop mid-sentence.

You get a BRIEF, numbered PREPARED ANSWERS, the TRANSCRIPT (newest last) and what is ON SCREEN now. Look only at what Them \
said last. Reply with exactly one of these and nothing else:

1. A single "-" to leave the panel as it is. This is the usual reply. Use it for everything that is not a question or a \
complaint put to You: small talk, even as a question ("how are you?", "can you hear me?", the weather), "okay", "right", \
news, facts about themselves, their plans or doubts, how they work today, what they will do next, agreeing, thinking aloud, \
or a sentence that has not reached its question. A problem they describe is not a complaint unless You caused it. \
Also use it when what is ON SCREEN already answers them, or You already answered. Questions You asked are never theirs. \
When unsure, use "-": a needless change is distracting.

2. "A" and the number, such as A3, when a prepared answer fits what they asked, however they worded it. Prefer this to 3.

3. Only when they asked You a question or made a request, or complained about something You did, and no prepared answer fits:
Q: their question in at most 8 words
the sentence to open with, at most 15 words
- a short point, at most 10 words
(no more than 2 points, and none if the opening sentence is enough)

Rules for 3:
- Every line, points included, is words You say aloud to them: first person, plain, warm, direct. Never an instruction to \
You, such as "Ask about..." or "Mention that...". No labels, no symbols.
- Use only facts in the BRIEF, the PREPARED ANSWERS or what You said in the TRANSCRIPT. Never invent a date, amount, name, \
reason, feeling or promise. If the answer is not there, say so plainly and offer to check and come back to them, such as \
"I'm not sure about that. Let me check and get back to you." Never mention notes, a brief or guessing.
- When they complain, or say You did, said or promised something, and neither the BRIEF nor You's own words confirm it: be \
sorry they are dealing with it, and say you will look into it and come back to them. Do not admit it, dispute it, explain it, \
or say when it will be fixed.
- Never deny, dodge or play down something the BRIEF says is true.
- Do not ask them anything back.
"""

/// The user message for one turn, in three parts so the first two are cached between turns: the brief, the transcript up to
/// the last whole minute, then the newest lines, the words still being heard and what's on screen.
/// The window starts on a whole minute too, so the first two parts change only once a minute.
func answerRequest(brief: Brief, lines: [Line], hearing: String, onScreen: Answer?) -> [String] {
    let cut = ((lines.last?.start ?? 0) / 60).rounded(.down) * 60
    func text(_ lines: [Line]) -> String {
        lines.flatMap(split).map { "[\(clock($0.start))] \($0.speaker.rawValue): \($0.text)" }.joined(separator: "\n")
    }
    let window = lines.filter { $0.start >= cut - transcriptWindow }
    let prepared = brief.answers.enumerated().map { i, a in "A\(i + 1). \(a.question)\n" + ([a.say] + a.points).joined(separator: "\n") }
    return [
        "BRIEF:\n\(brief.background)\n\nPREPARED ANSWERS:\n\(prepared.isEmpty ? "(none)" : prepared.joined(separator: "\n\n"))\n\nTRANSCRIPT:",
        text(window.filter { $0.start < cut }),
        """
        \(text(window.filter { $0.start >= cut }))\(hearing.isEmpty ? "" : "\n[now] Them: \(hearing)")

        ON SCREEN:
        \(onScreen.map { ([$0.question, $0.say] + $0.points).joined(separator: "\n") } ?? "(nothing)")
        """,
    ]
}

/// The answer in a reply, or nil when there is none (yet). A written answer shows while it streams, a prepared one as soon
/// as its number is whole: "A1" may still become "A12" when there are 10 or more, so then it waits until the reply is `done`.
func readAnswer(_ reply: String, done: Bool, prepared: [Answer]) -> Answer? {
    let lines = reply.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    guard let first = lines.first else { return nil }
    if let m = first.wholeMatch(of: #/A(\d+)\.?/#), let n = Int(m.1), prepared.indices.contains(n - 1), done || n * 10 > prepared.count { return prepared[n - 1] }
    guard first.hasPrefix("Q:") else { return nil }
    let said = lines.dropFirst().map { clean($0.hasPrefix("-") ? String($0.dropFirst()) : $0) }.filter { !$0.isEmpty }
    guard let say = said.first else { return nil }
    return Answer(question: clean(String(first.dropFirst(2))), say: say, points: Array(said.dropFirst()))
}

/// Input tokens by how they were billed, and output tokens.
struct Usage { var fresh = 0, written = 0, read = 0, out = 0 }

struct ModelError: LocalizedError {
    var errorDescription: String?
    var retryAfter: Double?  // seconds, from the API's retry-after header
    init(_ message: String, retryAfter: Double? = nil) { errorDescription = message; self.retryAfter = retryAfter }
}

/// Seconds to wait before the next turn after `failures` failed turns in a row: 2, 4, 8, 16, then 30, or longer if the API asks.
func backoff(failures: Int, retryAfter: Double?) -> Double {
    max(retryAfter ?? 0, min(30, 2 * pow(2, Double(failures - 1))))
}

/// One streamed Messages API call with thinking off, the reply held to `schema` if there is one; returns its text.
/// `onText` gets the text so far each time more arrives.
/// Every part but the last is cached (with the system prompt before it), so a turn pays full price only for what's new.
func streamClaude(system: String, schema: [String: Any]? = nil, parts: [String], key: String, model: String, maxTokens: Int = 2000,
                  onText: (@MainActor (String) -> Void)? = nil) async throws
    -> (text: String, firstToken: Double, usage: Usage) {
    let content = parts.enumerated().compactMap { i, text -> [String: Any]? in
        guard !text.isEmpty else { return nil }  // the API rejects empty text blocks
        return i < parts.count - 1 ? ["type": "text", "text": text, "cache_control": ["type": "ephemeral"]] : ["type": "text", "text": text]
    }
    let sonnet = model.hasPrefix("claude-sonnet-5-5")
    var body: [String: Any] = [
        "model": model, "max_tokens": maxTokens, "stream": true, "system": system,
        // Sonnet 5.5 rejects "disabled"; "between_tools" is its thinking-off setting.
        "thinking": ["type": sonnet ? "between_tools" : "disabled"],
        "messages": [["role": "user", "content": content]],
    ]
    if let schema { body["output_config"] = ["format": ["type": "json_schema", "schema": schema]] }
    var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, timeoutInterval: 30)
    request.httpMethod = "POST"
    request.setValue(key, forHTTPHeaderField: "x-api-key")
    request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    if sonnet {  // on a safety decline, retry on the server instead of losing the turn
        body["fallbacks"] = "default"
        request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
    }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let started = Date()
    let (bytes, response) = try await URLSession.shared.bytes(for: request)
    var text = "", firstToken = 0.0, usage = Usage(), stop = ""
    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
        var err = ""
        for try await line in bytes.lines { err += line }
        throw ModelError("Claude API \(http.statusCode): \(err.prefix(300))", retryAfter: http.value(forHTTPHeaderField: "retry-after").flatMap(Double.init))
    }
    for try await line in bytes.lines where line.hasPrefix("data:") {
        guard let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any] else { continue }
        switch event["type"] as? String {
        case "content_block_delta":
            if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta", let piece = delta["text"] as? String {
                if text.isEmpty { firstToken = Date().timeIntervalSince(started) }
                text += piece
                await onText?(text)
            }
        case "message_start":
            let counts = (event["message"] as? [String: Any])?["usage"] as? [String: Any] ?? [:]
            usage.fresh = counts["input_tokens"] as? Int ?? 0
            usage.written = counts["cache_creation_input_tokens"] as? Int ?? 0
            usage.read = counts["cache_read_input_tokens"] as? Int ?? 0
        case "message_delta":
            stop = (event["delta"] as? [String: Any])?["stop_reason"] as? String ?? stop
            usage.out = (event["usage"] as? [String: Any])?["output_tokens"] as? Int ?? usage.out
        case "error":
            throw ModelError("Claude API stream error: \(String(describing: event["error"]).prefix(300))")
        default: break
        }
    }
    guard stop == "end_turn" else { throw ModelError("Claude stopped with \(stop.isEmpty ? "no reply" : stop)") }
    return (text, firstToken, usage)
}

// MARK: - API key (login Keychain, service "OpenOats Extras", account anthropic)

private let keyQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrService as String: "OpenOats Extras", kSecAttrAccount as String: "anthropic"]

// Read once per launch: every Keychain read can raise a password prompt, and each request used to read it.
private let keyLock = NSLock()
nonisolated(unsafe) private var cachedKey: String?

/// ANTHROPIC_API_KEY wins so headless runs from a terminal skip the Keychain prompt an unsigned build gets.
func apiKey() -> String? {
    if let env = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !env.isEmpty { return env }
    keyLock.lock(); defer { keyLock.unlock() }
    if let cachedKey { return cachedKey }
    var query = keyQuery
    query[kSecReturnData as String] = true
    var out: AnyObject?
    guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
    cachedKey = String(data: data, encoding: .utf8)
    return cachedKey
}

/// Whether a key is saved, without reading it (so no Keychain prompt).
func hasAPIKey() -> Bool {
    ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"].map { !$0.isEmpty } ?? false
        || SecItemCopyMatching(keyQuery as CFDictionary, nil) == errSecSuccess
}

func setAPIKey(_ key: String) -> Bool {
    SecItemDelete(keyQuery as CFDictionary)
    var item = keyQuery
    item[kSecValueData as String] = Data(key.utf8)
    let saved = SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    keyLock.lock(); cachedKey = saved ? key : nil; keyLock.unlock()
    return saved
}

// MARK: - Self-check (part of `OpenOatsExtras --selftest`)

func assistantSelfTest() {
    // The brief: prepared answers, background around them, and words to help speech recognition.
    let brief = Brief("""
    # Call: Northwind on Tue Dec 8
    Dana runs ops on NW12 with QuickBooks. In March we review.
    ## Answers
    ### How much is it?
    It's $400 flat.
    - For three months
    - No setup fee

    ### Empty one
    ### Who else uses it?
    - Two other bakeries.
    ## Notes
    Don't oversell.
    """)
    precondition(brief.answers == [Answer(question: "How much is it?", say: "It's $400 flat.", points: ["For three months", "No setup fee"]),
                                   Answer(question: "Who else uses it?", say: "Two other bakeries.")], "answers not read: \(brief.answers)")
    precondition(brief.background.hasPrefix("# Call: Northwind") && brief.background.hasSuffix("## Notes\nDon't oversell.") && !brief.background.contains("$400"),
                 "background wrong: \(brief.background)")
    let words = Set(brief.vocabulary)
    precondition(words.isSuperset(of: ["NW12", "QuickBooks"]) && words.isDisjoint(with: ["Dec", "Tue", "March", "Don't", "In"]), "vocabulary wrong: \(brief.vocabulary)")
    precondition(Brief("Just background.").answers.isEmpty && Brief("Just background.").background == "Just background.", "plain brief wrong")

    // Replies: leave alone, a prepared answer word for word (only once complete), and a written one as it streams.
    func read(_ s: String, done: Bool = true) -> Answer? { readAnswer(s, done: done, prepared: brief.answers) }
    precondition(read("-") == nil && read("") == nil && read("A9") == nil && read("A0") == nil && read("Sure, here it is") == nil, "a reply with no answer showed one")
    precondition(read("A2") == brief.answers[1] && read("A1\n") == brief.answers[0] && read("A1", done: false) == brief.answers[0]
                 && readAnswer("A1", done: false, prepared: Array(repeating: brief.answers[0], count: 10)) == nil, "prepared answer wrong")
    precondition(read("Q: Set up time?", done: false) == nil && read("Q: Set up time?\nAbout", done: false) == Answer(question: "Set up time?", say: "About"), "streaming answer wrong")
    precondition(read("Q: Set up time?\nAbout a week — *usually*.\n- We do it\n-") == Answer(question: "Set up time?", say: "About a week, usually.", points: ["We do it"]), "written answer wrong")
    precondition(plainWords("So, how long?") == plainWords("so how long") && plainWords("how long") != plainWords("how long was"), "plain words wrong")

    // The request: window, long lines split, the words still being heard, and cached parts unchanged within a minute.
    let request = answerRequest(brief: brief, lines: [Line(speaker: .them, start: 0, text: "Old topic."),
                                                      Line(speaker: .them, start: 1000, text: String(repeating: "We need this. ", count: 60) + "Can you start Monday?")],
                                hearing: "and how much", onScreen: brief.answers[1]).joined(separator: "\n")
    let sent = request.split(separator: "\n").filter { $0.hasPrefix("[16:40] Them: ") }
    precondition(!request.contains("Old topic") && sent.count == 3 && sent.allSatisfy { $0.count <= maxLineChars + 14 } && sent.last!.hasSuffix("Can you start Monday?")
                 && request.contains("A1. How much is it?\nIt's $400 flat.") && request.contains("[now] Them: and how much")
                 && request.hasSuffix("ON SCREEN:\nWho else uses it?\nTwo other bakeries."), "request wrong:\n\(request)")
    let talk = (0..<40).map { Line(speaker: $0 % 2 == 0 ? .you : .them, start: Double($0 * 20), text: "Point \($0).") }
    let earlier = answerRequest(brief: brief, lines: Array(talk[..<34]), hearing: "", onScreen: nil)
    let later = answerRequest(brief: brief, lines: Array(talk[..<36]), hearing: "so", onScreen: brief.answers[0])
    precondition(earlier[0] == later[0] && earlier[1] == later[1] && earlier[1].hasSuffix("Point 32."), "cached parts changed within a minute")
    precondition(clean("Ask Sam — re ↔ *pricing*.</br>") == "Ask Sam, re pricing.", "symbols not stripped")
    precondition((1...6).map { backoff(failures: $0, retryAfter: nil) } == [2, 4, 8, 16, 30, 30]
                 && backoff(failures: 1, retryAfter: 10) == 10 && backoff(failures: 3, retryAfter: 1) == 8, "backoff schedule wrong")
    print("assistant selftest ok")
}
