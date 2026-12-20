#!/usr/bin/env python3
# perf_report.py -- reads a scripts/perflog.py capture and prints:
#   1. a timeline, one line per sample: IPC and the main traffic rates, so a
#      benchmark run stands out against idle;
#   2. for one window of samples (the busy stretch, found automatically, or
#      --from/--to in seconds from the capture start): every counter's total
#      and rate, the idle rate outside the window, and the derived figures in
#      docs/PERF_COUNTERS.md.
#
#   python scripts/perf_report.py capture.csv [--from S --to S]
#                                 [--metric NAME] [--no-timeline] [--early-shadow | --recovery]
#
# The window search marks samples whose --metric rate (default vram, VRAM read
# plus write beats) is over 4x the capture's median, and takes the longest
# run of them, so the capture needs some idle on at least one side.

import argparse
import csv
import statistics
import sys

CLK_HZ = 25_000_000
WRAP = 1 << 32

NAMES = [
    # page 0
    "cycles", "retired", "dq_empty", "dc2_held", "wb_held", "eng_maint",
    # page 1: engine cycles by class
    "eng_lookup", "eng_store", "eng_fill", "eng_push", "eng_bus", "eng_walk",
    # page 2: CPU-side beats
    "b_rom_if", "b_ram_if", "b_rom_rd", "b_ram_rd", "b_ram_wr", "b_io",
    # page 3: CPU-side request cycles
    "r_rom_if", "r_ram_if", "r_rom_rd", "r_ram_rd", "r_ram_wr", "r_io",
    # page 4
    "vram_rd_beats", "vram_rd_cyc", "vram_wr_beats", "vram_wr_cyc",
    "m_req_cyc", "m_noack_cyc",
    # page 5: vram_ddr3
    "v_hit", "v_fill", "ram_rd_line", "vrd_gen", "v_wait_dma",
    "vrd_gen_split",
    # page 6
    "walks", "ram_rd_linec", "vst_slow", "dc_flush_all",
    "ic_inv", "cpush_lines",
    # c42-c49: the CPU's stalls (perf_counters 50-57); 0 in older captures
    "br_cond", "br_cond_wrong", "br_other_wrong", "d_redir",
    "refill_cyc", "pace_hold", "ag_dep", "st_ld_wait",
    # c50-c55: VRAM read waits in vram_ddr3 (perf_counters 58-63); older
    # captures: whatever the DDR3 held there
    "vw_idle", "vw_drain", "vw_accept", "vw_beats", "vw_conflict",
    "vw_tail",
]
IDX = {n: i for i, n in enumerate(NAMES)}


def shadow_counts(g):
    # c50-c55 hold the shadow's counts (VRAM in the SDRAM) rather than
    # vram_ddr3's read waits: the four kinds of redirect are parts of c50
    return g("vw_idle") > 0 and (g("vw_drain") + g("vw_accept") + g("vw_beats") +
                                 g("vw_conflict")) <= g("vw_idle")


def load(path):
    rows = []
    with open(path, newline="") as f:
        for r in csv.DictReader(f):
            try:
                rows.append((float(r["t"]), int(r["seq"]),
                             [int(r.get("c%d" % i) or 0) for i in range(len(NAMES))]))
            except (KeyError, ValueError):
                pass              # a cut-off last line
    return rows


def deltas(rows):
    """Per-interval (t_offset, dt_clocks, [delta per counter])."""
    out = []
    t0 = rows[0][0]
    for (ta, _, a), (tb, _, b) in zip(rows, rows[1:]):
        d = [(y - x) % WRAP for x, y in zip(a, b)]
        wall = tb - ta
        # cycles is the clock: a clear or a wrap gap shows as a mismatch
        if wall > 0 and abs(d[0] / CLK_HZ - wall) > 0.25 * wall + 0.05:
            print("note: sample at %.1f s: cycles say %.2f s, wall %.2f s "
                  "(counters cleared, frozen, or a gap over 171 s)"
                  % (tb - t0, d[0] / CLK_HZ, wall), file=sys.stderr)
        out.append((tb - t0, d))
    return out


def metric(d, name):
    if name == "vram":
        return d[IDX["vram_rd_beats"]] + d[IDX["vram_wr_beats"]]
    return d[IDX[name]]


def rate(d, name):
    return metric(d, name) * CLK_HZ / d[0] if d[0] else 0.0


def timeline(ds):
    print("   t(s)   IPC  retired/s  vram_rd/s  vram_wr/s  ram_if/s"
          "   io/s  v_fill/s")
    for t, d in ds:
        if not d[0]:
            print("%7.1f   (frozen)" % t)
            continue
        s = d[0] / CLK_HZ
        print("%7.1f %5.3f %10.0f %10.0f %10.0f %9.0f %6.0f %9.0f" % (
            t, d[1] / d[0], d[1] / s, d[IDX["vram_rd_beats"]] / s,
            d[IDX["vram_wr_beats"]] / s, d[IDX["b_ram_if"]] / s,
            d[IDX["b_io"]] / s, d[IDX["v_fill"]] / s))


