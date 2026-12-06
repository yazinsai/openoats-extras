# MeetingShots

A Mac menu bar app that saves a screenshot of one area of the screen whenever it changes during a meeting, so AI agents get the slides, charts and shared screens as context. Built to run next to [OpenOats](https://github.com/yazinsai/OpenOats).

- **Starts and stops with OpenOats.** It watches `~/Library/Application Support/OpenOats/Meetings` and captures while a meeting's `meeting.json` says `recording`. Manual start and stop are in the menu.
- **Only the area you pick.** "Set Capture Area…" lets you drag a box over where slides and shared screens appear. It applies straight away, even mid-meeting. Keep the menu bar clock out of the box, or every minute counts as a change.
- **People are ignored.** Each frame gets a person outline (Apple's Vision, on the Mac), and that part is left out when deciding whether the screen changed. A frame that is mostly a person with hardly any text is a camera view and is never saved. Slides with a small presenter inset still are.
- **Small text counts.** One changed word in a page of 12-point text triggers a screenshot.
- **Cheap while the call runs.** macOS only hands over a frame when the area changes, at most once a second. A screenshot is saved once the picture holds still for 1.2 seconds. Measured at about 1 second of processor time per 25 seconds with a person moving on screen, and close to nothing on a still screen.
- **Cleanup when the call ends.** Duplicates, half-built slides and camera views go to the Trash, the text is read off each remaining image on the Mac, and everything is listed in `index.md` with times that match the transcript, including when an earlier slide came back.

## Call Assistant

A live helper during OpenOats calls (macOS 26). While OpenOats records, a small floating panel offers a brief box. Pasting a brief starts it: both sides of the call are transcribed on the Mac, and Claude Sonnet 5.5 keeps up to 3 short cards that help steer the call. Without a brief it does nothing and sends nothing. The plan and the model pick are in `PLAN.md`.

- **The brief.** Plain markdown. Lines starting with `- [ ]` become checklist cards from the start; the rest is background (who they are, what you want, prices, objections to expect).
- **Cards.** Ask next, needs a reply, checklist, probe, and from your brief. The 3 most urgent show; the rest fold into "+N more" (click it to open). Click a card to dismiss it. Drag a card onto one of the top 3 to pin it there: the model never moves or clears a pinned card, and a pinned card stays until you dismiss it (a drop onto it is refused). A card clears itself when the transcript shows it was handled. A new urgent card gets a tint and one border pulse, with no sound.
- **Speakers.** `mic.pcm` is "You" and `system.pcm` is "Them", so everyone on the far side is one speaker.
- **Kept out of screenshots.** The panel floats over the call without taking focus. MeetingShots leaves its own windows out of its screenshots, and the panel is also marked not to be captured (`sharingType = .none`).
- **What leaves the Mac.** The brief, the last 15 minutes of transcript, the cards and a list of what was already covered go to the Claude API about once per finished sentence (one request at a time). Audio never leaves the Mac.

## Setup

1. Open the app and allow it under System Settings → Privacy & Security → Screen Recording, then reopen it.
2. Click the camera icon in the menu bar → **Set Capture Area…** and drag the box.
3. Tick **Open at Login** so it is running whenever OpenOats starts a meeting.
4. For the Call Assistant: **Set Claude API Key…** (stored in the login Keychain, service `MeetingShots`, account `anthropic`), then tick **Call Assistant**. The first call downloads Apple's English speech model if it is missing.

## Output

Screenshots land in `<OpenOats meeting folder>/screenshots/`, or `~/Documents/MeetingShots/<date>/` when OpenOats is not recording.

The Call Assistant writes `<OpenOats meeting folder>/assistant/brief.md` and `transcript.md` (`[mm:ss] You|Them: text` lines, added as they finish). There is no recap after the call.

## Build

`./build.sh` builds, signs with the Developer ID in the keychain, notarizes (keys in `.env`, see the script) and installs to `/Applications`. `SKIP_NOTARIZE=1` and `SKIP_INSTALL=1` skip those steps.

## Check

- `swift build && .build/debug/MeetingShots --selftest` checks change detection and the cleanup step on generated slides, and the assistant's card rules (ordering, pinning, handled and dismissed cards, the transcript window, long-line splitting, symbol stripping), its backoff after failed requests, and that a stop during start-up is final.
- `MeetingShots --capture <dir> <seconds> [x y w h]` runs a capture without the menu bar.
- `MeetingShots --process <dir>` reruns the cleanup step on a folder.
- `MeetingShots --assist <meeting dir> [--brief <file>]` runs the Call Assistant without the panel on a meeting that is recording, prints lines, request starts and cards as they come, and the measured delays when it stops. Ctrl-C stops it the way closing the panel does.
- `MeetingShots --cards <brief> <transcript> [cards.json]` runs one card turn on a saved transcript, for tuning the prompt.
- `scripts/fake-meeting.py <meetings dir>` plays a made-up sales call into a stand-in meeting folder in real time (two `say` voices, written to the tracks, never played aloud) and writes its brief to `<meetings dir>/fake-brief.md`. Run `--assist` on the folder it prints, save the output, then `scripts/fake-meeting.py --score <meeting dir> <output>` times words, lines and cards against when each turn was spoken.
- `ANTHROPIC_API_KEY` overrides the Keychain key (a terminal build otherwise waits on a Keychain prompt), `MEETINGSHOTS_MODEL` the model.
- To try the panel on a stand-in folder: `MEETINGSHOTS_MEETINGS_DIR=<meetings dir> .build/debug/MeetingShots -assistant YES -follow NO`. With that folder set, the app does not wait for OpenOats to be running. `MEETINGSHOTS_TEST_BRIEF=<file>` pastes a brief when the panel opens, and `MEETINGSHOTS_TEST_SNAPSHOT=<png>` makes the panel draw itself to a file after each update, since screen capture can't see it.

## Code

Seven files in `Sources/MeetingShots`:

- `main.swift`: menu bar, following OpenOats, command-line modes.
- `Assistant.swift`: the assistant's cards and the one place their state changes, the prompt and Claude call, the API key, its self-check.
- `Live.swift`: tailing OpenOats' growing tracks, transcription with Apple's `SpeechAnalyzer`, the live session, `--assist` and `--cards`.
- `Panel.swift`: the floating panel, brief box and card view.
- `Capture.swift`: the screen stream and the "changed, then settled" rule.
- `Processing.swift`: change detection, person outline, cleanup, `index.md`, self-check.
- `RegionPicker.swift`: the drag-a-box overlay.

The tuning numbers are at the top of `Processing.swift` and `Capture.swift`.

## Known limits

- A large presenter beside a slide with under about 120 letters of text is skipped as a camera view (`cameraTextChars`).
- Very small text can be misread in `index.md`. The image itself is still saved.
- Areas wider than 2,000 pixels are scaled down (`maxWidth`).
- The drag-a-box overlay and Open at Login have no automated check.
- Call Assistant: English only. Everyone on the far side is one speaker. The panel's click, drag and paste handling has no automated check; the card rules behind them do.
- Call Assistant: other apps' screen sharing (Zoom, Meet, Teams) may show the panel on macOS 15 and later. Keep the panel off a screen or window you share.
- Call Assistant: an install whose Keychain item was made with the `security` tool asks once to allow access. Choose Always Allow, or save the key again from the menu.
- Call Assistant: one request per finished sentence adds up on a busy call (Sonnet 5.5 is about $2 per million tokens in and $10 out, at about 7,000 tokens in per request late in a call).
