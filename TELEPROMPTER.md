# Teleprompter (v1)

A script you paste, shown in a dark floating strip under the camera, that follows your voice during an OpenOats call. It keeps your place when you paraphrase, and when a question pulls you to a later part of the script, it marks that part as covered so you glide past it when you get there.

## Goals, in order

1. **Calm.** During a call the panel shows only text. No buttons, no badges, no movement except the scroll that follows you.
2. **Instant.** Your place moves within about a second of the words leaving your mouth, with no network in that path.
3. **Never lost.** Paraphrase, skipped sentences, ad-libs and questions never strand the cursor. When it is unsure, it stays put.
4. **Light.** One on-device transcriber on the mic only, no timers while idle, no full relayout per word.

## How it works for the user

1. **Before the call.** Menu bar → **Show Teleprompter**. An empty panel says *Paste your script*. ⌘V pastes it (or **Paste Script** in the menu). The script stays until you paste a new one, across launches.
2. **During the call.** When OpenOats starts recording and a script is loaded, the panel appears where you last left it (first time: top centre of the main display, just under the menu bar, so your eyes stay near the camera). It listens to your mic only and scrolls as you read.
3. **Off script.** Stop reading and talk freely: the text holds still. Answer a question with a passage from later (in its words or yours) and that passage folds into one line, *✓ Covered · Lia, this one's for you…*. When your reading reaches it, the scroll goes straight past.
4. **Taking over.** Scroll with the trackpad to look ahead; following resumes 3 s after you stop scrolling, with an eased glide back. Click any word to say "I'm here". Click a folded passage to unfold it.
5. **After the call.** The panel hides when the recording ends. The script and your place are kept, so a rehearsal recording followed by the real one works (the menu has **Start from the Top**).

## Look