def find_window(ds, name):
    rates = [rate(d, name) for _, d in ds]
    med = statistics.median(rates)
    thresh = max(4 * med, 1.0)
    # a benchmark has quiet phases: bridge gaps of up to GAP low samples
    GAP = 3
    best, cur, low = (0, 0), None, 0
    for i, r in enumerate(rates):
        if r > thresh:
            cur = (cur[0], i + 1) if cur else (i, i + 1)
            low = 0
            if cur[1] - cur[0] > best[1] - best[0]:
                best = cur
        elif cur:
            low += 1
            if low > GAP:
                cur, low = None, 0
    return best


def report(ds, lo, hi, early_shadow=False, recovery=False):
    win = [d for _, d in ds[lo:hi]]
    out = [d for _, d in ds[:lo] + ds[hi:] if d[0]]
    tot = [sum(c) for c in zip(*win)]
    otot = [sum(c) for c in zip(*out)] if out else None
    secs = tot[0] / CLK_HZ
    print("\nwindow: samples ending %.1f s to %.1f s, %.2f s of machine time"
          % (ds[lo][0], ds[hi - 1][0], secs))
    if otot:
        print("idle:   %.2f s outside the window" % (otot[0] / CLK_HZ))
    print("\n%-16s %14s %14s %14s" % ("counter", "window total", "window /s",
                                     "idle /s"))
    names = NAMES.copy()
    if recovery:
        names[34] = "push_gap_read"
        names[50:56] = ["shadow_load", "ag_restart", "empty_shadow", "empty_other",
                        "empty_dec", "no_words"]
    elif early_shadow:
        names[34] = "push_gap_read"
        names[50:56] = ["cond_sh_hit", "ag_target", "ag_operands", "ag_both",
                        "dc2_both", "line_wr_wait"]
    for i, n in enumerate(names):
        idle = "%14.0f" % (otot[i] * CLK_HZ / otot[0]) if otot else ""
        print("%-16s %14d %14.0f %s" % (n, tot[i], tot[i] / secs, idle))

    def g(n):
        return tot[IDX[n]]
    cyc = g("cycles")
    eng = sum(g(n) for n in ("eng_lookup", "eng_store", "eng_fill",
                             "eng_push", "eng_bus", "eng_walk", "eng_maint"))
    print("\nderived (window)")
    print("  IPC                      %.4f" % (g("retired") / cyc))
    print("  engine idle cycles       %d (%.1f%%)" % (cyc - eng,
                                                    100 * (cyc - eng) / cyc))
    print("  I-cache misses (ROM/RAM) %d / %d" % (g("b_rom_if") // 4,
                                                  g("b_ram_if") // 4))
    vr = g("vram_rd_beats")
    print("  VRAM hits+fills vs reads %d vs %d" % (g("v_hit") + g("v_fill"),
                                                   vr))
    print("  VRAM reads general (split)         %d (%d)" % (
        g("vrd_gen"), g("vrd_gen_split")))
    print("  VRAM stores                        %d" % g("vst_slow"))
    # (slots 32 and 37: RAM data line reads, beats and request cycles;
    # 41479fa counted CIOUT beats there, older captures frame buffer
    # counts)
    lb, lc = g("ram_rd_line"), g("ram_rd_linec")
    sb, sc = g("b_ram_rd") - lb, g("r_ram_rd") - lc
    print("  RAM data line fills / single reads %d / %d" % (lb // 4, sb))
    if lb:
        print("  RAM line read cycles / beat        %.2f" % (lc / lb))
    if sb:
        print("  RAM single read cycles / read      %.2f" % (sc / sb))
    if vr:
        print("  VRAM read cycles / beat  %.2f" % (g("vram_rd_cyc") / vr))
    if vr and g("v_fill") and not (early_shadow or recovery) and not shadow_counts(g):
        f = g("v_fill")
        print("  VRAM read waits in vram_ddr3, clocks per fill: idle %.1f "
              "(queued write to the line %.1f), write drain %.1f, DDR3 accept "
              "%.1f, data beats %.1f (another line's tail %.1f), scanline DMA %.1f"
              % (g("vw_idle") / f, g("vw_conflict") / f, g("vw_drain") / f,
                 g("vw_accept") / f, g("vw_beats") / f, g("vw_tail") / f,
                 g("v_wait_dma") / f))
    vw = g("vram_wr_beats")
    if vw:
        print("  VRAM write cycles / beat %.2f" % (g("vram_wr_cyc") / vw))
    # (since the next-line prefetch, a read acked by a prefetch's fill
    # beat counts as neither a hit nor a fill, so hits+fills can fall short)
    w = g("walks")
    print("  table walks %d, CINVA/CPUSHA DC %d, I-cache CINV/CPUSH %d, "
          "CPUSH lines %d"
          % (w, g("dc_flush_all"), g("ic_inv"), g("cpush_lines")))
    if w:
        print("  cycles / table walk      %.1f" % (g("eng_walk") / w))
    bc = g("br_cond")
    if bc or g("refill_cyc"):
        rd = g("br_cond_wrong") + g("br_other_wrong") + g("d_redir")
        print("  conditional branches %d, guessed wrong %d (%.1f%%); other wrong %d; "
              "decoder redirects %d" % (bc, g("br_cond_wrong"),
              100 * g("br_cond_wrong") / bc if bc else 0, g("br_other_wrong"), g("d_redir")))
        print("  per 1000 instructions: conditional %.1f, wrong guesses %.1f, decoder redirects %.1f"
              % tuple(1000 * x / max(g("retired"), 1) for x in
                      (bc, g("br_cond_wrong") + g("br_other_wrong"), g("d_redir"))))
        if rd:
            print("  refill clocks (incl. exceptions) / (wrong guesses + decoder redirects) %.1f"
                  % (g("refill_cyc") / rd))
        print("  share of clocks: refill %.1f%%, pacer hold %.1f%%, AG register wait %.1f%%, "
              "load behind store %.1f%%" % tuple(100 * g(n) / cyc for n in
              ("refill_cyc", "pace_hold", "ag_dep", "st_ld_wait")))
    # c50-c55 with VRAM in the SDRAM (no VRAM fills from vram_ddr3): what a
    # wrong guess's redirect found in the fetch's shadow (perf_counters 58-63)
    sr = g("vw_idle")
    if recovery:
        loads, restarts, shadow, other, dec, empty = tot[50:56]
        total = shadow + other + dec
        print("  shadow loads %d, AG restarts %d (%.3f per 100 clocks)" %
              (loads, restarts, 100 * restarts / cyc))
        print("  AG ready without a uop through first decode: %.3f%% of clocks "
              "(shadow %.3f%%, other backend %.3f%%, decoder %.3f%%)" %
              tuple(100 * x / cyc for x in (total, shadow, other, dec)))
        if empty > total:
            print("  check recovery counter layout or window edges (no_words exceeds empty slots)")
        else:
            print("  of these slots, no queued words: %d, words present: %d" %
                  (empty, total - empty))
    elif early_shadow:
        hits, target, operands, ag, dc2, waits = tot[50:56]
        if not (ag <= min(target, operands) and max(target, operands, dc2) <= hits
                and target + operands - ag <= hits and hits <= g("br_cond_wrong")):
            print("  check counter layout or window edges (snapshot words sample different clocks)")
        if hits:
            print("  conditional shadow hits %d: AG target %.2f%%, operands %.2f%%, "
                  "both %.2f%%; DC2 both %.2f%%" %
                  (hits, 100 * target / hits, 100 * operands / hits, 100 * ag / hits, 100 * dc2 / hits))
        print("  RAM line write waits after TS: %d clocks (%.4f%% of clocks)" %
              (waits, 100 * waits / cyc))
        print("  pushes followed by two idle clocks then a RAM line read: %d "
              "(%.4f%% of clocks in gaps)" % (tot[34], 200 * tot[34] / cyc))
    elif shadow_counts(g):
        found, way, que, none = (g(n) for n in
                                 ("vw_drain", "vw_accept", "vw_beats", "vw_conflict"))
        other = sr - found - way - que - none
        print("  wrong-guess redirects %d: found in the shadow %.1f%%; not found: on its "
              "way %.1f%%, request waiting %.1f%%, nothing held %.1f%%, other paths held "
              "%.1f%%; shadow chunks dropped in F1 %d"
              % ((sr,) + tuple(100 * x / sr for x in (found, way, que, none, other)) +
                 (g("vw_tail"),)))
        # (only a Bcc/DBcc asks for its other path: the other wrong guesses,
        # jumps and returns, are among the ones not found)
        if g("br_cond_wrong"):
            print("  conditional wrong guesses whose path the shadow held %.1f%%"
                  % (100 * found / g("br_cond_wrong")))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("csv")
    ap.add_argument("--from", dest="t_from", type=float)
    ap.add_argument("--to", dest="t_to", type=float)
    ap.add_argument("--metric", default="vram",
                    help="window search rate: vram or a counter name")
    ap.add_argument("--no-timeline", action="store_true")
    layout = ap.add_mutually_exclusive_group()
    layout.add_argument("--early-shadow", action="store_true", help="A95 early shadow and RAM writes")
    layout.add_argument("--recovery", action="store_true", help="A96 SDRAM redirect recovery")
    a = ap.parse_args()

    rows = load(a.csv)
    if len(rows) < 3:
        sys.exit("need at least 3 samples")
    ds = deltas(rows)
    if not a.no_timeline:
        timeline(ds)
    if a.t_from is not None or a.t_to is not None:
        tf = a.t_from if a.t_from is not None else 0.0
        tt = a.t_to if a.t_to is not None else ds[-1][0]
        idx = [i for i, (t, _) in enumerate(ds) if tf < t <= tt]
        if not idx:
            sys.exit("no samples in that window")
        lo, hi = idx[0], idx[-1] + 1
    else:
        lo, hi = find_window(ds, a.metric)
        if hi == lo:
            print("\nno busy stretch found (all idle?); give --from/--to")
            return
    report(ds, lo, hi, a.early_shadow, a.recovery)


if __name__ == "__main__":
    main()
