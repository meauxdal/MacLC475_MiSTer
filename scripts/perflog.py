#!/usr/bin/env python3
# perflog.py -- runs ON the MiSTer (python3, stdlib only).  Samples the perf
# counter snapshot that a MACLC475_DEBUG core writes to DDR3 (MacLC475.sv,
# DDR_PERF_BASE) and prints one CSV row per sample to stdout:
#
#   t,seq,c0,...,c41
#
# t is the MiSTer's wall clock (seconds), seq the core's snapshot number
# (one per 2^18 clocks), c0-c41 the raw 32-bit counters, c42-c49 the CPU's
# stall counters (perf_counters 50-57, snapshot words 27-30; they wrap; the
# report takes differences modulo 2^32).  Run it from the PC so the CSV lands
# there and nothing has to be copied to the MiSTer:
#
#   ssh mister-bedroom python3 -u - < scripts/perflog.py > capture.csv
#
# Optional arguments: the sample interval in seconds (default 1.0), then a
# run time in seconds (default: until stopped).  Stop with Ctrl-C or by
# killing the ssh; it also exits when its ssh session goes away.  From
# PowerShell, scripts/perflog.ps1 does all of this.  scripts/perf_report.py
# reads the CSV.

import mmap
import os
import struct
import sys
import time

PHYS = 0x27F00000
MAGIC = 0x50455246
WORDS = 23                    # 64-bit words: header, 21 counter pairs, trailer
N = 42
# words 23-26 are the trap capture; 27-30 the CPU's stall counters (c42-c49)
# and 31-33 the VRAM read waits (c50-c55), read after the trailer (older
# cores leave them unwritten: whatever is there)
XW, XN = 27, 14
# Words 23-26 in a core built with the code sampler (ap68040 PROF): four
# samples {PC, operation word, next word}.  Every new snapshot's are printed
# as a line "P,t,seq,s0,s1,s2,s3" (16 hex digits each) between the counter
# rows; csv readers that want the counters skip it (its t does not parse).
# The snapshot is polled every PROF_POLL seconds for them (one snapshot is
# 2^18 clocks, about 10.5 ms); the counter rows keep their own interval.
PW = 23
PROF_POLL = 0.008
# Words 34-161: the exception recorder (perf_counters.sv; cores from
# 2026-11-30): 64 rows of {PC, fault address} {vector/format/SR, time}, rows
# 0-47 the first 48 exceptions since the CPU's reset (other than A-line,
# TRAP #n, interrupts and trace), 48-63 a ring of every later one; word 162
# {count, rows used/ring next/$A5}.  Whenever the count changes it is printed
# as "XN,t,seq,count" and one "X,t,seq,n,row,pc,addr,vector,format,sr,time_ms"
# line per row in order (n the exception's number since reset).
XR_W = 34
XR_ROWS = 64
VEC = {1: 'buserr(fetch)', 2: 'access error', 3: 'address error', 4: 'illegal',
       5: 'zero divide', 6: 'CHK', 7: 'TRAPV', 8: 'privilege', 11: 'F-line',
       13: 'coprocessor', 14: 'format', 15: 'uninit irq', 24: 'spurious',
       0xFE: 'fetch ATC fault'}

interval = float(sys.argv[1]) if len(sys.argv) > 1 else 1.0
duration = float(sys.argv[2]) if len(sys.argv) > 2 else 0.0

fd = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
mem = mmap.mmap(fd, 4096, mmap.MAP_SHARED, mmap.PROT_READ, offset=PHYS)


def snapshot():
    """One whole snapshot as (seq, counters), or None if none is valid."""
    for _ in range(50):
        w = struct.unpack_from("<%dI" % ((XW + XN // 2) * 2), mem, 0)
        magic, seq = w[0], w[1]
        tmagic, tseq = w[WORDS * 2 - 2], w[WORDS * 2 - 1]
        if magic != MAGIC or tmagic != (~MAGIC & 0xFFFFFFFF):
            return None
        if seq == tseq:
            return seq, w[2:2 + N] + w[XW * 2:XW * 2 + XN]
        time.sleep(0.0005)    # caught the core mid-copy: try again
    return None


def prof_line(now):
    """The sampler's slots, if the snapshot is new: one 'P' line."""
    global prof_seq
    w = struct.unpack_from("<%dI" % (WORDS * 2 + 8), mem, 0)
    seq, tseq = w[1], w[WORDS * 2 - 1]
    if w[0] != MAGIC or seq != tseq or seq == prof_seq:
        return
    prof_seq = seq
    sl = ["%08x%08x" % (w[PW * 2 + 2 * k + 1], w[PW * 2 + 2 * k]) for k in range(4)]
    print("P,%.3f,%d," % (now, seq) + ",".join(sl), flush=True)


def xrec_lines(now):
    """The exception recorder, if its count changed: 'XN' and 'X' lines."""
    global xr_count
    for _ in range(20):
        a = struct.unpack_from("<%dI" % ((XR_ROWS * 2 + 1) * 2), mem, XR_W * 8)
        time.sleep(0.002)
        b = struct.unpack_from("<%dI" % ((XR_ROWS * 2 + 1) * 2), mem, XR_W * 8)
        if a == b:
            break
    else:
        return
    seq = struct.unpack_from("<I", mem, 4)[0]
    count, info = a[-2], a[-1]
    if (info & 0xFF) != 0xA5 or count == xr_count:
        return
    xr_count = count
    first = (info >> 24) & 0x3F
    ring = 48 + ((info >> 8) & 0xF)
    print("XN,%.3f,%d,%d" % (now, seq, count), flush=True)
    order = list(range(first))
    later = max(0, count - 48)
    if later >= 16:
        order += [48 + (ring - 48 + k) % 16 for k in range(16)]
    else:
        order += list(range(48, 48 + later))
    for i, r in enumerate(order):
        pc, addr, vf, tm = a[4 * r], a[4 * r + 1], a[4 * r + 2], a[4 * r + 3]
        n = i + 1 if r < 48 else count - (len(order) - 1 - i)
        vec, fmt, sr = vf >> 24, (vf >> 20) & 0xF, vf & 0xFFFF
        print("X,%.3f,%d,%d,%d,%08X,%08X,%d %s,%X,%04X,%.3f" %
              (now, seq, n, r, pc, addr, vec, VEC.get(vec, ''), fmt, sr, tm * 256 / 25e3),
              flush=True)


xr_count = None
prof_seq = None
print("t,seq," + ",".join("c%d" % i for i in range(N + XN)), flush=True)
last_seq = None
stale = 0
next_t = time.time()
end_t = next_t + duration if duration > 0 else None
try:
    while end_t is None or time.time() <= end_t:
        if os.getppid() == 1:     # the ssh session is gone
            break
        while time.time() < next_t:
            prof_line(time.time())
            time.sleep(PROF_POLL)
        s = snapshot()
        now = time.time()
        xrec_lines(now)
        if s is None:
            print("perflog: no snapshot at 0x%08X (not a debug core with "
                  "the DDR3 export?)" % PHYS, file=sys.stderr, flush=True)
        else:
            seq, c = s
            if seq == last_seq:
                stale += 1
                if stale == 3:
                    print("perflog: snapshot not advancing (core stopped?)",
                          file=sys.stderr, flush=True)
            else:
                stale = 0
            last_seq = seq
            print("%.3f,%d," % (now, seq) + ",".join(map(str, c)), flush=True)
        next_t += interval
except (KeyboardInterrupt, BrokenPipeError, OSError):
    pass
