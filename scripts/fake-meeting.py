#!/usr/bin/env python3
"""A made-up sales call written into a stand-in OpenOats meeting folder in real time, for testing the Call Assistant.

    scripts/fake-meeting.py [meetings-dir] [--lead-in SECONDS]
    scripts/fake-meeting.py --score <meeting-dir> <output of OpenOatsExtras --assist>

Makes <meetings-dir>/<now>-fake-call/ with meeting.json (state: recording), then appends both voices to mic.pcm ("You")
and system.pcm ("Them") as raw 16 kHz mono Int16, 50 ms at a time, the way OpenOats does. At the end the state becomes
"done". The brief is written to <meetings-dir>/fake-brief.md. Audio is made with `say -o` and never played.
When each turn's speech starts and ends is logged to fake-turns.tsv; --score times the assistant's output against it.
"""
import json, os, re, subprocess, sys, tempfile, time, wave
from datetime import datetime, timezone

BRIEF = """# Call: Dana Reyes, ops lead at Northwind Bakeries (12 shops)

Background: I sell Ledgerly, which matches supplier invoices to deliveries and flags short shipments. Dana reconciles \
invoices by hand in spreadsheets. They use QuickBooks Online. Our price is $49 per shop per month; the 3-month pilot is $400 flat.

Expected objection: "we already have QuickBooks". My line: Ledgerly feeds QuickBooks, it doesn't replace it; matching \
happens before anything is posted.

Goal: a signed pilot for 3 shops starting next month.

- [ ] Confirm budget range for the pilot
- [ ] Get a pilot start date
- [ ] Find out who signs off on new software
"""

# (speaker, text): "you" is the seller on the mic, "them" is the prospect on the far side.
SCRIPT = [
    ("you", "Hi Dana, thanks for making time today. How are things at Northwind?"),
    ("them", "Busy. We just opened our twelfth shop, so invoices are piling up."),
    ("you", "Congratulations. How do you handle supplier invoices right now?"),
    ("them", "Honestly, it's spreadsheets. Two people spend most of Monday matching invoices to delivery notes."),
    ("them", "Last month we paid for forty crates of flour that never arrived."),
    ("you", "That's exactly the kind of thing Ledgerly catches. It matches every invoice to the delivery before you pay."),
    ("them", "We already use QuickBooks though. Why would we need another tool?"),
    ("you", "Good question. Ledgerly feeds QuickBooks, it doesn't replace it."),
    ("them", "Okay. And how long does it take to set up?"),
    ("you", "Most teams are live in about a week."),
    ("them", "Maybe. We'd probably want to try it somewhere small first."),
    ("them", "What would something like that cost us?"),
    ("you", "The pilot is four hundred dollars flat for three months."),
    ("them", "That sounds reasonable, but I'm not the one who signs off on new software."),
    ("you", "Who else would be part of that decision?"),
    ("them", "Our finance director, Priya. She's careful with anything that touches the books."),
    ("them", "Also, does it work with our flour supplier? They send invoices as paper scans."),
    ("you", "Yes, it reads scanned invoices too."),
    ("them", "Good. Timing wise, March is our slow month, so that could work."),
    ("you", "Great. Shall we pick three shops for the pilot?"),
    ("them", "Let me check with Priya first and get back to you."),
]
VOICE = {"you": "Samantha", "them": "Daniel"}
RATE, CHUNK, GAP = 16000, 800, 0.7  # samples per second, samples per 50 ms chunk, seconds between turns


