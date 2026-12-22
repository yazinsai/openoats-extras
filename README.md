# OpenOats Extras

A Mac menu bar app with extras that run alongside [OpenOats](https://github.com/yazinsai/OpenOats). Open it, turn on the extras you want, and each one starts and stops with your OpenOats meetings. Every extra is off until you turn it on.

## Extras

| Extra | What it does | Needs |
|---|---|---|
| [Screenshots](#screenshots) | Saves the slides and shared screens from a meeting whenever they change, with their text, for AI agents to read. | macOS 14, Screen Recording permission |
| [Call Assistant](#call-assistant) | Paste a brief, and when they ask you something it shows what to say: your own prepared answer, or one Claude writes from the brief. | macOS 26, a Claude API key |
| [Teleprompter](#teleprompter) | Paste a script, and it scrolls under your camera as you read it. It keeps your place when you reword or skip lines, and folds the parts you cover out of order. Hidden from screen share. | macOS 26; a Claude API key is optional, for reworded lines |

### Screenshots

Saves a screenshot of one area of the screen whenever it changes during a meeting, so AI agents get the slides, charts and shared screens as context.

- **Starts and stops with OpenOats.** It watches `~/Library/Application Support/OpenOats/Meetings` and captures while a meeting's `meeting.json` says `recording`. **Stop Capturing** in its menu section stops it for the rest of the call, and **Resume Capturing** picks it up again until the call ends. With no call, **Start Capturing** captures by hand.
- **Only the area you pick.** "Set Capture Area…" lets you drag a box over where slides and shared screens appear. It applies straight away, even mid-meeting. Keep the menu bar clock out of the box, or every minute counts as a change.
- **People are ignored.** Each frame gets a person outline (Apple's Vision, on the Mac), and that part is left out when deciding whether the screen changed. A frame that is mostly a person with hardly any text is a camera view and is never saved. Slides with a small presenter inset still are.
- **Small text counts.** One changed word in a page of 12-point text triggers a screenshot.
- **Cheap while the call runs.** macOS only hands over a frame when the area changes, at most once a second. A screenshot is saved once the picture holds still for 1.2 seconds. Measured at about 1 second of processor time per 25 seconds with a person moving on screen, and close to nothing on a still screen.
- **Cleanup when the call ends.** Duplicates, half-built slides and camera views go to the Trash, the text is read off each remaining image on the Mac, and everything is listed in `index.md` with times that match the transcript, including when an earlier slide came back.

### Call Assistant

Shows what to say when the other side asks you something (macOS 26), and nothing else. While OpenOats records, a small floating panel offers a brief box. Pasting a brief starts it: both sides of the call are transcribed on the Mac, and Claude Sonnet 5.5 picks or writes the answer. Without a brief it does nothing and sends nothing. Closing the panel, or **Stop for This Call** in its menu section, stops it for the rest of the call; **Resume for This Call** brings the panel back. The design is in `PLAN.md`.

- **The brief.** Plain markdown. Everything is background, except `## Answers`, which holds the answers you prepared:

  ```markdown
  They run 12 bakeries. I want a signed pilot.

  ## Answers

  ### What does it cost?
  The pilot is 400 dollars flat for three months.
  - After that, 49 dollars per shop per month
  ```

  The line under a question is what to say first, and the lines after it are points.
- **One answer at a time.** Their question small, the words to open with large, then the points. It stays until they ask something else. Small talk changes nothing, and neither does anything while you are talking.
- **Your answers first.** When one you prepared fits, it shows word for word. Otherwise Claude writes a short one from the brief and what you've said on the call. It is told never to invent facts, and to offer to come back to them when the brief doesn't say.
- **Position.** The panel opens where you last left it, so it stays on a second display.
- **Speakers.** `mic.pcm` is "You" and `system.pcm` is "Them", so everyone on the far side is one speaker. Use headphones: if the mic picks up their voice, it counts as you talking and answers come later.
- **Kept out of screenshots.** The panel floats over the call without taking focus. The Screenshots extra leaves the app's own windows out of its screenshots, and the panel is also marked not to be captured (`sharingType = .none`).
- **What leaves the Mac.** The brief, the last 15 minutes of transcript and the answer on the panel go to the Claude API each time they pause after saying something new. Audio never leaves the Mac.

### Teleprompter

A script you paste, in a dark strip under the camera that follows your voice during an OpenOats call (macOS 26). The design is in `TELEPROMPTER.md`.

- **Paste once.** Menu bar → **Show Teleprompter**, then ⌘V (or **Paste Script**). Headings, `[pause]`, `[long pause]`, `[CLICK: …]`, `[SCREEN: …]` and `[next]` are understood. The script and your place are kept across launches; **Start from the Top** resets the place.
- **During a call.** When OpenOats records and a script is loaded, the panel appears where you last left it (first time: top centre of the main display, under the camera). It listens to your mic only. Your line sits on a fixed eye line, read words dim, and a cue pill glows once when you reach it.
- **Keeps your place.** Words are matched on the Mac against the next 90 words of the script, so the place moves within about a second and holds still while you ad-lib. A finished sentence that didn't move it goes to Claude Haiku 5.5, which spots a paraphrase and moves past it.
- **Out of order.** Answer a question with a later passage and that passage folds to one line (*✓ Covered · …*); when your reading reaches it, the scroll goes straight past. Click a fold to open it. The jump-around toggle in the hover controls turns this off for a strictly linear read.
- **Taking over.** Scroll to look ahead (following resumes 3 s later), click any word to say "I'm here". Hover shows the controls: jump-around, A− / A+, pause following, and a menu with Paste Script, Start from the Top and Close. Close stops it for the rest of the call.
- **Kept out of screen share.** Like the Call Assistant's panel (`sharingType = .none`, no focus taken), with the same caveat for other apps' screen sharing.
- **What leaves the Mac.** Only for a sentence the Mac could not place: the script's passages (cached), the last two sentences you said and where you are, one request at a time. Audio never leaves the Mac. Without a Claude key it runs on the Mac alone.

## Install

Download [OpenOats-Extras.zip](https://github.com/yazinsai/openoats-extras/releases/latest/download/OpenOats-Extras.zip), unzip it and move **OpenOats Extras** to Applications. It needs macOS 14; the Call Assistant and the Teleprompter need macOS 26.

## Updates

The app checks for updates once a day (Sparkle, as in OpenOats) and asks before installing one. The prompt has a box to download and install updates on its own from then on. **Check for Updates…** in the menu checks now. If macOS blocks the update, allow OpenOats Extras under System Settings → Privacy & Security → App Management.

## Setup

1. Open the app. The first time, a short welcome tour shows each extra and ends with their switches; **Welcome Tour…** in the menu bar shows it again. **Browse Extras…** opens the switches on their own.
2. **Open at Login** in the menu keeps it running whenever OpenOats starts a meeting.
3. For Screenshots: allow the app under System Settings → Privacy & Security → Screen Recording (it asks when Screenshots first runs), then reopen it. Then **Set Capture Area…** in the menu and drag the box.
4. For the Call Assistant and the Teleprompter: **Set Claude API Key…** in the menu, which then reads **Claude API Key Saved (Change…)** (stored in the login Keychain, service `OpenOats Extras`, account `anthropic`). The first call downloads Apple's English speech model if it is missing.

## Output

Screenshots land in `<OpenOats meeting folder>/screenshots/`, or `~/Documents/OpenOats Extras/<date>/` when you capture by hand and OpenOats is not recording.

The Call Assistant writes `<OpenOats meeting folder>/assistant/brief.md` and `transcript.md` (`[mm:ss] You|Them: text` lines, added as they finish). There is no recap after the call.

## Build

`./build.sh` builds `dist/OpenOats Extras.app` with Sparkle inside, signs it with the Developer ID in the keychain, notarizes it (keys in `.env`, see the script) and installs it to `/Applications`, removing an old `MeetingShots.app` if one is there. `SKIP_NOTARIZE=1` and `SKIP_INSTALL=1` skip those steps.

## Release

`scripts/release.sh 1.2.0` sets the version in `Info.plist` (commits and pushes it), builds and notarizes, zips the app as `dist/OpenOats-Extras.zip`, signs the zip for Sparkle, creates GitHub release `v1.2.0` with the zip, and points `appcast.xml` on the `gh-pages` branch at it. `NOTES="…"` sets the release notes. Run it from `main` with nothing uncommitted.

- The Sparkle signing key is `~/.config/openoats-extras/sparkle_ed25519` (`SPARKLE_KEY_FILE` overrides it), with a copy in the repo secret `SPARKLE_EDDSA_KEY`. Its public half is `SUPublicEDKey` in `Info.plist`. It is not OpenOats' key.
- The feed is `https://raw.githubusercontent.com/yazinsai/openoats-extras/gh-pages/appcast.xml` and holds the latest release only. The asset is always named `OpenOats-Extras.zip`, so `releases/latest/download/OpenOats-Extras.zip` stays the download link (OpenOats installs Extras from it).
- Sparkle compares `CFBundleVersion`, so it carries the same number as the version and must go up with every release.

## Check

- `swift build && .build/debug/OpenOatsExtras --selftest` checks change detection and the cleanup step on generated slides, and the assistant's rules: reading the brief (prepared answers, background, speech hints), reading replies (nothing, a prepared answer, a written one as it streams), the request (transcript window, long-line splitting, cached parts unchanged within a minute), symbol stripping, its backoff after failed requests, and that a stop during start-up is final, and the Teleprompter's rules: parsing scripts (headings, cue kinds, passages), the voice aligner (verbatim read, paraphrase holds still, skipped sentence, ad-lib, far jumps), folding and gliding past covered passages, the model's answers, clicks, and the cached request.
- `OpenOatsExtras --capture <dir> <seconds> [x y w h]` runs a capture without the menu bar.
- `OpenOatsExtras --process <dir>` reruns the cleanup step on a folder.
- `OpenOatsExtras --assist <meeting dir> [--brief <file>]` runs the Call Assistant without the panel on a meeting that is recording, prints lines and answers as they come, and the measured delays when it stops. Ctrl-C stops it the way closing the panel does.
- `OpenOatsExtras --answer <brief> <transcript>` runs one model turn on a saved transcript, for tuning the prompt.
- `scripts/fake-meeting.py <meetings dir> [--script <file> --brief <file>]` plays a made-up sales call, or your own script (`Name: text` per turn, `You` on the mic and every other name on the far side with its own voice, `(pause N)` for silence), into a stand-in meeting folder in real time (two `say` voices, written to the tracks, never played aloud) and writes its brief to `<meetings dir>/fake-brief.md`. Run `--assist` on the folder it prints, save the output, then `scripts/fake-meeting.py --score <meeting dir> <output>` lists what showed for each thing they said, and how long after they finished.
- `OpenOatsExtras --prompt <script> <meeting dir>` follows a recording meeting with the Teleprompter, without the panel, and prints each passage, place move (with the words just heard), fold and model answer.
- `scripts/fake-meeting.py --turns <script.md>` turns a teleprompter script into `You:` turns to edit (add an ad-lib, a paraphrase, a passage said early) and play with `--script`. `scripts/fake-meeting.py --score-prompt <meeting dir> <output>` then checks each voice move against when its words were spoken: delay behind the word (median, p90, max) and wrong moves.
- `ANTHROPIC_API_KEY` overrides the Keychain key (a terminal build otherwise waits on a Keychain prompt), `OPENOATS_EXTRAS_MODEL` the Call Assistant's model and `OPENOATS_EXTRAS_PROMPT_MODEL` the Teleprompter's.
- The Keychain key opens without a prompt only for a build signed with the Developer ID, so for headless runs use `SKIP_NOTARIZE=1 SKIP_INSTALL=1 ./build.sh` and run `dist/OpenOats Extras.app/Contents/MacOS/OpenOatsExtras`. `.build/debug/OpenOatsExtras` and `security find-generic-password` both wait on a prompt.
- `OPENOATS_EXTRAS_TEST_TOUR_PAGE=<n>` opens the welcome tour on page `n` (0 is the welcome page), for screenshots.
- To try the panel on a stand-in folder: `OPENOATS_EXTRAS_MEETINGS_DIR=<meetings dir> .build/debug/OpenOatsExtras -extra.call-assistant YES`. With that folder set, the app does not wait for OpenOats to be running. `OPENOATS_EXTRAS_TEST_BRIEF=<file>` pastes a brief when the panel opens, and `OPENOATS_EXTRAS_TEST_SNAPSHOT=<png>` makes the panel draw itself to a file after each update, since screen capture can't see it. The same works for the Teleprompter (`-extra.teleprompter YES -teleprompter.script "$(cat script.md)"`), and `OPENOATS_EXTRAS_TEST_HOVER=1` keeps its hover controls shown.

## Code

In `Sources/OpenOatsExtras`:

- `App/main.swift`: the entry point and command-line modes.
- `App/App.swift`: the `Extra` protocol and the host: following OpenOats, each extra's on/off switch (`extra.<id>` in the app's defaults), the menu bar item and menu, Open at Login, quit.
- `App/Store.swift`: the OpenOats Extras window.
- `App/Tour.swift`: the welcome tour, a page per extra from its `steps` and `needs`.
- `App/Updater.swift`: Sparkle updates and Check for Updates….
- `App/Logo.swift`: the logo from `assets/logo.svg`, drawn for the menu bar and the window.
- `Extras/Screenshots/`
  - `ScreenshotsExtra.swift`: the extra: following meetings, manual start and stop, its menu section.
  - `Capture.swift`: the screen stream and the "changed, then settled" rule.
  - `Processing.swift`: change detection, person outline, cleanup, `index.md`, self-check.
  - `RegionPicker.swift`: the drag-a-box overlay.
- `Extras/CallAssistant/`
  - `CallAssistantExtra.swift`: the extra: opening and closing the panel with meetings, the API key menu item.
  - `Assistant.swift`: the brief, the prompt and Claude call, reading its replies, the API key, its self-check.
  - `Live.swift`: tailing OpenOats' growing tracks, transcription with Apple's `SpeechAnalyzer`, when to ask, the live session, `--assist` and `--answer`.
  - `Panel.swift`: the floating panel: the brief box, then the answer.
- `Extras/Teleprompter/`
  - `TeleprompterExtra.swift`: the extra: showing and hiding the panel with recordings, the saved script and place, its menu section.
  - `Prompter.swift`: script parsing, the state and its one `reduce`, the voice aligner, the Haiku request for paraphrase, the mic listener, `--prompt`, its self-check.
  - `PrompterPanel.swift`: the floating panel: the lens, word colours, cue pills, folds, hover controls.

The tuning numbers are at the top of `Processing.swift`, `Capture.swift` and `Prompter.swift`.

## Adding an extra

1. Add a folder under `Sources/OpenOatsExtras/Extras/`.
2. In it, a class that conforms to `Extra` (in `App/App.swift`): its name, a one-line blurb and an SF Symbol for the window, a few short steps and what it needs for the welcome tour, a status line and menu items, and what it does when the live OpenOats meeting changes, when it is turned off and before the app quits.
3. Add it to the `extras` list in `App.init()`.

## Known limits

- A large presenter beside a slide with under about 120 letters of text is skipped as a camera view (`cameraTextChars`).
- Very small text can be misread in `index.md`. The image itself is still saved.
- Areas wider than 2,000 pixels are scaled down (`maxWidth`).
- The drag-a-box overlay, the OpenOats Extras window, the welcome tour, updates and Open at Login have no automated check.
- Call Assistant: English only. Everyone on the far side is one speaker.
- Call Assistant: names and unusual terms from the brief (people, product names, acronyms, codes like NW12) are passed to Apple's transcriber as hints. On macOS 26.6 it accepts them but its output does not change (measured on a fake call with and without), so expect mangled names; Claude reads through them using the brief. The panel's paste handling has no automated check.
- Call Assistant: other apps' screen sharing (Zoom, Meet, Teams) may show the panel on macOS 15 and later. Keep the panel off a screen or window you share.
- Call Assistant: an install whose Keychain item was made with the `security` tool asks once to allow access. Choose Always Allow, or save the key again from the menu.
- Teleprompter: English only. Going back more than a few words by voice needs 6 or more matching words; clicking a word is quicker.
- Teleprompter: reading a passage again after you've moved past an earlier spot can fold it as covered. Click the fold to open it.
- Teleprompter: with the Call Assistant also on, the mic is transcribed twice.
- Teleprompter: the panel's scroll, click, hover and resize handling has no automated check; the following rules behind them do.
