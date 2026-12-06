# Call Assistant (v1)

A live helper for OpenOats calls, one of the extras in OpenOats Extras. While OpenOats records, it transcribes both sides on the Mac and shows a few short cards that help steer the call toward what you want from it. It does no reporting after the call.

## Decisions

- **Home.** An extra in OpenOats Extras, next to Screenshots. OpenOats stays a plain recorder. It only shares its live audio. OpenOats PR #788 writes each chunk to `mic.pcm` / `system.pcm` as it arrives, and ADR 0004 documents those files.
- **Turning it on.** When OpenOats is recording, a small panel offers a brief box. Pasting context into it starts the assistant. Without a brief it does nothing, so plain calls stay fully local.
- **The brief.** Plain markdown, saved as `<meeting>/assistant/brief.md`, read once when pasted. Everything is background (who they are, what you want, prices, objections to expect), and three kinds of line do more:
  - `- [ ]` lines become the live checklist.
  - `## Agenda` lines like `- 9m Reveal: the walkthrough` start the agenda clock. The planned length is the sum.
  - `## People` lines like `- Dana: ops lead, final say` name who is on the far side.
- **Transcription.** On the Mac, live, English only. Apple `SpeechAnalyzer` + `SpeechTranscriber` (macOS 26), one per track: `mic.pcm` is "You" and `system.pcm` is "Them". Everyone on the far side is one speaker, because OpenOats records your mic and everything else. Target: about 0.5–1.5 s behind speech.
- **Cards.** Five kinds, each naming the person on the far side when the transcript makes it clear:
  1. **Ask next.** The best next question, given the brief and where the talk is.
  2. **Needs a reply.** They asked or raised something you haven't answered.
  3. **Probe.** A vague answer, hesitation, skepticism, enthusiasm or a buying signal worth digging into, or something that contradicts what they said earlier.
  4. **From your brief.** They raise something the brief covers, and the card shows your prepared line.
  5. **Heads-up.** About you, not them: the segment is over time, a slip against the brief's "Watch for", and near the end, items with no owner or date.
- **Checklist.** A ledger below the cards, not cards: the brief's items plus what's agreed or asked for on the call, each open, raised (no owner or date yet) or done, with a short outcome ("Priya · Fri"). A click ticks or unticks a row and Claude leaves it alone after that.
- **Agenda clock.** Time into the call against the plan, the current segment, and how far over it runs. Claude names the segment each turn from the talk; the clock decides until it does.
- **Card behaviour.**
  - At most 3 on screen, ordered by the model by how urgent each is now. The rest collapse into "+N more".
  - You can drag any card into the top 3. A placed card stays until dismissed, and the model never moves it.
  - A card clears itself when the transcript shows it's handled, or with a click.
  - A new urgent card gets a silent highlight and one border pulse. No sound, no notification.
- **Speed.** A card shows about 3–5 s after a sentence ends.
- **Panel.** Floating, always on top, non-activating, `sharingType = .none`. On macOS 26.6 that hides it from screen capture (tested). The Screenshots extra also leaves out the app's own windows. Other apps' screen sharing on macOS 15 is untested.
- **Model.** A cloud model you already pay for, chosen by replaying a real past call. See [Model](#model).
- **Saved files.** `<meeting>/assistant/brief.md` and `transcript.md`. No recap.

## Live data shape

- `Line { speaker: you|them, start, text }`: final transcript lines. One volatile line per speaker for the words still being heard.
- `Brief { text, agenda: [Segment(minutes, title)], people: [(name, note)], checklist, vocabulary }`, parsed once.
- `Board { cards, items, segment }`, changed only by `reduce(board, event)`: a model reply, a pin, a dismiss, a checklist click.
- `Card { id, kind, who, text, urgency, state: live|pinned|handled|dismissed }`. The model returns changes each turn: new cards, and existing ids it marks handled or re-ranks. The app keeps pinned cards where you put them.
- `Item { id, text, status: open|raised|done, outcome, byUser }`. The model only moves an item forward, and never touches one you clicked.
- Each request ends with the call time and segment, the checklist and the cards, after the cached brief and transcript.
- One model call in flight at a time. It is triggered when a sentence finalises, coalescing whatever arrived while the previous call ran.

## Later (not v1)

- **Briefs folder for agents.** An agent writes `<start time>-<slug>.md` with a small header (start, title, attendees) into a briefs folder. When OpenOats starts that call, the matching file becomes `brief.md`. It is the same format as v1, so nothing changes for the assistant.
- Upcoming-calls view, calendar matching, Arabic.

## Checks

- `OpenOatsExtras --assist <meetingDir>` runs it without UI and prints lines and cards.
- A fake-meeting script uses `say` to write voices into a growing meeting folder in real time, and measures how long words take to show and how long cards take to arrive. It plays a built-in sales call or a script file with its brief, for rehearsing a real call.
- A replay of a real past meeting through the card prompt, used to pick the model and tune the prompt.

## Model

Measured on a replay of a real 87-minute call. Each row is 3 points in the call × 5 streamed runs, with 5–7k tokens in. Raw data and scripts are in `research/model-pick/`, which is kept local because it holds call content.

- **Chosen: Claude Sonnet 5.5, direct Anthropic API, thinking off** (Yazin's call, 2026-12-06, for card quality). Key in the Keychain (service `OpenOats Extras`, account `anthropic`). On OpenRouter with low reasoning it took 4.3 s p50 and 4.7 s p90, so cards may land at 5–7 s, not 3–5 s. The build measures it direct with thinking off. Haiku 5.5 on the same key is the switch if it's too slow.
- **Caching.** The system prompt, brief and transcript up to the last whole minute are cached, so each turn pays full price only for the newest minute, the covered list and the cards. On a 100-second fake call it halved the cost; the saving grows with call length.
- **Research pick: Claude Haiku 5.5 via OpenRouter, reasoning off.** It takes 2.6 s p50 and 2.9 s p90, and every run returned valid JSON. It wrote the best cards of the fast models, close to Sonnet, and was the best at marking cards handled. Cost was about $0.40 per hour of calling (OpenRouter billing, one call every 8 s). Calling Anthropic directly was no faster.
- **Fallback: gpt-oss-120b on Cerebras via OpenRouter.** It takes 1.1 s p50 and 1.2 s p90 and costs about $1 per hour. Its cards are weaker: they echo the brief and leave answered questions live.
- **Rejected.**
  - Gemini 3.5 Flash-Lite: fast, but the cards echo the brief.
  - DeepSeek Flash: the sharpest cards, but a 4–5.6 s p90 and it keeps answered cards live.
  - Qwen 3.8 Flash: too slow.
  - Sonnet 5.5: best quality, but 4.3 s and $8.50 per hour.
  - The CLI proxy: weekly limits hit mid-test, it only works on this Mac, and there's a risk to subscription accounts.

What the prompt and app must do, from the test:

1. Keep checklist state and handled cards across the transcript window, or send a short "covered so far" list. Otherwise, at 80 minutes, every model brought back topics from the start of the call.
2. Split long merged lines (about 1,000 characters) before sending. Questions inside them were missed.
3. Treat a card id the model leaves out as unchanged, not as removed.
4. Return handled cards as bare ids, to keep output short. Output length drives latency, about 1.4 s for ~420 tokens on Haiku.
5. Make cards cite names or phrases from the call. Strip stray symbols such as ↔ and — before display.
