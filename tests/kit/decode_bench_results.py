#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Elle Ball
"""Decode result files saved by the benchmark disk's tools.

Usage:
  decode_bench_results.py norton <file.rsrc> [<other.rsrc>]
  decode_bench_results.py speedo <file.rsrc> [<record name>]

Pull the files off the disk with
  rb-cli get --resource-forks separate-rsrc IMG@1 <path> <dir>
which leaves each resource fork beside the (empty) data fork as .rsrc.

norton: a Norton System Info 3.1.3 benchmark result (type BTST). The CPU,
  Vdeo, Disk and FPU resources hold one 32-byte record per subtest: word
  index, byte flags ($C0 = ran, $40 = not run), then a 32.32 fixed-point
  rate at offset 4 (higher is faster). Norton's ratings divide these by its
  built-in Quadra 700 figures. With a second file, prints other/first.

speedo: a Speedometer 4.02 McRc record (Machine Records file, or a single
  saved record). Fields decoded so far: KWhetstones/s (double at 1210),
  Dhrystones/s (double at 1218), the five Color Benchmark times in
  microseconds (longs at 1328..1344, 0 = not run) and their average ratio
  to the Quadra 605 (double at 1348).
"""
import struct
import sys

CPU = ("BMove/A BMove/M MemR/W Function BitShifts Mult/Div Branches "
       "Instruction Sort Tree Search").split()
VIDEO = ("Rects Round/Rects Ovals Lines Picture CBitsS/A CBitsS/M "
         "CBitsL/A CBitsL/M DrawText Scrolling").split()
COLOUR = ("Mono", "Two", "Four", "Eight", "Sixteen")


def resources(blob):
    """Yield (type, id, name, data) for every resource in a fork."""
    doff, moff, _, mlen = struct.unpack(">IIII", blob[:16])
    rmap = blob[moff:moff + mlen]
    tlo, nlo = struct.unpack(">HH", rmap[24:28])
    tl = rmap[tlo:]
    for i in range(struct.unpack(">H", tl[:2])[0] + 1):
        rtype, count, roff = struct.unpack(">4sHH", tl[2 + 8 * i:10 + 8 * i])
        for j in range(count + 1):
            ent = tl[roff + 12 * j:roff + 12 * j + 8]
            rid, noff, attr_off = struct.unpack(">hhI", ent)
            off = doff + (attr_off & 0xFFFFFF)
            size = struct.unpack(">I", blob[off:off + 4])[0]
            name = ""
            if noff != -1:
                p = nlo + noff
                name = rmap[p + 1:p + 1 + rmap[p]].decode("mac_roman")
            yield (rtype.decode("mac_roman"), rid, name,
                   blob[off + 4:off + 4 + size])


def load(path):
    with open(path, "rb") as f:
        return list(resources(f.read()))


def norton_values(path):
    out = {}
    for rtype, _, _, data in load(path):
        if rtype not in ("CPU ", "Vdeo", "Disk", "FPU "):
            continue
        rows = []
        for o in range(0, len(data), 32):
            idx, flags = struct.unpack(">HB", data[o:o + 3])
            rate = struct.unpack(">Q", data[o + 4:o + 12])[0] / 2**32
            rows.append((idx, rate if flags & 0x80 else None))
        out[rtype.strip()] = rows
    return out


def norton(paths):
    sets = [norton_values(p) for p in paths]
    for suite, rows in sets[0].items():
        names = {"CPU": CPU, "Vdeo": VIDEO}.get(suite)
        print(f"== {suite}")
        for k, (idx, rate) in enumerate(rows):
            label = names[idx] if names else f"#{idx}"
            line = f"  {label:12s} {_num(rate)}"
            if len(sets) > 1:
                other = sets[1].get(suite, [])[k][1]
                ratio = other / rate if rate and other else None
                line += f" {_num(other)}  ratio {_num(ratio, 3)}"
            print(line)


def speedo(path, want=None):
    for rtype, _, name, d in load(path):
        if rtype != "McRc" or (want and name != want):
            continue
        whet, dhry = struct.unpack(">dd", d[1210:1226])
        times = struct.unpack(">5I", d[1328:1348])
        avg = struct.unpack(">d", d[1348:1356])[0]
        cols = "  ".join(f"{c} {t / 1e6:.3f}" if t else f"{c} -"
                         for c, t in zip(COLOUR, times))
        print(f"{name}: KWhet {whet:.2f}  Dhry {dhry:.1f}  {cols}"
              f"  colour avg vs Q605 {avg:.3f}")


def _num(v, places=4):
    return f"{v:12.{places}f}" if v is not None else f"{'-':>12s}"


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("norton", "speedo"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    if sys.argv[1] == "norton":
        norton(sys.argv[2:4])
    else:
        speedo(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
    return 0


if __name__ == "__main__":
    sys.exit(main())
