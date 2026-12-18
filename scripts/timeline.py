#!/usr/bin/env python3
"""One line per request of a run: who decided, where the time went, how it ended and why.

    scripts/timeline.py runs/2026-12-18T14-00-00Z     # one run folder
    scripts/timeline.py runs                           # the newest run in it

Every number is ms since the talk key came up (the last sound hands-free, the submit when typed).
It reads the `timeline` events only: they hold times and tokens, never what was said.
"""
import json
import sys
from pathlib import Path


def events(folder: Path):
    path = folder / "events.jsonl"
    if not path.exists():  # the runs root: take its newest run
        runs = sorted(p for p in folder.iterdir() if (p / "events.jsonl").exists()) if folder.is_dir() else []
        if not runs:
            sys.exit(f"no events.jsonl in {folder}")
        path = runs[-1] / "events.jsonl"
    print(f"# {path.parent.name}", file=sys.stderr)
    with path.open() as lines:
        for line in lines:
            try:
                event = json.loads(line)
            except ValueError:
                continue  # a line cut short by a crash
            if event.get("kind") == "timeline":
                yield event.get("data") or {}


def ms(value):
    return "-" if value is None else str(int(value))


def line(n: int, d: dict) -> str:
    g = d.get
    parts = [
        f"#{n}",
        g("source") or "?",
        f"tier={g('tier') or '-'}",
        f"heard={ms(g('heard_ms'))}",
        f"final={ms(g('speech_final_ms'))}",
        f"walk={ms(g('walk_start_ms'))}-{ms(g('walk_end_ms'))}",
        f"decide={ms(g('decision_start_ms'))}/{ms(g('decision_first_byte_ms'))}/{ms(g('decision_end_ms'))}",
        f"action={ms(g('first_action_ms'))}",
        f"change={ms(g('first_change_ms'))}" + (f"({g('change_by')})" if g("change_by") else ""),
        f"end={ms(g('request_end_ms'))}",
        f"steps={ms(g('steps'))}",
        (g("end") or "?").replace(" ", "_") + (" dry" if g("dry_run") else ""),
    ]
    if g("why"):
        parts.append(f"why={g('why')}")
    return "  ".join(parts)


def main() -> None:
    if len(sys.argv) != 2 or sys.argv[1] in ("-h", "--help"):
        sys.exit(__doc__)
    count = 0
    for count, data in enumerate(events(Path(sys.argv[1])), 1):
        print(line(count, data))
    if count == 0:
        print("no timeline events: the run is from a build before the speed meter, or had no request", file=sys.stderr)


if __name__ == "__main__":
    main()
