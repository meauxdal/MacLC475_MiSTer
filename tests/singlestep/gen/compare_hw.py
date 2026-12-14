#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Elle Ball
"""Diff two runs of the hw probe suite (supervisor_bench/hw_bench_main.c).

Usage:
  compare_hw.py <reference.jsonl> <candidate.jsonl>

Rows are paired by (name, dev, base). For each pair only the fields that
differ are printed; list fields show "[index] ref/cand" for the entries
that differ, using the row's register "idx" list where it has one. MAP rows
are merged runs of all-fault 16 MB rows, so a different "n" or a row found
in only one run is a map difference, not a missing result.
"""
import json
import sys


def load(path):
    with open(path) as f:
        return [json.loads(ln) for ln in f if ln.strip()]


def key(r):
    return (r["name"], r.get("dev"), r.get("base"))


def show(r):
    base = f" {r['base']:#010x}" if "base" in r else ""
    return f"{r['name']} {r.get('dev', '')}{base}".rstrip()


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    ref, cand = load(sys.argv[1]), load(sys.argv[2])
    cmap = {key(r): r for r in cand}
    rkeys = {key(r) for r in ref}
    for a in ref:
        b = cmap.get(key(a))
        if b is None:
            print("only in reference:", json.dumps(a)[:200])
            continue
        lines = []
        for k, x in a.items():
            y = b.get(k)
            if x == y:
                continue
            if isinstance(x, list) and isinstance(y, list) and len(x) == len(y):
                idx = a.get("idx") or list(range(len(x)))
                diffs = [f"[{idx[i] if i < len(idx) else i}] {x[i]}/{y[i]}"
                         for i in range(len(x)) if x[i] != y[i]]
                lines.append(f"{k}: " + ", ".join(diffs))
            else:
                lines.append(f"{k}: {x} / {y}")
        if lines:
            print(show(a))
            for ln in lines:
                print("   " + ln)
    for b in cand:
        if key(b) not in rkeys:
            print("only in candidate:", json.dumps(b)[:200])
    return 0


if __name__ == "__main__":
    sys.exit(main())
