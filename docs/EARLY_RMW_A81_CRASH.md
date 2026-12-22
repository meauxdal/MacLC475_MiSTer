# EARLY_RMW: A81 heap corruption (2026-12-15)

The original `EARLY_RMW` (4c9fc93) passed simulation but corrupted the Mac OS heap on hardware. It was disabled in b671f3f. The investigation below describes that original design. The cause remains unknown.

B01 reuses the parameter for aligned long words only. WB waits until installation and never merges an RMW into the fill buffer. The new path needs hardware qualification. Run `RMW=1 M16=1 IRQ=400 OPS=600 sh tests/memsweep/run.sh 1 4` for the focused regression.

## What EARLY_RMW does

An unlocked read-modify-write (`ADDQ.L #1,(A1)`, `ADD.L Dn,(An)`, `BSET #n,(An)`, ...) that misses in a copyback page is answered at the fill beat that brings its long word (through `ea_rmw`/`ea_now`, as an `EARLY_LD` load is), instead of at the fill's last beat (`FAST_RMW`). In that clock the engine marks the fill like an early store's: `e_est = 1`, `e_estd = 0`, `bo_sm = 0`, `lb_ok = 0`. The RMW's write then reaches WB some clocks later, after the ALU step. If the fill is still in `E_BUS_W`, the write merges into `bo_line` through `wb_lbm` (whose gate became `EARLY_ST || EARLY_RMW`), and the line is installed dirty at the last beat. If the write arrives after the install, it goes through `wb_fast` as a normal copyback hit. Write-through and locked RMWs keep the last-beat path.

Gain in sim (`profile-sdram`, kit method), `ADDQ.L #1,(A1)` copyback miss: clean victim 23.61 -> 19.57 (silicon 19.40), dirty victim 24.20 -> 22.15 (silicon 17.46). smoke, lc040, mmu, machine, profile and profile-ddr3 passed.

## What happened on hardware

A81 (A80 + EARLY_RMW) booted Mac OS and dropped into MacsBug partway through a Speedometer 4.02 run:

- `Unimplemented Instruction at 0218B050`. The words there are `$FCFC $F9F9 $FCFC`: 8-bit pixel data in a nonrelocatable block (0217E320, length $DAC0) in Speedometer's heap. `$FCFC` decodes as an F-line opcode. The CPU jumped or returned into data. It is not stale code in the data cache.
- `sc7` (stack crawl): `DoCommand` -> `RunAllTests` -> `RunColorTests` -> `ColorTest+$9A`, then QuickDraw region and picture code (`_UnpackBits`, `_InsetRgn`, `_PackRgn`, `_Jackson`). The innermost return address is 00019476: a `BSR.S` at 00019474, in a locked resource block in the System heap (00017A90), to a routine at 00019486. That routine starts `MOVEM.L D1-D6/A0-A3,-(A7)`, reads the Memory Manager block header (`MOVE.B -$B(A2),-(A7)`, `SUBA.W #$C,A2`, `MOVE.L 4(A2),D2`) and sets `GZRootHnd`, so it is a Memory Manager patch called from region code. SP at the crash was 022CC83E, inside that routine's saved registers (022CC834-022CC85B).
- `hc`: "The Speedometer 4.02 heap at 02159300 is bad. Free bytes in heap does not match zone header."

The zone header's free-byte count is kept by the Memory Manager with in-place arithmetic on memory (`ADD.L`/`SUB.L Dn,zcbFree(An)`), the kind of copyback RMW miss EARLY_RMW changed. One lost or misplaced RMW write explains the bad zone header. The jump into pixel data is a later symptom of the corrupted heap.

A80 runs the full Speedometer suite on the same setup, and A81 differs from it only by EARLY_RMW (ab217ca adds comments only), so this is not an older regression.

## Where the bug probably is (not found yet)

Reading the RTL turned up no definite fault. Paths checked and found sound:

- The write reaches WB during the fill: it merges through `wb_lbm`, and the last-beat install uses `vp_dv = e_est && (e_estd || wb_lbm)`.
- The write reaches WB after the install: `e_est`/`e_early` are cleared at the install, so it takes `wb_fast` as a hit in `f_way`.
- The RMW is killed after its early answer: the line installs clean, which is harmless.
- A younger access to the line during the fill: it misses, and its job waits for the engine.

Candidates to examine first:

1. `wb_lbm` identifies the write only by `m4.x.pa[CSH:4] == f_set && m4.x.way == f_way`, with `e_est && e_early`. It does not check that the write in WB belongs to the RMW that was answered early, or that the tag matches. For `EARLY_ST` the early store is always the next write in WB. For an RMW there are several clocks between the answer and the write. Any other store that reaches WB with a matching set and way while `e_est` is set would be merged into the new line. That includes a store whose lookup predates the victim's invalidation, or a store left over after the RMW was killed.
2. Engine states other than `E_BUS_W` between the answer and the last beat, such as `E_FILL_INS`, victim steps or a snoop freeze (`sn_frz`). There `wb_lbm` is off and `wb_slow` is held off by `!(e_est && e_early)`. Check that the write always ends up in either the line buffer or the installed line, and is never dropped or done twice.
3. RMWs whose write differs from the plain ADDQ case. Byte and word sizes, bit operations (`BSET`/`BCLR`/`BCHG`), memory shifts and rotates, `NEG`/`NOT`/`CLR`, and bit-field instructions all reach WB as `M_RMW`. Check how `wbf_be` and `wbf_word` cover each of them.

The sims never caught this. `tests/run_cpu040.sh` leaves out `rtl/cpu040.sv`, `bus040.sv` and `wombat_store_buffer.sv`, the same blind spot that hid FAST_LDMISS's fault. Its tests also do not mix RMW misses with other stores to the same set in random order.

## How to pick it up

1. Write a randomized stress test of RMW misses in copyback pages: all RMW kinds and sizes; dirty and clean victims; loads, stores and other RMWs to the same set and line around each one; varied SDRAM latency, with scanout on and off (`profile-sdram`, `+SCAN=640`). Compare memory against a model, as `tests/memsweep` does for split operands. With `EARLY_RMW = 1` it should fail. Run it with `EARLY_RMW = 0` as the control.
2. Fix the cause, for example by tying `wb_lbm` to the RMW that was answered early rather than to set and way. Then rerun the stress test and the usual sims.
3. Build, then on hardware: Mac OS boot, full Speedometer (the color tests especially), `hc` in MacsBug afterwards, then kit 2 at 36 MB.
