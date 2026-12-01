# MeetingShots

A Mac menu bar app that saves a screenshot of one area of the screen whenever it changes during a meeting, so AI agents get the slides, charts and shared screens as context. Built to run next to [OpenOats](https://github.com/yazinsai/OpenOats).

- **Starts and stops with OpenOats.** It watches `~/Library/Application Support/OpenOats/Meetings` and captures while a meeting's `meeting.json` says `recording`. Manual start and stop are in the menu.
- **Only the area you pick.** "Set Capture Area…" lets you drag a box, so faces and other noise stay out.
- **Cheap while the call runs.** macOS only hands over a frame when the area changes, at most once a second. A screenshot is saved once the picture holds still for 1.2 seconds.
- **Cleanup when the call ends.** Duplicates and half-built slides go to the Trash, the text is read off each remaining image on the Mac, and everything is listed in `index.md` with times that match the transcript.

Screenshots land in `<OpenOats meeting folder>/screenshots/`, or `~/Documents/MeetingShots/<date>/` when OpenOats is not recording.

## Build

`./build.sh` builds, signs with the Developer ID in the keychain, notarizes (keys in `.env`, see the script) and installs to `/Applications`. `SKIP_NOTARIZE=1` and `SKIP_INSTALL=1` skip those steps.

## Check

- `swift build && .build/debug/MeetingShots --selftest` checks change detection and the cleanup step on generated slides.
- `MeetingShots --capture <dir> <seconds> [x y w h]` runs a capture without the menu bar.
- `MeetingShots --process <dir>` reruns the cleanup step on a folder.

The tuning numbers are at the top of `Sources/MeetingShots/Processing.swift` and `Capture.swift`.