def speech(text, voice, tmp):
    aiff, wav = os.path.join(tmp, "s.aiff"), os.path.join(tmp, "s.wav")
    subprocess.run(["say", "-v", voice, "-o", aiff, text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", aiff, wav], check=True)
    with wave.open(wav) as w:
        return w.readframes(w.getnframes())


def score(meeting, output):
    """Seconds from each turn's speech to its first words, its final line, and the cards that took that line in (p50/p90)."""
    lines = open(output).read().splitlines()
    t0 = float(re.search(r"started ([\d.]+)", "\n".join(lines)).group(1))
    events = [(t0 + float(m[1]), m[2], m[3]) for m in (re.match(r"\s*([\d.]+) (You|Them)( [~=])", l) for l in lines) if m]
    # A cards line says how long after each line it took in it arrived: "..., 2.9/1.2s after the lines)".
    replies = [(t0 + float(m[1]), [float(x) for x in m[2].split("/")])
               for m in (re.match(r"\s*([\d.]+) cards in .*?, ([\d./]+)s after the lines", l) for l in lines) if m]
    turns = {}
    for row in open(os.path.join(meeting, "fake-turns.tsv")):
        at, n, edge, speaker = row.split("\t")[:4]
        turns.setdefault(int(n), {"who": "You" if speaker == "you" else "Them"})[edge] = float(at)
    first, final, cards = [], [], []
    for t in turns.values():
        words = next((at for at, who, kind in events if who == t["who"] and kind == " ~" and at >= t["start"]), None)
        line = next((at for at, who, kind in events if who == t["who"] and kind == " =" and at >= t["end"] - 0.3), None)
        card = next((at for at, since in replies if line and any(abs(at - s - line) < 0.08 for s in since)), None)
        for xs, at, since in ((first, words, t["start"]), (final, line, t["end"]), (cards, card, t["end"])):
            if at: xs.append(at - since)
    pick = lambda xs, p: sorted(xs)[min(len(xs) - 1, round((len(xs) - 1) * p))]
    for name, xs in (("speech start -> first words", first), ("speech end -> final line", final), ("speech end -> cards", cards)):
        print(f"{name:28s} n={len(xs):<3d} p50={pick(xs, .5):.2f} p90={pick(xs, .9):.2f}" if xs else f"{name:28s} n=0")


def main():
    args = sys.argv[1:]
    if args[:1] == ["--score"]:
        return score(args[1], args[2])
    lead_in = float(args[args.index("--lead-in") + 1]) if "--lead-in" in args else 5
    root = args[0] if args and not args[0].startswith("--") else os.path.join(tempfile.gettempdir(), "openoats-extras-fake")
    meeting = os.path.join(root, datetime.now().strftime("%Y-%m-%d-%H%M%S") + "-fake-call")
    os.makedirs(meeting)
    with open(os.path.join(root, "fake-brief.md"), "w") as f:
        f.write(BRIEF)
    state = {"state": "recording", "startedAt": datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")}
    with open(os.path.join(meeting, "meeting.json"), "w") as f:
        json.dump(state, f)

    # Lay out both tracks on one timeline: each turn on its speaker's track, silence on the other.
    silence = lambda seconds: b"\0\0" * int(seconds * RATE)
    tracks = {"you": bytearray(silence(lead_in)), "them": bytearray(silence(lead_in))}
    turns = []  # (byte where speech starts, byte where it ends, speaker, text)
    with tempfile.TemporaryDirectory() as tmp:
        for speaker, text in SCRIPT:
            voice = speech(text, VOICE[speaker], tmp)
            turns.append((len(tracks["you"]), len(tracks["you"]) + len(voice), speaker, text))
            audio = voice + silence(GAP)
            for who in tracks:
                tracks[who] += audio if who == speaker else b"\0" * len(audio)
    for who in tracks:
        tracks[who] += silence(3)
    print(meeting, flush=True)
    print(f"{len(tracks['you']) / 2 / RATE:.0f} s of audio, speaking starts after {lead_in:.0f} s", file=sys.stderr, flush=True)

    # Logs when each turn's first and last audio is appended (Unix time), to time the assistant against.
    log = open(os.path.join(meeting, "fake-turns.tsv"), "w")
    files = {who: open(os.path.join(meeting, name), "ab") for who, name in (("you", "mic.pcm"), ("them", "system.pcm"))}
    start, step = time.monotonic(), CHUNK * 2
    for i in range(0, len(tracks["you"]), step):
        for who, f in files.items():
            f.write(tracks[who][i:i + step])
            f.flush()
        for n, (a, b, speaker, text) in enumerate(turns):
            for edge, at in (("start", a), ("end", b)):
                if i <= at < i + step:
                    log.write(f"{time.time():.3f}\t{n}\t{edge}\t{speaker}\t{text}\n")
                    log.flush()
        time.sleep(max(0, start + (i // step + 1) * CHUNK / RATE - time.monotonic()))
    for f in files.values():
        f.close()
    state["state"] = "done"
    with open(os.path.join(meeting, "meeting.json"), "w") as f:
        json.dump(state, f)


if __name__ == "__main__":
    main()
