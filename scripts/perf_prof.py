#!/usr/bin/env python3
# perf_prof.py -- the code sampler's profile from a scripts/perflog.py capture.
#
#   python scripts/perf_prof.py capture.csv [--from S --to S] [--top N]
#
# A core built with ap68040 PROF writes four samples to every perf snapshot:
# {PC, operation word, the word after it} of the first instruction the
# decoder started after a tick (one tick in 65,535 clocks, about 381 a
# second at 25 MHz).  perflog.py prints them as "P,t,seq,s0,s1,s2,s3" lines.
# This script takes the samples of new snapshots (each seq once) in the
# window --from/--to (seconds from the capture's first row; default all),
# and prints the PCs by share of samples, with their words, then the same
# grouped into runs of nearby PCs (the loops), sorted by address.  The
# report from perf_report.py gives each test's time window.
import argparse
import collections
import sys


def load(path):
    t0 = None
    samples = []            # (t, pc, op, nxt)
    seen = set()
    with open(path, newline="") as f:
        for line in f:
            p = line.strip().split(",")
            if not p:
                continue
            if p[0] != "P":
                try:
                    t = float(p[0])
                    if t0 is None:
                        t0 = t
                except ValueError:
                    pass
                continue
            if len(p) < 7:
                continue
            t, seq = float(p[1]), int(p[2])
            if t0 is None:
                t0 = t
            if seq in seen:
                continue
            seen.add(seq)
            for s in p[3:7]:
                v = int(s, 16)
                pc, op, nxt = v >> 32, (v >> 16) & 0xFFFF, v & 0xFFFF
                if pc == 0 and op == 0:
                    continue
                samples.append((t - t0, pc, op, nxt))
    return samples


def report(samples, top):
    n = len(samples)
    print("%d samples" % n)
    if not n:
        return
    c = collections.Counter((pc, op, nxt) for _, pc, op, nxt in samples)
    print("\n  share   count  PC        op   next")
    for (pc, op, nxt), k in c.most_common(top):
        print("  %5.1f%%  %5d  %08X  %04X %04X" % (100.0 * k / n, k, pc, op, nxt))
    # runs of PCs no more than 64 bytes apart: the loops
    pcs = sorted(set(pc for pc, _, _ in c))
    runs, cur = [], [pcs[0]]
    for a in pcs[1:]:
        if a - cur[-1] <= 64:
            cur.append(a)
        else:
            runs.append(cur)
            cur = [a]
    runs.append(cur)
    byrun = []
    for r in runs:
        k = sum(v for (pc, _, _), v in c.items() if r[0] <= pc <= r[-1])
        byrun.append((k, r))
    byrun.sort(reverse=True)
    print("\nruns of code (PCs within 64 bytes), by share:")
    for k, r in byrun[:8]:
        print("\n  %5.1f%%  %08X-%08X" % (100.0 * k / n, r[0], r[-1]))
        for (pc, op, nxt), v in sorted(c.items()):
            if r[0] <= pc <= r[-1]:
                print("          %08X  %04X %04X  %5.1f%%" % (pc, op, nxt, 100.0 * v / n))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("csv")
    ap.add_argument("--from", dest="t_from", type=float, default=None)
    ap.add_argument("--to", dest="t_to", type=float, default=None)
    ap.add_argument("--top", type=int, default=30)
    a = ap.parse_args()
    s = load(a.csv)
    if a.t_from is not None:
        s = [x for x in s if x[0] >= a.t_from]
    if a.t_to is not None:
        s = [x for x in s if x[0] <= a.t_to]
    if not s:
        print("no sampler lines in the window (a core without PROF, or an old perflog.py?)")
        sys.exit(1)
    print("window %.1f-%.1f s" % (s[0][0], s[-1][0]))
    report(s, a.top)


if __name__ == "__main__":
    main()
