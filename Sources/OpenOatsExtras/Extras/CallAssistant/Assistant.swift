import Foundation
import Security

// The Call Assistant's data and its one model turn. Tailing and transcription are in Live.swift, the panel in Panel.swift.

let cardModel = ProcessInfo.processInfo.environment["OPENOATS_EXTRAS_MODEL"] ?? "claude-sonnet-5-5"
let transcriptWindow = 15.0 * 60  // seconds of transcript sent each turn; older topics live on in "covered so far"
let maxLineChars = 400             // longer lines are split at sentence ends before sending
let topSlots = 3                   // cards on screen; the rest fold into "+N more"

enum Speaker: String { case you = "You", them = "Them" }

struct Line {
    var speaker: Speaker
    var start: Double  // seconds into the recording
    var text: String
}

enum CardKind: String, Codable { case askNext = "ask-next", needsReply = "needs-reply", probe, fromBrief = "from-brief", headsUp = "heads-up" }

enum CardState: Equatable { case live, pinned(slot: Int), handled, dismissed }

struct Card: Equatable {
    var id: String
    var kind: CardKind
    var who: String   // the person on Them's side it's about, "" when unclear
    var text: String
    var urgency: Int  // 1 low … 3 act now
    var state: CardState
}

/// The pasted brief, read once. Every section is optional: a brief without them is all background.
struct Brief {
    struct Segment: Equatable { var minutes: Double; var title: String }
    struct Person: Equatable { var name: String; var note: String }
    let text: String
    let agenda: [Segment]     // "## Agenda" lines like "- 9m Reveal: the walkthrough"
    let people: [Person]      // "## People" lines like "- Dana: ops lead, final say"
    let checklist: [String]   // "- [ ]" lines anywhere
    let vocabulary: [String]  // names and unusual terms, hints for speech recognition
    var planned: Double { agenda.reduce(0) { $0 + $1.minutes } * 60 }  // seconds

    init(_ text: String) {
        self.text = text
        var section = "", agenda: [Segment] = [], people: [Person] = [], checklist: [String] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                section = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces).lowercased()
            } else if line.hasPrefix("- [ ]") {
                checklist.append(clean(String(line.dropFirst(5))))
            } else if section.hasPrefix("agenda"), let m = line.wholeMatch(of: #/- (\d+(?:\.\d+)?) ?m(?:in)? (.+)/#) {
                agenda.append(Segment(minutes: Double(m.1)!, title: clean(String(m.2))))
            } else if section.hasPrefix("people"), line.hasPrefix("- "), case let parts = line.dropFirst(2).split(separator: ":", maxSplits: 1), parts.count == 2 {
                people.append(Person(name: parts[0].trimmingCharacters(in: .whitespaces), note: parts[1].trimmingCharacters(in: .whitespaces)))
            }
        }
        (self.agenda, self.people, self.checklist) = (agenda, people, checklist)
        vocabulary = terms(text, names: people.map(\.name))
    }
}

private let commonCapitals: Set<String> = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Sept", "Oct", "Nov", "Dec",
    "January", "February", "March", "April", "June", "July", "August", "September", "October", "November", "December",
    "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

/// The names, then words a speech model is likely to miss: capitalised mid-sentence (QuickBooks), all capitals (NWB),
/// or letters then digits (NW12, not 12:50pm). In order of first use, at most 100.
func terms(_ text: String, names: [String]) -> [String] {
    var out = names, seen = Set(names.map { $0.lowercased() })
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

/// One line of the call's checklist: the brief's "- [ ]" items, then what's agreed or asked for on the call.
struct Item: Equatable {
    enum Status: String, Codable, Comparable, CaseIterable {
        case open, raised, done  // raised: brought up, but with no owner or date yet
        static func < (a: Status, b: Status) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }
    }
    var id: String
    var text: String
    var status: Status
    var outcome: String       // a short owner and date or result ("Priya · Fri", "agreed"), "" for none
    var byUser = false        // set by a click; the model leaves the item alone from then on
}

/// Everything on the panel that the model and the user change, in one value that only `reduce` changes.
struct Board: Equatable {
    var cards: [Card] = []
    var items: [Item] = []
    var segment: Int?         // the agenda segment (0 based) the model last said the call is in