- **Window.** Borderless `NSPanel`: non-activating, floating, `sharingType = .none`, joins all spaces, `.fullScreenAuxiliary`. Always dark (`NSAppearance(named: .darkAqua)`), `NSVisualEffectView` `.hudWindow`, corner radius 18, a 1 px inner hairline at white 8%. Default 640×200 pt (about 4 lines). Drag the background to move, drag edges to resize. Frame saved (`setFrameAutosaveName("Teleprompter")`).
- **Lens.** The text is one continuous column. The line you are on sits at 32% from the top (the eye line). The top 22% and bottom 18% fade to transparent with a gradient mask, so the panel reads as a window onto a moving page, not a box of text.
- **Type.** System font (SF Pro), 26 pt default, regular, line height 1.35, 28 pt side padding. A− / A+ steps 2 pt between 18 and 40, saved.
- **Words.** Two states only: unread at white 92%, spoken at white 32%. The boundary between them is your place. Changes fade over 180 ms. No karaoke colour, no caret.
- **Headings.** `#`/`##` lines become small labels: 11 pt semibold, uppercase, letter-spacing 0.08 em, white 45%, 18 pt above and 6 pt below. A "(4 min)" in the heading shows at the right of the label.
- **Cues.** Square-bracket text is a stage direction, never matched against speech:
  - `[pause]` → a small dim dot `·` with a little extra space. `[long pause]` → `· ·`. A line with no words (only a pause or a pill) is shorter than a line of text, so stage directions don't push the script off the lens.
  - `[next]`, `[→]`, `[CLICK…]` → a pill (`[next]` and `[→]` read *Next*): SF Symbol `cursorarrow.click`, 13 pt medium, amber text (#FFC56B) on amber 14%, radius 6.
  - `[SCREEN…]` → the same pill with `rectangle.on.rectangle`, sky (#7CC4FF).
  - Anything else in brackets → a neutral pill (white 70% on white 10%).
  - When your place reaches a pill, it glows once (one 600 ms opacity/shadow pulse, no sound). That is the cue to act.
- **Folded passage.** One line, 15 pt, white 40%: `✓ Covered · ` and the passage's first words, ellipsised. Folding and unfolding crossfade over 250 ms (a height animation would relayout every frame; a crossfade costs one snapshot).
- **Progress.** A 2 px hairline along the bottom edge, white 22%, filled to the share of the script behind your place.
- **Listening dot.** A 6 px dot in the top-left corner: hollow when there's no call, filled white 35% while listening, and it brightens briefly each time words arrive. The one sign it hears you.
- **Hover controls.** Only while the pointer is inside the panel, a row fades in at top right (150 ms): Jump-around toggle (`arrow.triangle.branch`, tooltip says what it does), A−, A+, pause/resume following, `…` menu (Paste Script, Start from the Top, Close). They fade out when the pointer leaves.
- **Empty state.** Centred: *Paste your script* (22 pt, white 85%) and under it, 12 pt white 45%: *⌘V · Headings, [pause] and [CLICK: …] cues are understood.* The panel can take key focus only in this state, for the paste.

## Script

Parsed once when pasted, into one token array:

- Markdown noise stripped: `**`, `*`, `_`, leading `>`, backticks. `---` is a divider (extra space). `- ` bullets stay as text.
- `#` lines → `Heading` (a trailing "(4 min)" becomes its note). `[...]` → `Cue(kind: pause | longPause | click | screen | other, label)`. Line ends → `lineBreak`, blank lines and `---` → `gap`, so the panel keeps the script's layout. Everything else → `Word(display, norm)`.
- `norm`: lowercased, accents folded, punctuation stripped, digits kept ("21st" → "21st", "1,300" → "1300").
- **Passages**: runs of words split at blank lines and headings, then at sentence ends when a run passes 45 words. Each passage has an id (`p1`…), its token range and its heading. Passages are what gets folded.

## Following your voice

State, changed only in `reduce(state, event)`:

- `Prompter { script, place: Int /* the next unread word (a word number, not a token index) */, spoken: [Bool] per word, covered: Set<passage>, unfolded: Set<passage>, jump: Bool }`
- Events: `.heard(words)` (the last 10, finals plus the volatile tail; no final flag, the listener decides when to ask the model), `.model(covered: [id], at: id?)`, `.click(word)`, `.unfold(passage)`, `.jump(Bool)`, `.restart`.

**Local tracker (every volatile and final mic result).** Take the last 10 heard words. Align them (local alignment, Smith–Waterman style) against the script words in a window, and move `place` to just after the best match's end when it clears the bar:

- Word score: exact 1.0, same first 5 letters or edit distance ≤ 1 on words of 5+ letters 0.7, else mismatch (−0.6). Stop words (the, a, and, to, of, it, is, that, so, we, you, i…) count 0.3. Gaps cost 0.4 in speech, 0.25 in the script (you skip script words more than you add words).
- Near window: 6 words back to 90 words ahead of `place`, skipping covered passages as if they were not there. Bar: score ≥ 2.6 and at least 2 matched non-stop words. Near moves only go forward: re-saying a phrase you just read never pulls the place back.
- When the near match covers one of the newest 3 heard words, it explains what you are saying, so nothing else is tried. Otherwise (an ad-lib, or speech from elsewhere in the script) and only with jump-around on, the far search runs.
- Far: the whole script, ranked by distance from `place`. Bar: 6+ matched non-stop words in order. This is the only way the place moves backwards more than 6 words.
- On a move, mark the matched words spoken.
- A passage ahead of your place counts as covered once 60% of its words are spoken, and folds. Passages behind you never fold, so scrolling back shows what you read.
- After every move the place glides past folded passages and past words already spoken out of order, so the eye line always lands on something still to say.
- A click puts the place on that word and marks everything after it unread. Folds stay; click a fold to open it.

**Model (only for paraphrase).** When a final mic sentence did not move the place, and an API key is saved: one request at a time to Claude Haiku 5.5, thinking off, with the passages (id + text, cached), the last 2 final mic sentences, the current passage id, and the covered list. It returns `{"covered": ["p12"], "at": "p5" | ""}` (a JSON schema keeps it to that). A covered passage within the near window was read in other words: its words count as spoken and the place moves past it. A covered passage further ahead folds (jump-around only). Covered passages behind you are ignored. `at` moves the place to the start of that passage when it is within the near window, or anywhere with jump-around on, but never into a folded passage. Without a key, the local tracker alone runs and the hover `…` menu says so.

**Jump-around** (on by default). Off: only the near window and the model's near answers move or fold anything; a strictly linear read. On: far matches and far folds too.

## Performance budget

- Transcription reuses `Track` from the Call Assistant on `mic.pcm` only. With both extras on, the mic is transcribed twice (fine for v1; share one `Track` later if it shows).
- Alignment: at most 10 × ~100 cells near, 10 × script length far (~25k cells for a 2,500-word script) per result. Well under 1 ms.
- Drawing: one `NSTextView`; a move changes the colour attribute of only the words that changed and animates the clip view's origin. No timer runs while nothing changes. The glow is one Core Animation pulse.
- At most one model request in flight, only on unplaced final sentences.

## Files

`Sources/OpenOatsExtras/Extras/Teleprompter/`

- `TeleprompterExtra.swift`: the extra (opens and hides with recording, menu items, the saved script).
- `Prompter.swift`: script parsing, the state and `reduce`, the aligner, the model request, the self-check.
- `PrompterPanel.swift`: the panel and its drawing.

## Checks

- `--selftest` covers parsing (headings, cue kinds, passages), the aligner (verbatim read, paraphrase holds still, skipped sentence, ad-lib, covered passage skipped, far jump only with 6+ words, linear mode refuses far moves), `reduce` (model answers near and far, `at` never opens a fold, clicks keep folds, the glide past spoken words) and the cached request.
- `OpenOatsExtras --prompt <script> <meeting dir>` follows a recording meeting headless and prints each place move with its delay behind speech.
- `scripts/fake-meeting.py --turns <script.md>` turns a script into `You:` turns to edit (add an ad-lib, a paraphrase, a passage said early), `--script` plays them into a stand-in meeting, and `--score-prompt <meeting dir> <output>` checks each voice move against when its words were spoken.
- `OPENOATS_EXTRAS_TEST_SNAPSHOT` draws the panel to a PNG after each update, and `OPENOATS_EXTRAS_TEST_HOVER=1` keeps the hover controls shown for it.
