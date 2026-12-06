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

enum CardKind: String, Codable { case askNext = "ask-next", needsReply = "needs-reply", checklist, probe, fromBrief = "from-brief" }

enum CardState: Equatable { case live, pinned(slot: Int), handled, dismissed }

struct Card: Equatable {
    var id: String
    var kind: CardKind
    var text: String
    var urgency: Int  // 1 low … 3 act now
    var state: CardState
}

/// What the model returns each turn: new or changed cards, and ids it saw handled. Ids it leaves out are unchanged.
struct Reply: Decodable {
    struct Item: Decodable { var id: String; var kind: CardKind; var text: String; var urgency: Int }
    var cards: [Item]
    var handled: [String]
}

enum CardEvent {
    case reply(Reply)
    case pin(String, slot: Int)
    case dismiss(String)
}

/// Every card state change goes through here. Pinned, handled and dismissed cards ignore the model.
func reduce(_ cards: [Card], _ event: CardEvent) -> [Card] {
    var out = cards
    switch event {
    case .reply(let reply):
        for id in reply.handled {
            if let i = out.firstIndex(where: { $0.id == id }), out[i].state == .live { out[i].state = .handled }
        }
        var touched: [String] = []
        for item in reply.cards {
            let text = clean(item.text), urgency = min(3, max(1, item.urgency))
            if let i = out.firstIndex(where: { $0.id == item.id }) {
                guard out[i].state == .live else { continue }
                out[i].text = text
                out[i].urgency = urgency
            } else {
                out.append(Card(id: item.id, kind: item.kind, text: text, urgency: urgency, state: .live))
            }
            touched.append(item.id)
        }
        // The model lists cards most urgent first; keep that order among equals, the rest after.
        let rank = Dictionary(touched.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        out = out.enumerated().sorted { (rank[$0.element.id] ?? touched.count + $0.offset) < (rank[$1.element.id] ?? touched.count + $1.offset) }.map(\.element)
    case .pin(let id, let slot):
        // A placed card stays until dismissed, so a slot another pinned card holds refuses the drop.
        guard let i = out.firstIndex(where: { $0.id == id }), out[i].state == .live || out[i].state.isPinned,
              !out.contains(where: { $0.state == .pinned(slot: slot) && $0.id != id }) else { break }
        out[i].state = .pinned(slot: slot)
    case .dismiss(let id):
        if let i = out.firstIndex(where: { $0.id == id }) { out[i].state = .dismissed }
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

/// The brief's "- [ ]" lines, as checklist cards from the start so their state survives the whole call.
func checklistCards(_ brief: String) -> [Card] {
    brief.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { $0.hasPrefix("- [ ]") }
        .enumerated().map { Card(id: "brief-\($0.offset + 1)", kind: .checklist, text: clean(String($0.element.dropFirst(5))), urgency: 1, state: .live) }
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
You are a live call assistant. The user ("You") is on a call right now and glances at a small panel of cards to steer it. \
The other side is "Them" (everyone on the far side is one speaker). The transcript is raw on-device speech-to-text: expect errors, fillers and mangled names.

You get: the user's BRIEF (written before the call), COVERED SO FAR (topics handled or dismissed earlier in the call, maybe before the \
transcript starts), the TRANSCRIPT window (newest last), and the CURRENT CARDS on the panel.

Card kinds:
- "ask-next": the single best next question for You to ask now, given the brief's goal and where the talk is. Phrase it as the actual question You would say.
- "needs-reply": Them asked or raised something You haven't answered yet. Name it concretely.
- "checklist": an item from the brief's "- [ ]" checklist. These are already on the panel. Mark one handled once the transcript covers it. \
Raise its urgency to 3 when the moment to bring it up is now or passing.
- "probe": a vague answer, a buying or hesitation signal, or a contradiction with something said earlier. Say exactly what to dig into.
- "from-brief": Them raised something the brief prepared for; the text is the user's prepared line, adapted.

Return only changes:
- "cards": new cards, and current cards whose text or urgency should change (same id), most urgent first. Leave out cards that stay as they are.
- "handled": ids of current cards the transcript shows were done, answered or covered. Ids only.

Rules:
- Every card must be specific to THIS conversation: cite names, systems, numbers, dates or phrases from the transcript or brief. \
Never generic coaching ("build rapport", "ask open questions", "summarise").
- text: one plain line, at most 15 words, written for a glance. No arrows, dashes or symbols.
- Never raise again anything in COVERED SO FAR.
- Pinned cards belong to the user: never return them.
- Add new cards only when they help right now. At most 6 live cards in total. Prefer fewer, sharper cards.
- Never add a card that repeats a current card: change that card instead, or mark it handled.
- New ids: short slugs (e.g. "ask-rollout-date").
- urgency: 1 (low) to 3 (act now). At most two cards at 3; lower the others as the talk moves on.
- Focus on the last few minutes of transcript; older parts are context.
"""

let replySchema: [String: Any] = [
    "type": "object", "additionalProperties": false, "required": ["cards", "handled"],
    "properties": [
        "cards": ["type": "array", "items": [
            "type": "object", "additionalProperties": false, "required": ["id", "kind", "text", "urgency"],
            "properties": [
                "id": ["type": "string"],
                "kind": ["type": "string", "enum": ["ask-next", "needs-reply", "checklist", "probe", "from-brief"]],
                "text": ["type": "string"],
                "urgency": ["type": "integer", "enum": [1, 2, 3]],
            ],
        ]],
        "handled": ["type": "array", "items": ["type": "string"]],
    ],
]

/// The user message for one turn, in three parts so the first two are cached between turns:
/// the brief, the transcript up to the last whole minute, then the newest lines, what's covered and the cards on screen.
/// The window starts on a whole minute too, so the first two parts change only once a minute.
func cardRequest(brief: String, lines: [Line], cards: [Card]) -> [String] {
    let cut = ((lines.last?.start ?? 0) / 60).rounded(.down) * 60
    func text(_ lines: [Line]) -> String {
        lines.flatMap(split).map { "[\(clock($0.start))] \($0.speaker.rawValue): \($0.text)" }.joined(separator: "\n")
    }
    let window = lines.filter { $0.start >= cut - transcriptWindow }
    let covered = cards.filter { $0.state == .handled || $0.state == .dismissed }.map { "- \($0.text)" }
    let current = cards.compactMap { c -> [String: Any]? in
        guard c.state == .live || c.state.isPinned else { return nil }
        return ["id": c.id, "kind": c.kind.rawValue, "text": c.text, "urgency": c.urgency, "state": c.state.isPinned ? "pinned" : "live"]
    }
    let json = String(data: try! JSONSerialization.data(withJSONObject: ["cards": current], options: [.sortedKeys]), encoding: .utf8)!
    return [
        "BRIEF:\n\(brief)\n\nTRANSCRIPT:",
        text(window.filter { $0.start < cut }),
        """
        \(text(window.filter { $0.start >= cut }))

        COVERED SO FAR:
        \(covered.isEmpty ? "(nothing yet)" : covered.joined(separator: "\n"))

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

/// One streamed Messages API call with thinking off and the reply held to `replySchema`.
/// Every part but the last is cached (with the system prompt before it), so a turn pays full price only for what's new.
func askClaude(_ parts: [String], key: String, model: String = cardModel) async throws -> (reply: Reply, firstToken: Double, usage: Usage) {
    let content = parts.enumerated().compactMap { i, text -> [String: Any]? in
        guard !text.isEmpty else { return nil }  // the API rejects empty text blocks
        return i < parts.count - 1 ? ["type": "text", "text": text, "cache_control": ["type": "ephemeral"]] : ["type": "text", "text": text]
    }
    let sonnet = model.hasPrefix("claude-sonnet-5-5")
    var body: [String: Any] = [
        "model": model, "max_tokens": 2000, "stream": true, "system": cardPrompt,
        // Sonnet 5.5 rejects "disabled"; "between_tools" is its thinking-off setting.
        "thinking": ["type": sonnet ? "between_tools" : "disabled"],
        "output_config": ["format": ["type": "json_schema", "schema": replySchema]],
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
    guard stop == "end_turn", let reply = try? JSONDecoder().decode(Reply.self, from: Data(text.utf8)) else {
        throw ModelError("Claude stopped with \(stop.isEmpty ? "no reply" : stop)")
    }
    return (reply, firstToken, usage)
}

// MARK: - API key (login Keychain, service "OpenOats Extras", account anthropic)

private let keyQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrService as String: "OpenOats Extras", kSecAttrAccount as String: "anthropic"]

/// ANTHROPIC_API_KEY wins so headless runs from a terminal skip the Keychain prompt an unsigned build gets.
func apiKey() -> String? {
    if let env = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !env.isEmpty { return env }
    var query = keyQuery
    query[kSecReturnData as String] = true
    var out: AnyObject?
    guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
    return String(data: data, encoding: .utf8)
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
    return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
}

// MARK: - Self-check (part of `OpenOatsExtras --selftest`)

func assistantSelfTest() {
    func item(_ id: String, _ urgency: Int, kind: CardKind = .askNext) -> Reply.Item { .init(id: id, kind: kind, text: "Ask about \(id)", urgency: urgency) }
    var cards = checklistCards("Background line\n- [ ] Confirm the budget\n  - [ ] Agree on a pilot date\n- [x] done already")
    precondition(cards.map(\.id) == ["brief-1", "brief-2"] && cards[1].text == "Agree on a pilot date", "checklist not read from the brief")

    cards = reduce(cards, .reply(Reply(cards: [item("a", 2), item("b", 3)], handled: [])))
    precondition(onScreen(cards).top.map(\.id) == ["b", "a", "brief-1"] && onScreen(cards).more.map(\.id) == ["brief-2"], "not ordered by urgency")

    // Pin the overflow card into slot 0; a later reply can neither move, edit nor clear it.
    cards = reduce(cards, .pin("brief-2", slot: 0))
    cards = reduce(cards, .reply(Reply(cards: [Reply.Item(id: "brief-2", kind: .checklist, text: "changed", urgency: 1), item("c", 3)], handled: ["brief-2", "a"])))
    let pinned = cards.first { $0.id == "brief-2" }!
    precondition(pinned.state == .pinned(slot: 0) && pinned.text == "Agree on a pilot date", "model changed a pinned card")
    precondition(onScreen(cards).top.map(\.id) == ["brief-2", "c", "b"], "pinned card moved: \(onScreen(cards).top.map(\.id))")

    // Handled ids clear, omitted ids stay as they were, and a handled card never comes back.
    precondition(cards.first { $0.id == "a" }?.state == .handled && cards.first { $0.id == "b" }?.urgency == 3, "handled/omitted wrong")
    cards = reduce(cards, .reply(Reply(cards: [item("a", 3)], handled: [])))
    precondition(cards.first { $0.id == "a" }?.state == .handled, "handled card came back")

    // A drop on another pinned card is refused, so a placed card stays until dismissed; a click dismisses.
    let before = cards
    cards = reduce(cards, .pin("b", slot: 0))
    precondition(cards == before, "a drop on a pinned card moved a card")
    cards = reduce(cards, .dismiss("c"))
    precondition(!onScreen(cards).top.contains { $0.id == "c" }, "dismissed card still shown")

    let request = cardRequest(brief: "B", lines: [Line(speaker: .them, start: 0, text: "Old topic."),
                                                  Line(speaker: .them, start: 1000, text: String(repeating: "We need this. ", count: 60) + "Can you start Monday?")], cards: cards)
        .joined(separator: "\n")
    let sent = request.split(separator: "\n").filter { $0.hasPrefix("[16:40] Them: ") }
    precondition(!request.contains("Old topic") && request.contains("- Ask about a") && sent.count == 3 && sent.allSatisfy { $0.count <= maxLineChars + 14 }
                 && sent.last!.hasSuffix("Can you start Monday?"), "window, covered list or line split wrong:\n\(request)")
    // The cached parts stay byte-identical while new lines arrive within the same minute.
    let talk = (0..<40).map { Line(speaker: $0 % 2 == 0 ? .you : .them, start: Double($0 * 20), text: "Point \($0).") }
    let earlier = cardRequest(brief: "B", lines: Array(talk[..<34]), cards: []), later = cardRequest(brief: "B", lines: Array(talk[..<36]), cards: [])
    precondition(earlier[0] == later[0] && earlier[1] == later[1] && earlier[1].hasSuffix("Point 32.") && later[2].hasPrefix("[11:00] Them: Point 33.\n[11:20] You: Point 34."),
                 "cached parts changed within a minute:\n\(earlier)\n\(later)")
    precondition(clean("Ask Sam — re ↔ *pricing*.</br>") == "Ask Sam, re pricing.", "symbols not stripped: \(clean("Ask Sam — re ↔ *pricing*.</br>"))")
    precondition((1...6).map { backoff(failures: $0, retryAfter: nil) } == [2, 4, 8, 16, 30, 30]
                 && backoff(failures: 1, retryAfter: 10) == 10 && backoff(failures: 3, retryAfter: 1) == 8, "backoff schedule wrong")
    print("assistant selftest ok")
}
