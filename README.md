# MeetingShots

A Mac menu bar app that saves a screenshot of one area of the screen whenever it changes during a meeting, so AI agents get the slides, charts and shared screens as context. Built to run next to [OpenOats](https://github.com/yazinsai/OpenOats).

- **Starts and stops with OpenOats.** It watches `~/Library/Application Support/OpenOats/Meetings` and captures while a meeting's `meeting.json` says `recording`. Manual start and stop are in the menu.
- **Only the area you pick.** "Set Capture Area…" lets you drag a box over where slides and shared screens appear. It applies straight away, even mid-meeting. Keep the menu bar clock out of the box, or every minute counts as a change.
- **People are ignored.** Each frame gets a person outline (Apple's Vision, on the Mac), and that part is left out when deciding whether the screen changed. A frame that is mostly a person with hardly any text is a camera view and is never saved. Slides with a small presenter inset still are.
- **Small text counts.** One changed word in a page of 12-point text triggers a screenshot.
- **Cheap while the call runs.** macOS only hands over a frame when the area changes, at most once a second. A screenshot is saved once the picture holds still for 1.2 seconds. Measured at about 1 second of processor time per 25 seconds with a person moving on screen, and close to nothing on a still screen.
- **Cleanup when the call ends.** Duplicates, half-built slides and camera views go to the Trash, the text is read off each remaining image on the Mac, and everything is listed in `index.md` with times that match the transcript, including when an earlier slide came back.

## Setup

1. Open the app and allow it under System Settings → Privacy & Security → Screen Recording, then reopen it.
2. Click the camera icon in the menu bar → **Set Capture Area…** and drag the box.
3. Tick **Open at Login** so it is running whenever OpenOats starts a meeting.

## Output

Screenshots land in `<OpenOats meeting folder>/screenshots/`, or `~/Documents/MeetingShots/<date>/` when OpenOats is not recording.

## Build

`./build.sh` builds, signs with the Developer ID in the keychain, notarizes (keys in `.env`, see the script) and installs to `/Applications`. `SKIP_NOTARIZE=1` and `SKIP_INSTALL=1` skip those steps.

## Check

- `swift build && .build/debug/MeetingShots --selftest` checks change detection and the cleanup step on generated slides.
- `MeetingShots --capture <dir> <seconds> [x y w h]` runs a capture without the menu bar.
- `MeetingShots --process <dir>` reruns the cleanup step on a folder.

## Code

Four files in `Sources/MeetingShots`:

- `main.swift`: menu bar, following OpenOats, command-line modes.
- `Capture.swift`: the screen stream and the "changed, then settled" rule.
- `Processing.swift`: change detection, person outline, cleanup, `index.md`, self-check.
- `RegionPicker.swift`: the drag-a-box overlay.

The tuning numbers are at the top of `Processing.swift` and `Capture.swift`.

## Known limits

- A large presenter beside a slide with under about 120 letters of text is skipped as a camera view (`cameraTextChars`).
- Very small text can be misread in `index.md`. The image itself is still saved.
- Areas wider than 2,000 pixels are scaled down (`maxWidth`).
- The drag-a-box overlay and Open at Login have no automated check.
