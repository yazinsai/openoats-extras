#!/usr/bin/env python3
"""A made-up call written into a stand-in OpenOats meeting folder in real time, for testing the Call Assistant.

    scripts/fake-meeting.py [meetings-dir] [--lead-in SECONDS] [--script FILE --brief FILE]
    scripts/fake-meeting.py --score <meeting-dir> <output of OpenOatsExtras --assist>
    scripts/fake-meeting.py --turns <teleprompter script.md>     (prints it as You turns for --script)
    scripts/fake-meeting.py --score-prompt <meeting-dir> <output of OpenOatsExtras --prompt>

The default is a made-up sales call. --script plays your own: one "Name: text" line per turn, where "You" is the mic and
every other name is the far side (each gets its own voice), "(pause N)" for N seconds of silence, and "#" for comments.
--brief is copied to fake-brief.md in its place.

Makes <meetings-dir>/<now>-fake-call/ with meeting.json (state: recording), then appends both voices to mic.pcm ("You")
and system.pcm ("Them") as raw 16 kHz mono Int16, 50 ms at a time, the way OpenOats does. At the end the state becomes
"done". The brief is written to <meetings-dir>/fake-brief.md. Audio is made with `say -o` and never played.
When each turn's speech starts and ends is logged to fake-turns.tsv; --score times the assistant's output against it.
"""
import json, os, re, subprocess, sys, tempfile, time, unicodedata, wave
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
MORE_VOICES = ["Moira", "Karen", "Tessa", "Daniel"]  # for the far side's names in a --script file, in order of first turn
RATE, CHUNK, GAP = 16000, 800, 0.7  # samples per second, samples per 50 ms chunk, seconds between turns