    init(_ brief: Brief) {
        items = brief.checklist.enumerated().map { Item(id: "c\($0.offset + 1)", text: $0.element, status: .open, outcome: "") }
    }
}

/// What the model returns each turn: new or changed cards and items, ids it saw handled, and the agenda segment.
/// Ids it leaves out are unchanged.
struct Reply: Decodable {
    struct CardUpdate: Decodable { var id: String; var kind: CardKind; var who: String; var text: String; var urgency: Int }
    struct ItemUpdate: Decodable { var id: String; var text: String; var status: Item.Status; var outcome: String }
    var cards: [CardUpdate]
    var handled: [String]
    var items: [ItemUpdate]
    var segment: Int          // 1 = the first agenda segment, 0 = no agenda
}

enum BoardEvent {
    case reply(Reply)
    case pin(String, slot: Int)
    case dismiss(String)
    case toggle(String)       // a click on a checklist row: done <-> open, and the user owns it from then on
}

/// Every board change goes through here. Pinned, handled and dismissed cards, and items the user clicked, ignore the model.
func reduce(_ board: Board, _ event: BoardEvent) -> Board {
    var out = board
    switch event {
    case .reply(let reply):
        for id in reply.handled {
            if let i = out.cards.firstIndex(where: { $0.id == id }), out.cards[i].state == .live { out.cards[i].state = .handled }
        }
        var touched: [String] = []
        for update in reply.cards {
            let text = clean(update.text), who = clean(update.who), urgency = min(3, max(1, update.urgency))
            guard !text.isEmpty else { continue }  // the model now and then sends a blank card
            if let i = out.cards.firstIndex(where: { $0.id == update.id }) {
                guard out.cards[i].state == .live else { continue }
                (out.cards[i].text, out.cards[i].who, out.cards[i].urgency) = (text, who, urgency)
            } else {
                out.cards.append(Card(id: update.id, kind: update.kind, who: who, text: text, urgency: urgency, state: .live))
            }
            touched.append(update.id)
        }
        // The model lists cards most urgent first; keep that order among equals, the rest after.
        let rank = Dictionary(touched.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        out.cards = out.cards.enumerated().sorted { (rank[$0.element.id] ?? touched.count + $0.offset) < (rank[$1.element.id] ?? touched.count + $1.offset) }.map(\.element)
        for update in reply.items {
            if let i = out.items.firstIndex(where: { $0.id == update.id }) {
                guard !out.items[i].byUser else { continue }
                out.items[i].status = max(out.items[i].status, update.status)  // the model never reopens an item
                if !update.outcome.isEmpty { out.items[i].outcome = clean(update.outcome) }
            } else if !clean(update.text).isEmpty {
                out.items.append(Item(id: update.id, text: clean(update.text), status: update.status, outcome: clean(update.outcome)))
            }
        }
        if reply.segment > 0 { out.segment = reply.segment - 1 }
    case .pin(let id, let slot):
        // A placed card stays until dismissed, so a slot another pinned card holds refuses the drop.
        guard let i = out.cards.firstIndex(where: { $0.id == id }), out.cards[i].state == .live || out.cards[i].state.isPinned,
              !out.cards.contains(where: { $0.state == .pinned(slot: slot) && $0.id != id }) else { break }
        out.cards[i].state = .pinned(slot: slot)
    case .dismiss(let id):
        if let i = out.cards.firstIndex(where: { $0.id == id }) { out.cards[i].state = .dismissed }
    case .toggle(let id):
        if let i = out.items.firstIndex(where: { $0.id == id }) {
            out.items[i].status = out.items[i].status == .done ? .open : .done
            out.items[i].byUser = true
        }
    }
    return out
}

extension CardState {
    var isPinned: Bool { if case .pinned = self { return true } else { return false } }
}

/// The top slots (pinned cards where they were put, live cards by urgency around them) and the rest.
func onScreen(_ cards: [Card]) -> (top: [Card], more: [Card]) {
    var live = cards.enumerated().filter { $0.element.state == .live }
        .sorted { ($0.element.urgency, -$0.offset) > ($1.element.urgency, -$1.offset) }.map(\.element)
    var top: [Card] = []
    for slot in 0..<topSlots {
        if let pinned = cards.first(where: { $0.state == .pinned(slot: slot) }) {
            top.append(pinned)
        } else if !live.isEmpty {
            top.append(live.removeFirst())
        }
    }
    return (top, live)
}

/// Where the call stands against the agenda: the segment it's in and how it's doing for time.
struct Pace: Equatable {
    var segment: Int
    var end: Double           // when the segment was planned to end, seconds into the call
    var elapsed: Double
    var planned: Double
    var over: Double { max(0, elapsed - end) }
    var behind: Bool { over >= max(30, 0.05 * planned) }  // over by a minute on a 20-minute call; a few seconds is normal
    var left: Double { planned - elapsed }
    var closing: Bool { left <= 0.2 * planned }           // the last fifth: chase owners and dates
    var late: Bool { left <= min(180, 0.15 * planned) }   // the last 3 minutes, less on a short call
}

/// The segment the model last named (`said`), or until it names one, the segment the clock is in.
func pace(_ brief: Brief, elapsed: Double, said: Int?) -> Pace? {
    guard !brief.agenda.isEmpty else { return nil }
    let ends = brief.agenda.reduce(into: [Double]()) { $0.append(($0.last ?? 0) + $1.minutes * 60) }
    let segment = said.map { min(max($0, 0), ends.count - 1) } ?? ends.firstIndex { elapsed < $0 } ?? ends.count - 1
    return Pace(segment: segment, end: ends[segment], elapsed: elapsed, planned: brief.planned)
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

// MARK: - The model turn

let cardPrompt = """
You are a live call assistant. The user ("You") is on a call right now and glances at a small panel to steer it. \
"Them" is everyone on the far side, on one track: one person or several (the brief's People section names them). \
The transcript is raw on-device speech-to-text: expect errors, fillers and mangled names.

You get: the user's BRIEF (written before the call), the TRANSCRIPT window (newest last), COVERED SO FAR (cards handled or \
dismissed earlier, maybe before the transcript starts), CALL TIME, the CHECKLIST and the CURRENT CARDS on the panel.

Card kinds:
- "ask-next": the single best next question for You to ask now, given the brief's goal and where the talk is. Phrase it as the actual question You would say.
- "needs-reply": Them asked or raised something You haven't answered yet. Name it concretely.
- "probe": something in what Them said worth digging into or building on: a vague answer, hesitation, skepticism, \
enthusiasm, a buying signal, or a contradiction with something said earlier. Say exactly what to dig into.
- "from-brief": Them raised something the brief prepared for; the text is the user's prepared line, adapted.
- "heads-up": a warning about You or the clock, not Them. Only these three, one card per issue:
  1. Pace: only while CALL TIME says "running over". Say how far over and what to cut or move to. Never a countdown or time-left reminder.
  2. A slip: You just said something the brief warns against (its goal or "Watch for"). Quote the slip and give the better words, \
e.g. "You said finished. Say: built, not proven yet."
  3. CALL TIME says closing: name the checklist items still open or raised with no owner or date.
  Never anything else: not checklist reminders (the checklist shows those), not transcription errors, not general advice.
  Mark a heads-up handled once its issue is over (back on time, slip corrected, items settled). Never add one again after that.

Card fields:
- who: the person on Them's side the card is about, as named in the brief, only when the transcript makes it clear \
(their name is used, You address them, or the topic is plainly theirs in the brief). Otherwise "": a wrong name is worse than none. \
Always "" for heads-up.
- text: one plain line of at most 12 words (count them), written for a glance. No arrows, dashes or symbols.
- urgency: 1 (low) to 3 (act now). At most two cards at 3; lower the others as the talk moves on.
- New ids: short slugs (e.g. "ask-rollout-date").

The CHECKLIST holds the brief's "- [ ]" items and anything agreed or asked for on the call. Return in "items" only the ones that change:
- status: "open" (not yet), "raised" (brought up or agreed, but with no owner or no date yet), "done" (covered, or agreed with an owner and a date where one matters).
- outcome: at most 3 words. Owner and date for an ask ("Priya · Fri", "Dana · Dec 18"), else the result ("agreed", "covered", "logged"). \
"" while there is none: never "asked" or "raised".
- Add an item (new id like "i-report-export") only for something someone will do after the call: a commitment You make \
("You: demo video to Omar", outcome "You · Thu") or a request from Them for something to build or send ("Dana asks: delivery report export", outcome "logged"). \
Start the text with who owes or asks it. Never for questions (those are needs-reply cards), concerns, opinions or things they'd like to see.
- Never reopen a done item. Items marked "set by You" are final: never return them.

"segment": which agenda segment the talk is in now (1 = the first), judged from what is being discussed, not the clock. \
The call moves to the next segment only when You move it on (You stop the demo and say where things stand, You make the first ask). \
Questions or remarks from Them about later topics, or You answering them, don't move it. 0 when the brief has no agenda.

Rules:
- Return only changes. "cards": new cards and current cards whose text, who or urgency should change (same id), most urgent first. \
Leave out cards that stay as they are. "handled": ids of current cards the transcript shows were done, answered or covered. Ids only.
- Every card must be specific to THIS conversation: cite names, systems, numbers, dates or phrases from the transcript or brief. \
Never generic coaching ("build rapport", "ask open questions", "summarise").
- Never raise again anything in COVERED SO FAR. Checklist items live in the CHECKLIST, never as cards.
- Pinned cards belong to the user: never return them.
- Add new cards only when they help right now. At most 6 live cards in total. Prefer fewer, sharper cards.
- Never add a card that repeats a current card: change that card instead, or mark it handled.
- Focus on the last few minutes of transcript; older parts are context.
"""

let replySchema: [String: Any] = {
    func object(_ properties: [String: Any]) -> [String: Any] {
        ["type": "object", "additionalProperties": false, "required": Array(properties.keys).sorted(), "properties": properties]
    }
    return object([
        "cards": ["type": "array", "items": object([
            "id": ["type": "string"],
            "kind": ["type": "string", "enum": ["ask-next", "needs-reply", "probe", "from-brief", "heads-up"]],
            "who": ["type": "string"],
            "text": ["type": "string"],
            "urgency": ["type": "integer", "enum": [1, 2, 3]],
        ])],
        "handled": ["type": "array", "items": ["type": "string"]],
        "items": ["type": "array", "items": object([
            "id": ["type": "string"],
            "text": ["type": "string"],
            "status": ["type": "string", "enum": ["open", "raised", "done"]],
            "outcome": ["type": "string"],
        ])],
        "segment": ["type": "integer"],
    ])
}()

/// "CALL TIME: 07:40 elapsed of 20:00 planned (12:20 left). Segment 2 of 5 (Reveal), planned to end at 11:00."
func callTime(_ brief: Brief, elapsed: Double, said: Int?) -> String {
    guard let p = pace(brief, elapsed: elapsed, said: said) else { return "CALL TIME: \(clock(elapsed)) elapsed, no agenda." }
    let left = p.left >= 0 ? "\(clock(p.left)) left" : "\(clock(-p.left)) past the planned end"
    return "CALL TIME: \(clock(elapsed)) elapsed of \(clock(p.planned)) planned (\(left)\(p.closing ? ", closing" : "")). "
        + "Segment \(p.segment + 1) of \(brief.agenda.count) (\(brief.agenda[p.segment].title)), planned to end at \(clock(p.end))"
        + (p.behind ? ", running \(clock(p.over)) over." : ".")
}

/// The user message for one turn, in three parts so the first two are cached between turns:
/// the brief, the transcript up to the last whole minute, then the newest lines, what's covered, the clock, checklist and cards.
/// The window starts on a whole minute too, so the first two parts change only once a minute.
func cardRequest(brief: Brief, lines: [Line], board: Board, elapsed: Double) -> [String] {
    let cut = ((lines.last?.start ?? 0) / 60).rounded(.down) * 60
    func text(_ lines: [Line]) -> String {
        lines.flatMap(split).map { "[\(clock($0.start))] \($0.speaker.rawValue): \($0.text)" }.joined(separator: "\n")
    }
    let window = lines.filter { $0.start >= cut - transcriptWindow }
    let covered = board.cards.filter { $0.state == .handled || $0.state == .dismissed }.map { "- \($0.text)" }
    let checklist = board.items.map { item in
        "- \(item.id) \(item.status.rawValue)\(item.outcome.isEmpty ? "" : " (\(item.outcome))")\(item.byUser ? ", set by You" : ""): \(item.text)"
    }
    let current = board.cards.compactMap { c -> [String: Any]? in
        guard c.state == .live || c.state.isPinned else { return nil }
        return ["id": c.id, "kind": c.kind.rawValue, "who": c.who, "text": c.text, "urgency": c.urgency, "state": c.state.isPinned ? "pinned" : "live"]
    }
    let json = String(data: try! JSONSerialization.data(withJSONObject: ["cards": current], options: [.sortedKeys]), encoding: .utf8)!
    return [
        "BRIEF:\n\(brief.text)\n\nTRANSCRIPT:",
        text(window.filter { $0.start < cut }),
        """
        \(text(window.filter { $0.start >= cut }))

        COVERED SO FAR:
        \(covered.isEmpty ? "(nothing yet)" : covered.joined(separator: "\n"))

        \(callTime(brief, elapsed: elapsed, said: board.segment))

        CHECKLIST:
        \(checklist.isEmpty ? "(empty)" : checklist.joined(separator: "\n"))

        CURRENT CARDS:
        \(json)
        """,
    ]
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

/// One card turn: `streamClaude` with the card prompt, the reply held to `replySchema`.
func askClaude(_ parts: [String], key: String, model: String = cardModel) async throws -> (reply: Reply, firstToken: Double, usage: Usage) {
    let answer = try await streamClaude(system: cardPrompt, schema: replySchema, parts: parts, key: key, model: model)
    guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(answer.text.utf8)) else { throw ModelError("Claude sent a reply that does not parse") }
    return (reply, answer.firstToken, answer.usage)
}

/// One streamed Messages API call with thinking off and the reply held to `schema`; returns the JSON text.
/// Every part but the last is cached (with the system prompt before it), so a turn pays full price only for what's new.
func streamClaude(system: String, schema: [String: Any], parts: [String], key: String, model: String, maxTokens: Int = 2000) async throws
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
        "output_config": ["format": ["type": "json_schema", "schema": schema]],
        "messages": [["role": "user", "content": content]],
    ]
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
    func card(_ id: String, _ urgency: Int, kind: CardKind = .askNext) -> Reply.CardUpdate { .init(id: id, kind: kind, who: "", text: "Ask about \(id)", urgency: urgency) }
    func reply(_ cards: [Reply.CardUpdate] = [], handled: [String] = [], items: [Reply.ItemUpdate] = [], segment: Int = 0) -> BoardEvent {
        .reply(Reply(cards: cards, handled: handled, items: items, segment: segment))
    }

    // The brief: agenda, people, checklist anywhere, and words to help speech recognition.
    let brief = Brief("""
    # Call: sync with NWB, Tue Dec 8 at 12:50pm
    Reveal that the POS flow runs on NW12 data in Crumbly. Don't say done.
    ## Agenda
    - 2m Frame: their problem
    - 9m Reveal: walkthrough
    - 1.5m Asks
    ## People
    - Dana: ops lead, final say on Ovenly.
    - kip: founder
    ## Checklist
    - [ ] Credit the method
      - [ ] Ask: hosting this week
    - [x] done already
    Then Omar's QAPR desk replaces the sheets. In March we review MK3 with HubSpot.
    """)
    precondition(brief.agenda == [.init(minutes: 2, title: "Frame: their problem"), .init(minutes: 9, title: "Reveal: walkthrough"), .init(minutes: 1.5, title: "Asks")]
                 && brief.planned == 750, "agenda not read: \(brief.agenda)")
    precondition(brief.people == [.init(name: "Dana", note: "ops lead, final say on Ovenly."), .init(name: "kip", note: "founder")], "people not read: \(brief.people)")
    precondition(brief.checklist == ["Credit the method", "Ask: hosting this week"], "checklist not read: \(brief.checklist)")
    let words = Set(brief.vocabulary)
    precondition(brief.vocabulary.prefix(2) == ["Dana", "kip"] && words.isSuperset(of: ["NWB", "POS", "NW12", "Crumbly", "Ovenly", "QAPR", "MK3", "HubSpot", "Omar"])
                 && words.isDisjoint(with: ["Reveal", "Frame", "Call", "Dec", "Tue", "March", "Don't", "In", "2m", "Ask", "50pm"]), "vocabulary wrong: \(brief.vocabulary)")
    precondition(Brief("Just background.").agenda.isEmpty && Brief(String(repeating: "Some Name\(1) ", count: 300)).vocabulary.count <= 100, "plain brief or vocabulary cap wrong")

    // Cards: urgency order, pinning, handled and dismissed.
    var board = reduce(Board(brief), reply([card("a", 2), card("b", 3), card("c", 1), card("d", 1)]))
    precondition(onScreen(board.cards).top.map(\.id) == ["b", "a", "c"] && onScreen(board.cards).more.map(\.id) == ["d"], "not ordered by urgency")
    // Pin the overflow card into slot 0; a later reply can neither move, edit nor clear it.
    board = reduce(board, .pin("d", slot: 0))
    board = reduce(board, reply([Reply.CardUpdate(id: "d", kind: .probe, who: "Dana", text: "changed", urgency: 1), card("e", 3)], handled: ["d", "a"]))
    let pinned = board.cards.first { $0.id == "d" }!
    precondition(pinned.state == .pinned(slot: 0) && pinned.text == "Ask about d", "model changed a pinned card")
    precondition(onScreen(board.cards).top.map(\.id) == ["d", "e", "b"], "pinned card moved: \(onScreen(board.cards).top.map(\.id))")
    // Handled ids clear, omitted ids stay as they were, and a handled card never comes back.
    precondition(board.cards.first { $0.id == "a" }?.state == .handled && board.cards.first { $0.id == "b" }?.urgency == 3, "handled/omitted wrong")
    board = reduce(board, reply([card("a", 3)]))
    precondition(board.cards.first { $0.id == "a" }?.state == .handled, "handled card came back")
    // A drop on another pinned card is refused, so a placed card stays until dismissed; a click dismisses.
    let before = board
    board = reduce(board, .pin("b", slot: 0))
    precondition(board == before, "a drop on a pinned card moved a card")
    board = reduce(board, .dismiss("e"))
    precondition(!onScreen(board.cards).top.contains { $0.id == "e" }, "dismissed card still shown")
    board = reduce(board, reply([Reply.CardUpdate(id: "f", kind: .needsReply, who: "Dana", text: "When can — shops log in?", urgency: 3)]))
    precondition(reduce(board, reply([Reply.CardUpdate(id: "x", kind: .headsUp, who: "", text: " ", urgency: 3), Reply.CardUpdate(id: "f", kind: .needsReply, who: "", text: "", urgency: 1)]))
                     .cards.filter { $0.id == "x" || $0.text.isEmpty }.isEmpty, "blank card kept")
    precondition(board.cards.first { $0.id == "f" } == Card(id: "f", kind: .needsReply, who: "Dana", text: "When can, shops log in?", urgency: 3, state: .live), "who not kept")

    // The checklist: the model moves items forward and adds new ones; a click wins and done never reverts.
    precondition(board.items.map(\.id) == ["c1", "c2"] && board.items.allSatisfy { $0.status == .open }, "checklist items not from the brief")
    board = reduce(board, reply(items: [.init(id: "c2", text: "", status: .raised, outcome: ""),
                                        .init(id: "i-walkthrough", text: "You: send Omar a walkthrough", status: .done, outcome: "You · Fri")]))
    precondition(board.items[1].status == .raised && board.items[1].text == "Ask: hosting this week"
                 && board.items[2] == Item(id: "i-walkthrough", text: "You: send Omar a walkthrough", status: .done, outcome: "You · Fri"), "item update or new item wrong")
    board = reduce(board, reply(items: [.init(id: "c2", text: "", status: .done, outcome: "Priya · Fri"), .init(id: "i-walkthrough", text: "", status: .open, outcome: "")]))
    precondition(board.items[1].status == .done && board.items[1].outcome == "Priya · Fri" && board.items[2].status == .done && board.items[2].outcome == "You · Fri",
                 "done reverted by the model, or outcome lost")
    board = reduce(board, .toggle("c2"))
    board = reduce(board, reply(items: [.init(id: "c2", text: "", status: .done, outcome: "Dana")]))
    precondition(board.items[1].status == .open && board.items[1].byUser && board.items[1].outcome == "Priya · Fri", "model overrode a clicked item")
    board = reduce(board, .toggle("c1"))
    precondition(board.items[0].status == .done && board.items[0].byUser, "a click did not tick an item")

    // The agenda clock: by the clock until the model names a segment, then over time against that segment's end.
    precondition(pace(brief, elapsed: 60, said: nil) == Pace(segment: 0, end: 120, elapsed: 60, planned: 750), "time-based segment wrong")
    precondition(pace(brief, elapsed: 700, said: nil)?.segment == 2 && pace(brief, elapsed: 900, said: nil)?.segment == 2, "time-based segment at the end wrong")
    let over = pace(brief, elapsed: 13 * 60, said: 1)!
    precondition(over.over == 120 && over.behind && over.left == -30 && over.closing && over.late, "over time wrong: \(over)")
    precondition(pace(brief, elapsed: 11 * 60 + 20, said: 1).map { $0.over == 20 && !$0.behind } == true, "a few seconds over counted as behind")
    precondition(!pace(brief, elapsed: 300, said: 1)!.late && pace(brief, elapsed: 300, said: 1)!.over == 0 && pace(brief, elapsed: 650, said: 9)!.segment == 2, "pace wrong")
    precondition(pace(Brief("no agenda"), elapsed: 60, said: nil) == nil, "pace without an agenda")
    board = reduce(board, reply(segment: 2))
    precondition(board.segment == 1 && reduce(board, reply(segment: 0)).segment == 1, "segment not kept between turns")

    let request = cardRequest(brief: Brief("B"), lines: [Line(speaker: .them, start: 0, text: "Old topic."),
                                                         Line(speaker: .them, start: 1000, text: String(repeating: "We need this. ", count: 60) + "Can you start Monday?")],
                              board: board, elapsed: 1010)
        .joined(separator: "\n")
    let sent = request.split(separator: "\n").filter { $0.hasPrefix("[16:40] Them: ") }
    precondition(!request.contains("Old topic") && request.contains("- Ask about a") && sent.count == 3 && sent.allSatisfy { $0.count <= maxLineChars + 14 }
                 && sent.last!.hasSuffix("Can you start Monday?") && request.contains("CALL TIME: 16:50 elapsed, no agenda.")
                 && request.contains("- c2 open (Priya · Fri), set by You: Ask: hosting this week") && request.contains("\"who\":\"Dana\""),
                 "window, covered list, line split, clock or checklist wrong:\n\(request)")
    precondition(callTime(brief, elapsed: 13 * 60, said: 1) == "CALL TIME: 13:00 elapsed of 12:30 planned (00:30 past the planned end, closing). Segment 2 of 3 (Reveal: walkthrough), planned to end at 11:00, running 02:00 over.",
                 "call time line wrong: \(callTime(brief, elapsed: 13 * 60, said: 1))")
    // The cached parts stay byte-identical while new lines arrive within the same minute, while the clock and checklist move.
    let talk = (0..<40).map { Line(speaker: $0 % 2 == 0 ? .you : .them, start: Double($0 * 20), text: "Point \($0).") }
    let earlier = cardRequest(brief: brief, lines: Array(talk[..<34]), board: Board(brief), elapsed: 665)
    let later = cardRequest(brief: brief, lines: Array(talk[..<36]), board: board, elapsed: 705)
    precondition(earlier[0] == later[0] && earlier[1] == later[1] && earlier[1].hasSuffix("Point 32.") && later[2].hasPrefix("[11:00] Them: Point 33.\n[11:20] You: Point 34."),
                 "cached parts changed within a minute:\n\(earlier)\n\(later)")
    precondition(clean("Ask Sam — re ↔ *pricing*.</br>") == "Ask Sam, re pricing.", "symbols not stripped: \(clean("Ask Sam — re ↔ *pricing*.</br>"))")
    precondition((1...6).map { backoff(failures: $0, retryAfter: nil) } == [2, 4, 8, 16, 30, 30]
                 && backoff(failures: 1, retryAfter: 10) == 10 && backoff(failures: 3, retryAfter: 1) == 8, "backoff schedule wrong")
    print("assistant selftest ok")
}
