#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Elle Ball
"""Compare two runs of the timing suite, row by row, in CPU cycles.

Usage:
  compare_timing.py <reference.jsonl> <candidate.jsonl> [--all]

Cycles per unit = (ticks[0] - ticks[1]) / K x (25 MHz / 783.36 kHz) /
units, as in results/lc475_core/README.md. Rows that trapped or have no
units print as "-". A row is flagged (<<) when the two differ by more than
0.6 cycles and 12%; --all prints every row. Both runs must be of the same
disk (rows are paired by position and checked by name and mode).
"""
import json
import sys

CYC_PER_TICK = 25e6 / 783360


def load(path):
    with open(path) as f:
        return [json.loads(ln) for ln in f if ln.strip()]


def cycles(r):
    if r.get("vec") or not r.get("units"):
        return None
    return (r["ticks"][0] - r["ticks"][1]) / r["K"] * CYC_PER_TICK / r["units"]


def fmt(v):
    return "     -" if v is None else f"{v:6.2f}"


def main() -> int:
    args = [a for a in sys.argv[1:] if a != "--all"]
    if len(args) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    ref, cand = load(args[0]), load(args[1])
    env = {k: (ref[0][k], cand[0].get(k)) for k in ref[0]
           if ref[0][k] != cand[0].get(k)}
    print("ENV differs:", env or "no")
    print("mode    ref   cand   UM  test")
    flagged = 0
    for a, b in zip(ref[1:], cand[1:]):
        if (a["name"], a["mode"]) != (b["name"], b["mode"]):
            sys.exit(f"row mismatch: {a['name']} / {b['name']}")
        x, y = cycles(a), cycles(b)
        far = x is None or y is None or abs(x - y) > max(0.6, 0.12 * x)
        note = " <<" if far else ""
        if a.get("vec") != b.get("vec"):
            note += f" vec {a.get('vec')}/{b.get('vec')}"
        flagged += bool(note)
        if note or "--all" in sys.argv:
            print(f"{a['mode']:3s} {fmt(x)} {fmt(y)} {a.get('um'):4} "
                  f"{a['name']}{note}")
    print(f"{flagged} of {len(ref) - 1} rows flagged")
    return 0


if __name__ == "__main__":
    sys.exit(main())