def speech(text, voice, tmp):
    aiff, wav = os.path.join(tmp, "s.aiff"), os.path.join(tmp, "s.wav")
    subprocess.run(["say", "-v", voice, "-o", aiff, text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", aiff, wav], check=True)
    with wave.open(wav) as w:
        return w.readframes(w.getnframes())


def read_script(path):
    """(speaker, text) turns, with speaker "pause" and the seconds as text for a silence. Names other than You get voices."""
    turns = []
    for row in open(path):
        row = row.strip()
        if not row or row.startswith("#"):
            continue
        if m := re.fullmatch(r"\(pause ([\d.]+)\)", row):
            turns.append(("pause", m[1]))
            continue
        name, text = (x.strip() for x in row.split(":", 1))
        if name.lower() == "you":
            name = "you"
        elif name not in VOICE:
            VOICE[name] = MORE_VOICES[(len(VOICE) - 2) % len(MORE_VOICES)]
        turns.append((name, text))
    return turns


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


def as_turns(path):
    """A teleprompter script as "You:" turns, one per line with words, cues and headings dropped, pauses kept as silence."""
    for row in open(path):
        row = row.strip()
        if row.startswith("#") or set(row) <= set("-"):
            continue
        pauses = len(re.findall(r"\[pause\]", row)) + 2 * len(re.findall(r"\[long pause[^\]]*\]", row))
        text = " ".join(re.sub(r"\[[^\]]*\]|\*\*|`", " ", row).split())
        if re.search(r"\w", text):
            print(f"You: {text}")
        if pauses:
            print(f"(pause {pauses})")


def score_prompt(meeting, output):
    """Checks each move of the teleprompter's place against the turn being spoken, and how far it trails the word it moved past.

    A move is right when the word it moved past was said in the turn being spoken or the one before. The delay is from when
    that word was said (spread evenly over its turn's audio) to the move."""
    plain = lambda x: unicodedata.normalize("NFKD", x).encode("ascii", "ignore").decode().lower()
    words = lambda text: [w for w in (re.sub(r"[^\w]", "", plain(x)) for x in text.split()) if w]
    # A move that ends a folded passage glided past it: the word it moved past was said earlier, on purpose.
    ranges = {m[1]: (int(m[2]), int(m[3])) for m in (re.match(r"passage (p\d+) words (\d+)-(\d+)", l) for l in open(output)) if m}
    folded = {ranges[m[1]] for m in (re.search(r" fold (p\d+):", l) for l in open(output)) if m}
    lines = open(output).read().splitlines()
    t0 = float(re.search(r"started ([\d.]+)", "\n".join(lines)).group(1))
    spoken = {}
    for row in open(os.path.join(meeting, "fake-turns.tsv")):
        at, n, edge, speaker, text = row.rstrip("\n").split("\t")[:5]
        if speaker == "you":
            spoken.setdefault(int(n), {"text": words(text)})[edge] = float(at)
    order = sorted(spoken.values(), key=lambda t: t["start"])
    delays, wrong = [], []
    for line in lines:
        m = re.match(r"\s*([\d.]+) move (\d+) -> (\d+) by (\w+).*after \"(.*)\"", line)
        if not m:
            continue
        at, by, after = t0 + float(m[1]), m[4], m[5].split()
        if any(int(m[2]) <= a and b <= int(m[3]) for a, b in folded):
            print("glided past a fold:", line.strip())
            continue
        recent = [t for t in order if t["start"] <= at][-2:]
        # Where in the last two turns the move's last words were said (up to 3 in a row, so "is" or "a" lands on the right one).
        tail = after[-3:]
        when = [t["start"] + (i + 1) / len(t["text"]) * (t["end"] - t["start"]) for t in recent for i in range(len(t["text"]))
                if t["text"][max(0, i - len(tail) + 1):i + 1] == tail[-(i + 1):]]
        if by == "voice" and not when:
            wrong.append(line.strip())
        elif by == "voice":
            before = [w for w in when if w <= at + 0.5]
            delays.append(at - (max(before) if before else min(when)))
        else:
            print("check by hand:", line.strip(), "| speaking:", " ".join(recent[-1]["text"]) if recent else "-")
    pick = lambda xs, p: sorted(xs)[min(len(xs) - 1, round((len(xs) - 1) * p))]
    if delays:
        print(f"voice moves: {len(delays) + len(wrong)}, delay behind the word p50={pick(delays, .5):.2f}s p90={pick(delays, .9):.2f}s max={max(delays):.2f}s")
    print(f"moves past a word not in the turn being spoken: {len(wrong)}")
    for line in wrong:
        print("  ", line)


def main():
    args = sys.argv[1:]
    if args[:1] == ["--score"]:
        return score(args[1], args[2])
    if args[:1] == ["--turns"]:
        return as_turns(args[1])
    if args[:1] == ["--score-prompt"]:
        return score_prompt(args[1], args[2])
    flag = lambda name: args[args.index(name) + 1] if name in args else None
    lead_in = float(flag("--lead-in") or 5)
    script = read_script(flag("--script")) if flag("--script") else SCRIPT
    brief = open(flag("--brief")).read() if flag("--brief") else BRIEF
    root = args[0] if args and not args[0].startswith("--") else os.path.join(tempfile.gettempdir(), "openoats-extras-fake")
    meeting = os.path.join(root, datetime.now().strftime("%Y-%m-%d-%H%M%S") + "-fake-call")
    os.makedirs(meeting)
    with open(os.path.join(root, "fake-brief.md"), "w") as f:
        f.write(brief)
    state = {"state": "recording", "startedAt": datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")}
    with open(os.path.join(meeting, "meeting.json"), "w") as f:
        json.dump(state, f)

    # Lay out both tracks on one timeline: each turn on its speaker's track, silence on the other.
    silence = lambda seconds: b"\0\0" * int(seconds * RATE)
    tracks = {"you": bytearray(silence(lead_in)), "them": bytearray(silence(lead_in))}
    turns = []  # (byte where speech starts, byte where it ends, speaker, text)
    with tempfile.TemporaryDirectory() as tmp:
        for name, text in script:
            if name == "pause":
                for who in tracks:
                    tracks[who] += silence(float(text))
                continue
            speaker = "you" if name == "you" else "them"  # everyone on the far side shares one track
            voice = speech(text, VOICE[name], tmp)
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
