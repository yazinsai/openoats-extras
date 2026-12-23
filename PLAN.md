# Call Assistant (v2)

Shows what to say when the other side of an OpenOats call asks something. Nothing else.

v1 kept up to 3 cue cards, a checklist, an agenda clock and the live transcript on screen. That was too much to look at during a call. v2 removes all of it.

## Decisions

- **Turning it on.** When OpenOats is recording, a small panel offers a brief box. Pasting starts the assistant. Without a brief it does nothing, so plain calls stay fully local.
- **One answer on screen.** It stays until the next question. No sound, highlight or animation. A new question is not sent to Claude while you are talking.
- **Prepared answers first.** Questions and answers under `## Answers` in the brief are numbered in the request. Claude replies with only the number, so the answer is quick and your words are shown untouched. With fewer than 10 of them, the number is shown as soon as it arrives.
- **Written answers second.** With no fit, the same reply carries a short written answer, shown as it streams. It uses only facts in the brief and the call. When the brief doesn't say, it offers to check and come back. When they complain about something the brief doesn't confirm, it is sorry and looks into it, without admitting it, disputing it or giving a date.
- **Quiet by default.** Claude replies "-" for small talk (also as a question: "can you hear me?", the weather), half-finished thoughts and anything the panel already answers.
- **Asking early.** It asks 0.5 s after Them's last new word, on the words still being recognised, without waiting for the finished sentence. If they carry on, a request that has shown nothing is dropped and asked again. A sentence that finalises with the same words is not asked twice.
- **Speed.** Target: the answer starts within about 1.5 s of the pause. Measured on the fake bakery call (`scripts/fake-meeting.py`, macOS 26, 2026-12-22), from the end of their speech to the answer on the panel, two runs per model:
  - **Sonnet 5.5 (kept):** p50 1.24 s and 1.05 s, p90 1.29 s and 1.26 s. Both runs showed the right prepared answer for QuickBooks, set-up time and cost, stayed quiet on the small talk, and for the paper scans wrote an answer that offers to check rather than claiming it works. It also wrote answers to statements that were not questions (the lost flour, "I'm not the one who signs off"), 5 and 4 a run.
  - **Sonnet 5.5 after the quieter prompt (2026-12-22), three runs:** p50 1.35, 1.12 and 1.33 s, p90 1.37, 1.59 and 1.46 s. Every run showed the three prepared answers and an honest "I'll check" for the paper scans, and wrote nothing else: no answers to plain statements, no coaching. On a second made-up call (a caterer and a customer whose lunch came two hours late, 13 far-side turns, two runs) it showed the right prepared answer each time, answered both complaints, said "I don't have the exact cause, I'll find out" to the question the brief can't answer, and stayed quiet on the 4 plain remarks; p50 1.40 s, p90 1.58 and 1.59 s.
  - **Haiku 5.5:** p50 1.34 s and 1.13 s, p90 1.58 s both runs. Prepared answers right, but one run missed the paper-scans question, and it answered You's own questions as if Them had asked them.
  - **In a real OpenOats recording (2026-12-23):** the installed, notarized app, the bakery brief pasted with a real click and ⌘V, and the far side played as system audio. The final build answered all 7 questions correctly on a call with new wording: p50 1.6 s, slowest 2.35 s, from the end of the sound in OpenOats' file to the answer on the panel. With the previous build's run of 6 (same speed code): p50 1.7 s, 10 of 13 within 2 s, slowest 2.9 s. Small talk, news about themselves and a pause in the middle of a question showed nothing. The panel kept its place, never took focus from the browser in front, and closed within 2 s of the recording stopping. The Mac's traffic went through a VPN with about 170 ms per round trip.
  - Tried and dropped: asking 0.1 s after the last word instead of 0.5 s. On the same audio the median went from 2.05 to 1.93 s, but it once answered in the middle of a question.
  - Where the time goes (Sonnet): the transcriber's final line comes about 0.8 s after speech ends (p50), the first token about 0.6 s after the request.
- **Transcription.** On the Mac, English only, one Apple `SpeechTranscriber` per track.
- **Position.** AppKit re-applies a saved window position to the display in use, so the panel jumped between displays. It now goes back to the exact saved spot, if that display is connected.
- **Saved files.** `<meeting>/assistant/brief.md` and `transcript.md`. No recap.

## Model for v1's cards

Kept for its latency numbers. v2's replies are a few tokens to about 40, against about 420 for cards.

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
