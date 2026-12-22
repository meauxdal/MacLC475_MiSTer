# AP68040 changes made in this fork

Changes to the AP68040 CPU core (`rtl/ap68040_faster`) made in this fork of
MacLC475_MiSTer, kept so they can be offered back. Each entry gives the
documented behaviour it works towards, the change, how to switch it off, and
how it was checked. Timings are BCLK clocks from `tests/timing` (zero-wait
bus, caches on, copyback); "UM" is the MC68040 User's Manual (M68040UM/AD).

## 1. Operands across two cache lines: 8 clocks to 6

- **Documented:** an operand that crosses a cache line takes two cache
  accesses (UM 4.2). UM 10.1 leaves the timing of misaligned operands to the
  reader; one clock per extra access gives 2 clocks for a long word move.
- **Before:** 8 clocks for a load, and for a copyback store, when both lines
  are in the cache (the "fast split" job: E_S_START, E_SP_W, E_SP_2, E_SP_3,
  E_S_DONE, and a clock for DC1's lookup to recover).
- **Change:** `ap68040_dmu.sv`, parameter `FAST_SPLIT` (default 1). E_IDLE
  starts the second line's lookup itself, without the E_S_START clock, and
  E_SP_3 answers DC2 itself, without the E_S_DONE clock (a pending push bus
  error still goes through E_S_DONE).
- **After:** 6 clocks. Still three times the documented figure: the second
  lookup goes through the engine's stolen ports. A second lookup made by DC1
  itself is the remaining step.
- **Off:** `FAST_SPLIT = 0`.
- **Checked:** `tests/memsweep` (random byte/word/long operands on and
  around line boundaries, in colliding sets, cached and noncachable, with
  data-dependent branches; result compared with a model's memory image):
  160 runs pass before and after. A planted error in the split merge is
  caught. `tests/run_cpu040.sh` smoke, lc040, machine, mmu, profile pass.

## 2. Loads across two cache lines: the second lookup in DC1, 2 clocks

- **Documented:** as entry 1 (UM 4.2: two cache accesses).
- **Before:** 6 clocks (entry 1), the second line read through the engine.
- **Change:** `ap68040_dmu.sv`, parameter `DC1_SPLIT` (default 1). A load
  whose operand crosses a line stays in DC1 one more clock, in which the
  cache RAMs, the valid bits and the stale tracking read the next set; DC2
  then answers from the two captures on the ordinary fast-load path. Limits:
  both lines inside one 2 KB block (the next line then has the same tag and
  the same page), both hits, cachable, not locked. The engine's split job
  (entry 1) still takes every other case: a miss on either line, a store
  ahead of the load to either line, a write landing in either set, the last
  line of a 2 KB block. A second lookup that is disturbed (engine activity,
  a snoop, a write to the first line) starts over from the first.
- **After:** 2.1 clocks for `MOVE.L (A0),D0` across two cached lines (UM: 2).
  Copy loops with a misaligned source 4.0 clocks an iteration (was 4.9), with
  both misaligned 4.6 (was 5.6). Stores across two lines are unchanged at 6.
- **Off:** `DC1_SPLIT = 0`.
- **Checked:** `tests/memsweep`, now with a paged-MMU mode (4 KB pages,
  copyback and write-through pages) and operands at the last line of a 2 KB
  block and of a page: 360 runs pass (60 seeds, three modes, store buffer on
  and off). Planted errors in the new path are caught: the check for stores
  ahead removed, the merges into the kept long word removed, the restart
  after a disturbance removed, the second lookup's hit ignored. One planted
  error is not caught (DC2 keeping its answer through a later write): the
  engine takes such a load first, so that guard is defensive. The
  `tests/run_cpu040.sh` suites pass (smoke, lc040, machine, mmu, profile).
- **Not covered by a test:** bus snoops and interrupts arriving during the
  second lookup; a build's timing (the cache RAM address has one more
  multiplexer level).

## 3. Instructions take the documented clocks at least (the pacer)

- **Documented:** MC68040UM section 10, tables 10.5 and 10.6: the clocks an
  instruction takes in the execute stage (the Execute column, interlocked
  clocks added), cache hits and aligned operands.
- **Before:** many instructions completed sooner than the 68040 can:
  MULU.W in 3.8 clocks (14), MULS.L 3.8 (20), SWAP 1 (2), ASL #n 2 (3),
  a DBRA loop 2.1 a pass (3), BSR + RTS 4.1 (7), a not-taken Bcc 1.5 (3).
  DIVU.W was too slow: 35 clocks (27).
- **Change:** `ap68040_pkg.sv` `um_clocks()` gives an instruction's
  documented clocks from its operation word; `ap68040_useq.sv` puts the
  figure on every uop (`uop.tmin`, 0 = none); `ap68040_backend.sv`,
  parameter `PACE` (through `ap68040.sv`; default 0, set to 1 in
  `rtl/cpu040.sv`), holds an instruction's last uop in EX until the count
  of clocks since the previous instruction completed reaches the figure. A
  taken Bcc and a looping DBcc take one clock less (2 and 3), from the
  branch's real outcome. It is a floor: clocks the instruction spent anyway
  count, and an instruction that redirects the front end as it leaves
  (mispredicted branch, unfollowed jump, serializing instruction) is not
  held. `rtl/cpu040.sv` also sets `DIV_STEPS(4)`, the divider's existing
  four-bits-a-clock setting, so that the divides can meet their figures.
- **Covered so far** (only tables read and checked against the manual):
  Bcc, BRA, BSR, DBcc, JSR, JMP, RTS, RTD, RTR, LINK, UNLK, LEA, MULU,
  MULS, DIVU, DIVS (word and long), ASL, ASR, LSL, LSR (register and
  memory), SWAP, EXT.W, NOP.
- **Not covered yet:** MOVE and the arithmetic group with indexed and
  memory-indirect modes, ADDA, SUBA, CMPA, rotates, bit and bit-field
  instructions, MOVEM, PEA, Scc, TAS, and the memory-indirect modes of the
  covered instructions (taken at their brief-extension figure).
- **After:** MULU.W 13.8, MULS.L 19.8, MOVE + DIVU.W 28 (UM 28), MOVE +
  DIVU.L 45 (45), SWAP 2.0, ASL #2 3.0, LSR Dn 3.0, DBRA loop 3.1,
  BNE not taken + MOVEQ 4.0 (4), BSR + RTS 7.0 (7), copy loop 5.1 (5),
  LEA d16 2.0 (2).
- **Off:** `PACE = 0` (and `DIV_STEPS(2)` for the earlier divider).
- **Checked:** `tests/memsweep` gained multiplies, divides (word and long,
  signed and unsigned), shifts, SWAP, EXT and calls and returns through the
  stack: 360 runs pass, and an error planted in the model's long divide
  fails every run. `tests/run_cpu040.sh` smoke, lc040, machine, mmu and
  profile pass.
- **Still slower than documented** (untouched by this entry): LINK about 5
  clocks (3), NOP 15 (8), mispredicted and indirect branches, traps.

## 4. The pacer's table completed

- **Documented:** MC68040UM 10.4 (MOVE), 10.5 and 10.6, pages 10-9 to 10-28.
- **Change:** `um_clocks()` now takes the first extension word as well and
  covers the integer instruction set: MOVE (source by destination, 10-9 and
  10-10), MOVEA, MOVEQ, ADD/AND/OR/EOR/SUB/CMP/TST/CLR/NEG/NEGX/NOT, the
  immediate group and CMPI, ADDQ/SUBQ, ADDA, SUBA, CMPA, ADDX/SUBX, CMPM,
  ABCD/SBCD/NBCD, EXG, EXT, EXTB, Scc, PEA, CHK, MOVE to/from CCR, MOVE from
  SR, the bit instructions (immediate and register bit number), the bit
  fields, ROL/ROR/ROXL/ROXR, MOVEM (2 or 3 clocks plus one a register, from
  the mask), TRAPV, and entry 3's. Not listed, so not paced: instructions
  that synchronize or run locked (MOVE to SR, the to-SR immediates, MOVEC,
  MOVES, MOVEP, CAS, CAS2, CHK2, CMP2, TAS on memory, PACK, UNPK, RTE, STOP,
  RESET, cache and MMU instructions), traps, floating point. Indexed modes
  are taken at the brief extension word's figure.
- **After** (`SUITE=2 tests/timing/run.sh`, new second set, 38 cases): 30
  within 0.1 clock of the manual, among them ADDA.L Dn,An 2.0 (2), SUBA 1.0
  (1), MOVEA.W (An) 2.0 (2), MOVE (An)+,(An)+ 2.0 (2), indexed MOVE and ADD
  3.0 (3), ROL # 3.0 (3), ROR Dn 4.0 (4), ROXL 5.0 (5), BSET # 3.0 (3), BCLR
  Dn 4.0 (4), Scc 2.0 (2), BFEXTU 4.0 (4), CMPM 3.0 (3), ABCD 3.0 (3), the
  MOVEM pairs 12.9 (13) and 10.8 (11), LEA indexed 4.0 (4). The first set's
  indexed MOVE went from 1.6 to 3.0 (3) and its MOVEM pair from 30.1 to 32.9
  (33).
- **Slower than documented, found by the second set** (not the pacer's
  doing; for later): MOVE (An),(An) 2.0 clocks (1); MOVE d16,d16 2.5 (2);
  ADDQ #,d16(An) 3.0 (2); ADDI.L #,Dn 2.3 (1); CMPI.L #,d16(An) 5.0 (2);
  EXG 3.0 (1 and 2); BFTST 4.0 (3); BTST #,Dn 1.2 (1).
- **Checked:** `tests/memsweep` 180 runs pass; `tests/run_cpu040.sh` smoke,
  lc040, machine, mmu, profile pass.

## 5. A store's cache miss: 22 clocks to 15

- **Documented:** MC68040UM 4.2 and 7.4: a copyback store that misses reads
  its line (one burst, 5 clocks with no wait states) and then writes into
  it. Section 10 gives no figure for a miss.
- **Before:** 22 clocks (MOVE.L Dn,(An) + LEA, line not cached, clean
  victim): E_S_START, E_S_ACT, E_FILL, E_FILLW, E_FILL_W, E_BUS, the burst,
  E_FILL_INS, E_S_XL, E_S_XLW, E_S_XL2, E_S_ACT, E_S_NEXT, E_S_DONE. The
  load's miss already skipped eight of these (475-resume); the store's did
  not.
- **Change:** `ap68040_dmu.sv`, parameter `FAST_STMISS` (default 1). The
  store's line read goes to the bus from E_S_ACT, the victim's steps (fv)
  running during the burst, exactly as the load's; and after a fill with no
  dirty victim to push, E_FILL_INS marks the part a hit in the way just
  installed and goes to E_S_NEXT, which is all the second lookup would say.
  A pending snoop cancel, a dirty victim, a failed or inhibited fill keep
  the old path.
- **After:** 15 clocks. A line-crossing store into uncached lines 25.7
  (was 31.9). The project's profile case "copyback RAM to RAM MOVE.L copy,
  8 KB" 86 clocks an iteration (108 on 475-resume, with this fork's pacer
  on as well).
- **Off:** `FAST_STMISS = 0`.
- **Checked:** `tests/memsweep` 360 runs pass; a wrong way planted in the
  new shortcut fails 12 of 18 runs. `tests/run_cpu040.sh` smoke, lc040,
  machine, mmu, profile pass.

## 6. Stores across two cache lines: the second lookup in DC1, 2 clocks

- **Documented:** MC68040UM 4.2 (two cache accesses); one clock an extra
  access gives 2 clocks for a long word store across a line.
- **Before:** 6 clocks (entry 1), the second line looked up by the engine.
- **Change:** `ap68040_dmu.sv`, under `DC1_SPLIT` (entry 2). A store across
  a line makes its second lookup in DC1 as a load does. When both lines are
  copyback hits (`m2_st2`) DC2 has nothing left to do and WB's existing
  two-part fast store (`wb_fs`) writes them; anything else takes the
  engine's job as before. A store keeps no data from its first lookup, so
  a write of the line's bytes during the second lookup does not disturb it
  (only the caches' own activity does).
- **After:** 2.0 clocks. Copy loops: destination misaligned 5.3 clocks an
  iteration (UM 5.25), source misaligned 5.6 (5.5), both 5.1 (5.75).
- **Checked:** `tests/memsweep` 360 runs pass; ignoring the second line's
  hit fails 8 of 18 runs. `tests/run_cpu040.sh` smoke, lc040, machine, mmu,
  profile pass.

## Notes for later (found while measuring entries 5 and 6)

- **A load behind a store of the same bytes waits two clocks** (store
  then load 4 clocks; none once two instructions separate them). The manual
  describes pending, deferrable write-backs (2.1, 4.2) and gives no timing
  for a read that depends on one; the store's data does not exist before
  the end of its execute clock. Left as it is: no documented figure.
  `tests/timing` SUITE=2 has cases with and without the dependency; with
  independent addresses a store and a load take 2.0 clocks (UM 2).
- **Read-modify-write instructions on neighbouring long words stall**:
  ADD.L Dn,(An)+ 2.5 clocks (UM 1), ADDQ.L #,(An)+ 2.8 (2). An RMW is
  compared with a load behind it by line, not by bytes.
- **Multi-word instructions are supplied slowly**: MOVE.L d16(An),Dn 1.2
  clocks, MOVE.L Dn,d16(An) 1.6, ADDI.L #,Dn 2.3 (UM 1 each); CMPI.L
  #,d16(An) 5.0 (2). The fetch side, not the data side.
- **A memory-to-memory MOVE is two uops**: MOVE.L (An),(An) 2 clocks
  (UM 1). The forms the manual gives 2 clocks to are met.

## 7. Both caches the MC68040's size: 4 Kbytes

- **Documented:** MC68040UM section 4: each cache is four-way
  set-associative, 64 sets of four 16-byte lines, 4 Kbytes.
- **Before:** instruction cache 16 Kbytes (`ap68040_fetch.sv` CSB 8, "an
  experiment"), data cache 8 Kbytes (`ap68040_pkg.sv` CSB 7).
- **Change:** CSB 6 in both. No other change: the design takes CSB as a
  constant, and entry 2's and 6's second lookup falls back at the last line
  of a block, now 1 Kbyte.
- **Effect:** more misses, as on the real processor. Instruction timing
  with the code cached is unchanged.
- **Bench:** the `tests/timing` program is larger than 4 Kbytes, so each
  test now runs twice in a row and the second run is timed; the "cold"
  column is the first run of the first pass.
- **Checked:** `tests/memsweep` 360 runs pass (its operands were chosen to
  collide at this size too); `tests/run_cpu040.sh` smoke, lc040, machine,
  mmu, profile pass.

## Notes from the board (2026-11-26, captures in local/shots/perf)

- A RAM line read takes about 13 clocks on the board (3.27 a beat), where
  `tests/timing`'s ideal memory answers a zero-wait 2-1-1-1 burst in 5: the
  bench understates a miss's cost on the machine. The LC 475's own wait
  states are not in Apple's developer note.
- Norton's "Function" test read 1.07 of a Quadra 700 after entry 6 (1.01
  before): a line-crossing store at 2 clocks is faster than the real
  processor's. The manual gives the two cache accesses but no time.

## Estimates where the documentation is silent (not yet built)

Agreed 2026-11-26: where no document gives a figure, a reasoned estimate is
used, named as one, with its basis; entries above rest on the manual, these
do not.

- **Main memory bus timing of the LC 475** (the MEMCjr, Apple 343S0164-A).
  Not documented: Apple's developer notes for the LC 475 / Quadra 605 and
  for the Centris 610, 650 and Quadra 800 (the related MEMC) give no wait
  states or registers, and MAME's model of the chip is functional only.
  Estimate: a line read 4-2-2-2 (10 clocks), a single read 4 clocks.
  Basis: the RAM must be 80 ns or faster (LC 475 note) and a 25 MHz clock
  is 40 ns, so the access alone is two clocks, with one before it for
  address decode and the row/column multiplex and one after for data setup;
  fast-page RAM of that speed needs 45 to 50 ns between accesses in a row,
  more than one clock, so each later beat takes two -- which is also why
  the Centris 650 and Quadra 800 interleave bank pairs "reducing access
  time for burst access cycles" (their note), and the LC 475, with one
  SIMM socket, cannot. Uncertainty: about a clock on the first beat.
  For comparison the 68040's minimum is 2-1-1-1 (5), and this core on the
  board takes about 13 clocks a line and 9 for a single read.
  Order: remove the core's own overhead around a miss first, then set the
  bus to the estimate behind a setting; Norton's memory tests as a guide
  that it is not far off, not as a target.
- **A store across two cache lines** is left at 2 clocks (entry 6). Norton's
  Function test reads 1.07 of a Quadra 700 with it; the manual gives the two
  cache accesses and no time, and no better figure can be argued.

## 8. The instruction queue: 8 words to 16

- **Documented:** MC68040UM 10.4 - 10.6 give an instruction's clocks by its
  operation and addressing modes, not its length: `MOVE.L #<xxx>,Dn` (three
  words) takes 1 clock, `MOVE.L #<xxx>,(xxx).L` (five words) 2.
- **Measured before** (`tests/timing`, `SUITE=3`, code cached): two words
  1.22 clocks (long-aligned) and 1.64 (word-aligned), three words 2.45,
  four 2.98, five 5.47.
- **Cause:** `ap68040_fetch.sv` F1 to F3 cannot wait, so F0 fetches only
  while the queue has room for every word on its way (`room`): six words
  with each stage full. With `QN` 8 that was true only with the queue
  empty, so the fetch ran in bursts, and an instruction of three words or
  more waited for the fetch pipeline's three clocks again each time.
- **Change:** `QN` 16. The fetch then runs without a break, one long word
  a clock.
- **After:** two words 1.00 at either alignment, three 1.45, four 1.98,
  five 2.45. (`QN` 12: the same except five words, 2.95.) What is left is
  the fetch's rate, two words a clock; MC68040UM 4.7.1 has a cache hit put
  a half-line, four words, on the instruction bus.
- **Checked:** `tests/memsweep` 360 runs pass; `tests/run_cpu040.sh` smoke,
  lc040, machine, mmu, profile pass.

## 9. A fetch is a half-line: four words a clock

- **Documented:** MC68040UM 4.7.1: "For instruction prefetch requests that
  hit in the cache, the half-line selected by physical address bit 3 is
  multiplexed onto the internal instruction data bus." 7.3: the processor
  prefetches by half-lines whatever the alignment.
- **Before** (entry 8): one long word a clock, so three words took 1.45
  clocks for 1 and five 2.45 for 2.
- **Change** (`ap68040_fetch.sv`, parameter `HLF`; `cpu040.sv` sets it; not
  with `BTIC`, whose target words are a long word):
  - F0's address is where the chunk starts; F1 delivers from there to the
    end of the half-line, or to the last word of the first branch the BTB
    takes at or after it. F0 goes on at the next half-line.
  - The cache's data is read a half-line at a time: two memories per way,
    one per long word, each beat of a fill written to its own.
  - The BTB is four arrays of half the rows (row PC[BTB_AW+1:3], array
    PC[2:1]): the same entries and tags, all four read with the half-line.
  - F2 and F3 carry four words; a second predecode table; the predecode
    ring has four banks, one write each a cycle.
  - F3 waits when the queue cannot take its words, so F0 needs room only
    for the words ahead of its own chunk (which is then the one chunk that
    can wait, with nothing behind it). With four words in each stage the
    old rule would have stopped the fetch as entry 8 describes.
- **After** (`SUITE=3`): three words 1.00, four 1.98, five 1.98 - 2.03,
  `BRA.L` 1.98, a 3-word instruction at a branch target 3.02 for 3. Cold
  code (instruction cache misses) is 10 to 20 percent quicker; sets 1 and
  2 are unchanged or nearer their figures, none faster than the manual.
- **Checked:** `tests/memsweep` 360 runs pass; `tests/run_cpu040.sh` smoke,
  lc040, machine, mmu, profile pass; with `HLF` 0 the figures are entry
  8's. Planted fault (F3 never waits): 24 of 24 memsweep runs fail.

## 10. The pacer: BRA and BSR take 2 clocks

- **Documented:** MC68040UM 10.5: BRA 2, BSR 1L + 1; Bcc 2 taken, 3 not.
- **Defect (entry 3's):** BRA and BSR reach EX as a Bcc that is always
  taken, and the pacer took a clock off every taken Bcc: they were held to
  1 clock. The fetch's redirect hid it; with entry 9 `BRA.S` followed by a
  3-word instruction took 2.70 clocks for 3.
- **Change** (`ap68040_backend.sv` `pace_br`): the clock comes off only a
  Bcc whose figure is 3 (a true conditional) and a DBcc.
- **After:** `BRA.S` 1.98, `BRA.L` 1.98, the pair above 3.02.

## Notes from the instruction-supply sweep (tests/timing SUITE=3, 2026-11-27)

Clocks per instruction, code cached, ideal memory; the manual's figure first.

- **A wrong branch prediction costs about 9 clocks.** The MC68040 has no
  history: Bcc 2 taken / 3 not, DBcc 3 / 4. Here a loop branch that always
  goes one way is on the figure, one that alternates takes 18.6 for 9, a
  DBcc's exit 13 for 4, a two-turn loop 18.4 for 8. Forward `BNE.S` taken
  64 times in a row: 5.45 for 2, every other one mispredicted (not traced);
  not taken in a row 5.4 for 3.
- **Jumps through a register redirect at the end of the pipeline:**
  `JSR d16(An)` + `RTS` 17 for 9, `LEA` + `JMP (An)` 14.5 for 5, `PEA` +
  `RTS` (a return no call made) 17.5 for 9. `BSR`/`JSR (xxx).L` + `RTS`,
  `BRA`, `JMP (xxx).L` and `JMP (d16,PC)` are on their figures; `BRA.L`
  2.95 for 2.
- **An instruction cache miss costs about 13 clocks a line with ideal
  memory** (the bus: 5). After the last beat the fetch looks the line up
  in the cache again (4 clocks to the queue), the words take 4 more
  through decode to AG, and the next line's miss is found only then.

## 11. The fetch waits for a place in the branch-target list

- **Found by** the board: with entry 9 Norton's Search fell 2.7% and Sort
  1% against entry 8 alone (0.691 -> 0.672, 0.710 -> 0.703), and on the
  bench the loop `SUBQ.L #1,D0 / BNE.S` went from 3.12 to 3.20 clocks a turn.
- **Cause:** the queue's words that end a BTB-taken branch have their targets
  in a list of four (`tq`). A fetch issued with the list full (`bt_room`
  false) could not take its BTB hit, ran on past the branch and was
  redirected by the decoder. With half-line fetches the fetch gets ahead of
  a short loop until four turns wait in the queue; the trace shows the
  decoder's redirect every 34 clocks.
- **Change** (`ap68040_fetch.sv` `f0_go`): with HLF, F0 waits for a place in
  the list. The words already queued are at least four instructions.
- **After:** the loop 3.11 (manual 3). Of the three sets only three other
  cases moved, each by under 0.1 clock: `MOVE.B (A0)+,(A1)+ / DBRA` 5.15 ->
  5.12, `BRA.S` + 3-word instruction 3.02 -> 2.98, `BSR.W / RTS` 6.97 -> 7.06.
- **Verified:** tests/timing sets 1-3, run_cpu040 smoke/lc040/machine/mmu/
  profile, memsweep 360 of 360. Not yet on the board.

## Sweep for clocks lost by accident (2026-11-27, tests/timing SUITE=4)

Entry 11's bug prompted a sweep of the whole CPU for the same family:
lists and counters that fill, predictions and cached results thrown away,
waits wider than their cause. Three read-only audits listed candidates;
each got a bench case, and only what the bench confirmed was changed
(entries 12-16). Clocks, the manual's figure first.

Not borne out: a loop's place in a half-line (3.12 a turn at all four);
a miss that evicts a modified line (the push's bus time, about 5 clocks,
and no more); the ADDA and SUBA rows of `um_clocks` (the manual's tables
10-13 and 10-27 do differ: ADDA Dn 2, An and # 1; SUBA Dn 1, An and # 2).
Left open: a store miss costs 2.5 clocks more than a load miss and a
read-modify-write miss 3.3 more; the second use of a pointer just loaded
loses a clock; the store buffer lets a read pass only one queued write.

## 12. Exception stacking and the vector fetch use the data cache

- **Before:** the donor marked them no-allocate (`dm_noalloc`: MFC_SUP).
  With the frame's stack line not in the cache every word of the frame
  went to the bus, came back from the bus at RTE, and the line never
  entered the cache; the vector's line likewise.
- **Documentation:** MC68040UM 8 (stack frames: long-word transfers, an
  aligned stack pointer "greatly enhances exception processing
  performance") gives the data cache no exception for them.
- **Change** (`ap68040_backend.sv`): `dm_noalloc` is 0. The level-7
  vector's read past the cache (`dm_pastc`) is untouched.
- **After:** `TRAP #0` + `RTE` 63 -> 56 (29); A-line + handler 66 -> 58
  (31); the same trap four calls deep, its frame on a new line, 140 -> 100.

## 13. The return stack is restored after an exception

- **Before:** the uops of an exception's routine carry no return-stack
  snapshot, so the redirect to the handler restored nothing. The calls and
  returns D1 had decoded past the trapping instruction stayed counted, and
  every return to a frame open at the exception was mispredicted.
- **Change** (`ap68040_backend.sv` `cr_v`, `cr_s`): the stack as the last
  completed instruction left it is kept, and a redirect whose uop has no
  snapshot restores that.
- **After:** `TRAP #0 / RTS` four calls deep 108 -> 88 (with entry 12: 160
  before both; 84 would be the trap's own cost).

## 14. A return the stack did not see spends its entry

- **Before:** `MOVEA.L (A7)+,A0 / JMP (A0)` (and RTD) left the call's
  entry on the stack; every enclosing RTS then took the entry of the
  frame inside it and was mispredicted. Four calls deep: 64.5 for 27.
- **Change** (`ap68040_decode.sv` `ras_xp`, `ap68040_fetch.sv`): a
  back-end redirect to the address on top of the restored stack pops it, a
  clock after the redirect, in D1's stack and the fetch's.
- **After:** 36.9 (the jump through a register still redirects late: the
  sweep's item C). One call deep is unchanged at 19.4 for 6.
- The MC68040 has no return stack: these two entries only stop this
  core's from costing more than the manual's figures.

## 15. PEA and JSR (An) no longer wait for a MOVE's scratch register

- **Before:** `PEA` and `JSR (An)/(d16,An)` form their address in T0 at
  AG; a memory-to-memory `MOVE` before them loads T0 at EX, and AG waits
  for an older EX writer of the register it updates. 2 clocks, a false
  dependency: `MOVE.L 8(A6),-(A7) / PEA 12(A6) / ADDQ.L #8,A7` 7 for 5.
- **Change** (`gen/ap68040_ucode_init.svh`, `gen/ap68040_ucode_rom.svh`,
  words 27, 28, 90, 91): they use T4, which only RTE and the FPU's moves
  write. Patched in the generated tables: `tools/ucode.py` is not in this
  repository, so the generator needs the same change upstream.
- **After:** 5.

## 16. A load beside a modified operand is compared by bytes

- **Before:** a load waited for an older read-modify-write (`ADDQ.L
  #1,(A0)`) to any byte of its 16-byte line (`st_byte`, "RMW by the
  line"), 2 clocks. A plain store was already compared by bytes.
- **Change** (`ap68040_dmu.sv`): an unlocked RMW writes in WB as a store
  does, by the same byte mask, and is compared the same way; a locked one
  (TAS, CAS) keeps the line.
- **After:** `ADDQ.L #1,(A0) / MOVE.L 4(A0),D0` 4.03 -> 3.02 (the clock
  left is the RMW on the bytes it wrote the turn before); `ADD.L
  D0,(A0)+` over successive long words 2.53 -> 1.03 (1); `ADDQ.L
  #1,(A0)+` 2.77 -> 2.02.

Entries 12-16 verified together: tests/timing sets 1-4 (nothing under its
figure that was not before), run_cpu040 smoke/lc040/machine/mmu/profile,
memsweep 360 of 360. Not yet on the board.

## Machine side: the RAM line read (2026-11-27; not the CPU)

Board counters under Norton's CPU tests (build 10, local/shots/perf
analysis_norton_cpu_20261127_104603.txt): every RAM data read in them is a
data-cache line fill, and a line read holds the CPU's bus 13 clocks (17
behind queued writes). Instruction spends 28% of its clocks there, Tree
22%, BMove/A 58%. A bench with the real bridge, controller and a chip
model (local/tests/linetrace, not tracked) reproduces 12/13/14 by the
SDRAM's row state and 17.2 behind a line write; about 9 of the clocks are
the SDRAM's own, the rest registering stages. No Apple document gives the
LC 475's RAM timing; the estimate noted above is 10 (4-2-2-2).

- **17. `swim2_memory` passes the machine's beat in the clock it selects
  it.** With SWIM2 defined (the board build) every RAM beat went through
  the floppy image arbiter's request register: one clock a line read. The
  bridge now sees the request in the selecting clock; the registers carry
  it from the next. Floppy clients are selected as before.
- **18. A line's second beat is acknowledged the clock the line turns
  valid** (`lc475.sv` `bus_tail_wait`). The first long word is
  acknowledged a clock before the bridge publishes the whole line, so the
  burst's look-ahead missed and the second beat took two more clocks.
- **After** (line read, clocks; arbiter in the path): row open 12.6 ->
  10.6, a new row every line 13.9 -> 11.9, behind a line write 17.2 ->
  16.2. Every long word of every fill is checked against the chip model.
- **Verified:** linetrace (18 configurations), run_cpu040 smoke/machine/
  profile/mmu. Not run: `tests/tb_swim2_memory.sv` (it needs
  `tests/tb_sdram.sv`, which is not in the repository), so the arbiter with
  floppy clients active is checked by reading only. Not yet on the board.
- **Left:** the request is registered in lc475 and again in the bridge (1
  clock); a read waits for the whole write FIFO, whose drain takes 7
  clk_ram a long word, and its read pointer crosses through an extra
  register (2-3 clocks behind writes).

## 19. A data-cache miss is answered before its victim is pushed

- **Board:** under Norton every RAM data read is a line fill; the engine's
  lookup states took about 5 clocks a miss on top of the bus (Instruction:
  11% of all clocks).
- **Before:** with a dirty victim the fill's end went to the push first
  (`E_PUSHV_B`), which takes `bo_line`, and the access then looked its own
  line up again (`E_S_XL` ... `E_S_DONE`): answered about 20 clocks after
  the line read with ideal memory, against at once for a clean victim. A
  read-modify-write got no shortcut with either victim.
- **Documentation:** MC68040UM 4.6.2: the dirty line goes to the push
  buffer and is written after the line read; the access does not wait.
- **Change** (`ap68040_dmu.sv`): the load's and the store's own-fill
  shortcuts apply with a dirty victim as well (also the last-beat one);
  the victim stays in the push buffer and is pushed from `E_IDLE` before
  the engine takes any other job. An unlocked, unsplit read-modify-write
  takes the load's shortcut, its write finding the way just installed. A
  split access keeps the old order (its second part may need the push
  buffer); a simulation check fails a fill that finds the buffer full.
- **A push that ends in a bus error** is now reported with the next DC2
  job, not the one whose fill evicted the line (no RAM here answers TEA).
- **After** (clocks a turn of `op / LEA 16(A1),A1 / DBRA`, ideal memory,
  every turn a miss): load 16.4 -> 12.5 dirty, 11.4 -> 11.1 mixed; store
  16.4 -> 14.5; `ADDQ.L #1,(A1)` 17.8 -> 15.0 dirty, 14.6 -> 11.8.
  `MOVE.L D0,(A4)` write misses 27.0 -> 23.0.
- **Verified:** tests/timing sets 1-4, run_cpu040 smoke/lc040/machine/mmu/
  profile, memsweep 360 of 360 (dirty evictions, split operands, the
  final memory image compared), linetrace with the real SDRAM path (a
  line read 0.3-0.5 clock slower on average, some now behind the push).
  Not yet on the board.

## 20. A load waits for a store by PA19-4, not the offset in the page

- **Before:** `st_line` matched a load in DC2 against the stores in EX and
  WB by PA11-4 only. A copy whose source and destination lie a multiple of
  4 Kbytes apart had every load wait for the store before it: `MOVE.L
  (A0),(A1)` 4 clocks.
- **Change** (`ap68040_dmu.sv`): the compare takes PA19-4.
- **After:** 2 clocks, as with any other destination. (The manual's 1
  needs both of the move's uops in one clock: DUAL, off in this build.)
- **What the tables do not give** (MC68040UM 10.1): write-back times
  ("system dependent"), so a store followed by a load of the same place,
  and unaligned operands (supposition 3). The bench's figures for those
  cases are sums or estimates of mine, not the manual's.
- **Verified:** tests/timing sets 1 and 2, memsweep 360 of 360.

## 21. The refill after a redirect: three clocks shorter

- **Documentation:** the MC68040 prefetches both paths of a conditional
  branch (7.x): Bcc 2 clocks taken, 3 not, whatever it did before; JMP
  (An) 3. This core guesses one path, and a redirect refilled the whole
  front: about 9 clocks from the redirect to AG.
- **Timing margin:** at this machine's 25 MHz the CPU's slowest path has
  about 14 ns to spare of 40 (the donor ran faster), so stages that only
  register can be passed with room.
- **Changes:**
  - `ap68040_fetch.sv` (`fa`, `rf0`): the redirect's own clock is the F0
    of its target. The cache, tag, BTB and I-ATC lookups take the target
    address in that clock, where the redirect first loaded `fpc` and F0
    ran the clock after.
  - `ap68040_useq.sv` / `ap68040_decode.sv` (`d_push`, `d_rec`): with no
    record waiting, the microcode ROM is addressed from the record D1 is
    pushing, not from `rq0` the clock after.
  - `ap68040_useq.sv` (`uo_v`, `uo_u`): with the uop queue empty the uop
    being formed goes to AG in that clock, not through `uq0`.
- **After** (clocks; the manual's figure last): alternating Bcc loop 18.6
  -> 15.6 (9); two-turn loop 18.4 -> 15.4 (8); DBRA's exit 14 -> 11 (5);
  `JSR (A2)` + `RTS` 16 -> 13 (8); `LEA` + `JMP (A0)` 14.3 -> 11.3 (5);
  `TRAP #0` + `RTE` 56 -> 49 (29); `NOP` 14.9 -> 11.9 a pair (8). Over the
  146 cases with a figure the excess over the manual fell from 228 clocks
  to 162; no case newly under its figure.
- **Tried and left off:** DUAL (1) leaves `MOVE.L (A0),(A1)` at 2 and puts
  `MOVE.L D0,D1` at 0.98; BTIC (1) does nothing for a wrong guess.
- **Verified:** tests/timing sets 1-4, run_cpu040 smoke/lc040/machine/mmu/
  profile, memsweep 360 of 360. Not yet on the board.

## 22. Counters for the CPU's own stalls (observation only)

- **Change:** `ap68040.sv` `dbg_perf` grows to 24 bits: conditional
  branches leaving EX and those guessed wrong, other wrong guesses,
  decoder redirects, refill clocks after a redirect, pacer holds, AG
  register waits, a DC2 load waiting for an older store (`ap68040_backend`
  `dbg_bp`, `ap68040_dmu` `dbg_perf[15]`). No timing change.
- **Board (Norton CPU, 2026-11-27):** refill after redirects is 14-17% of
  all clocks in Branches, Sort and Tree, about 6 clocks a redirect; Sort
  and Tree guess 22% of their conditional branches wrong. Search loses
  11.7% to AG waiting for an address register just loaded (no manual
  figure). A load behind a store costs under 1% everywhere.

## 23. Both paths of a conditional branch (the shadow)

- **Documented:** MC68040UM 1.x, "both execution paths of the branch are
  fetched and decoded to minimize refilling of the instruction pipeline";
  2.1, shadow registers that "can begin processing future instructions for
  conditional branches". Bcc takes 2 clocks taken and 3 not, DBcc 3 and 4,
  whatever happened before.
- **Before:** this core guesses one path and refills after a wrong guess:
  the target's words reach the queue 4 clocks after EX redirects, and the
  next instruction reaches EX 9 clocks after the branch.
- **Change** (`ap68040_fetch.sv` parameter `SHADOW`, `cpu040.sv` sets it;
  HLF only):
  - D1 (`alt_req`, `alt_pc`) asks, as it pushes a Bcc with a condition or a
    DBcc, for the path it did not choose; a request for a path already
    held, on its way or waiting is dropped (a loop asks every turn).
  - F0 fetches the request's half-line before the stream, except in the
    clock after F1 sent F0 to a BTB target (that fetch goes first; in the
    clock F1 does so, F0's sequential fetch is dropped anyway and a shadow
    fetch there is free). The chunk passes F1-F3 marked, is predecoded on
    the way, and F3 keeps it in one of four entries; a plain branch the BTB
    takes in it ends its words, flagged, with its target. A miss, fault or
    walk drops it: the shadow never starts a bus access.
  - The back end marks a redirect for a wrong guess as it leaves EX
    (`redir_br`, the ex_early redirect: no mode change, no exception). If
    an entry (or the shadow chunk in F3 that clock) holds the redirect's
    address, its words and predecode go into the queue in the redirect's
    clock and F0 goes on after them (the next half-line, or the flagged
    branch's target); the fetch after them is the lookahead, not a demand
    fetch.
  - Every back-end redirect empties the entries; so do CINV/CPUSH of the
    instruction cache, snoops and I-ATC flushes and installs (a chunk on
    its way then is not kept). The entries are a copy of what the cache
    answered, as the 68040's prefetch of both paths is: self-modifying code
    still needs CPUSHA (UM 4.5, 7.7).
- **After** (clocks; the manual's figure last): two-turn loop 15.4 -> 12.9
  (8); carry every other time 15.6 -> 13.1 (9); alternating BEQ 12.6 ->
  11.6 (9); LFSR-driven BCC 11.7 -> 10.8 (8); DBRA's exit after n turns
  about 2.2 less (n = 0: 11 -> 9.0, 5); `BNE.S` taken 4.5 -> 3.9 (2).
  Over the 168 cases with a figure the excess over the manual fell from
  298 clocks to 277; none newly under its figure. Slower: 64 different
  taken `BNE.W` in a row 2.14 -> 2.42 (2), not taken with a `MOVEQ` 4.39
  -> 4.69 (4): each one's other path takes an F0 slot. (Giving the stream
  F0 whenever the queue is empty fixes those two and loses about a third of
  the gains: 287.)
- **Left:** the fetch has one cache lookup a clock, shared by both paths;
  the 68040 fetches both at once. A wrong guess still costs the decoder,
  AG, DC1 and DC2 after the words arrive (EX at about R+6, the manual's
  R+1).
- **Off:** `SHADOW = 0`.
- **Verified:** tests/timing sets 1-4; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep 360 of 360. A planted fault (a shadow's words
  loaded one place out) fails 48 of 48 memsweep runs. Not yet on the board.

## 24. The shadow fetches only in slots the stream does not need

- **Found by** the board (build 15): Norton's Branches 0.893 -> 0.884, its
  refill share down 5 points of the clocks but nothing else up. The bench's
  64 taken `BNE.W` in a row (2.14 -> 2.42, no refill, no wrong guess) is
  the same: every other branch straddles a half-line, its target fetch
  brings the operation word alone, and the shadow took the next clock,
  which the stream needed for the extension word.
- **Change** (`ap68040_fetch.sv` `alt_go`): a request takes F0 only when F1
  holds a stream chunk with a BTB hit (F0's sequential fetch is dropped
  that clock either way: F1 follows the branch, or rolls back on a miss),
  when the stream would not fetch, or when the queue holds four words.
  (From the BTB hit, not the cache's tag compare, which would sit in front
  of F0's address.)
- **After:** the two straight runs back on their figures before entry 23
  (2.14, 4.39); excess over the manual on the 168 cases 277.0 -> 275.6,
  none under. Expected on the board: Branches back to about 0.893, Sort,
  Tree, Search as build 15.
- **Verified:** tests/timing sets 1-4; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep 360 of 360. Not compiled yet (to go with the next
  change).

## 25. A load's line fill answers it at its own beat

- **Documented:** MC68040UM 4.6.1: the line read buffer holds each beat,
  "where it is immediately available to the IU"; "during the period
  required to fill the buffer, other IU accesses that hit in the cache
  are supplied data". The 68040's line read is critical long word first.
- **Before:** a load that missed waited for the whole line: its fill
  answered it at the last beat. On the board, beats after the first take
  about 2.8 clocks each, so the load waited about 8 clocks for words it did
  not need, and DC1 was held (the engine had the cache's ports, `steal`)
  until the engine went idle, so nothing behind the load moved either.
- **Change** (`ap68040_dmu.sv`, parameter `EARLY_LD`, default 1):
  - The beat that completes a load's bytes answers it (its own fill, not
    split, no TCI so far, the victim's steps done, no pending push error).
    The engine gives the cache's read ports back then and stays on the
    bus; the line is installed at the last beat as before (or through
    E_FILL_INS), without answering again. A bus error on a later beat gives
    no exception and allocates nothing (7.6.1), as before.
  - While it waits, the engine counts as quiet: DC1 lookups go on, and
    loads that hit another line take the fast path. A lookup of the fill's
    set -- its own line or, for an operand across a line, the next --
    waits until the install has landed (a clock after it, `e_ig`), then
    hits as before. Stores still wait for the engine (`wb_fast` needs it
    idle).
  - A line installed in DC2's set after its lookup spends that lookup (its
    job looks again, E_S_XL) rather than filling the line a second time.
- **After** (`tests/timing` SUITE=4; ideal memory, then +WAITS=4
  +BWAITS=1, about the board's beats): a load miss stream 10.8 -> 9.5 and
  17.7 -> 14.8 clocks a turn; with a dirty victim 13.6 -> 13.1 and 21.0
  -> 19.5; a miss followed by its use and six instructions 16.8 -> 15.8 and
  21.5 -> 17.3; a second load from the line just filled unchanged. Excess
  over the manual on the 168 cases 275.6 -> 273.4; none under its figure.
- **Left:** an access to the line being filled waits for the install; the
  68040 serves it from the line buffer as its long word arrives.
- **Found on the way:** without the last two rules the memory sweep failed
  20 of 360 runs (a second fill of a line already there; an operand
  crossing into the fill's set read as its tags were written).
- **Off:** `EARLY_LD = 0`.
- **Verified:** tests/timing sets 1-4; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-180 (1,080 runs) pass. A planted fault
  (the answer without the arriving beat) fails 48 of 48 runs. Not yet on
  the board.

## 26. A jump turns the front end round from AG

- **Documented:** MC68040UM 10-20/10-21: JMP and JSR (An) take 2L + 1,
  (d16,An) 3L + 1; the target is formed in the <ea> calculate stage.
- **Before:** the front end cannot follow a jump through a register; the
  redirect came from EX/WB, four clocks after AG had formed the target,
  and the fetch of the target took four more. `JSR (A2)` + `RTS` 13
  clocks (8), `LEA 4(PC),A0` + `JMP (A0)` 11.3 (5).
- **Change** (`ap68040_backend.sv`, parameter `AGR`, default 1): a jump
  AG can see -- JMP (BR_EA: AG's own address) and JSR's second uop (BR_B:
  the scratch register JSR's first uop wrote in AG) -- that the front end
  did not predict turns it round as it leaves AG (`agr_go`): the target
  goes to the fetch, the uop goes on marked predicted to it, and the uops
  behind it (the one AG would take that clock, and the next clock's,
  before the front end's flush lands, `agr_q`) are dropped. The return
  stack goes back to what the jump left (each uop carries D1's snapshot);
  a JMP to the top of the stack spends that entry, as from WB (entry 14).
  It is only a prediction: EX compares the target it forms with the
  uop's and redirects if they differ, and a redirect from EX or WB in the
  same clock or later overrides it. Not for an odd target (EX takes the
  address error), an exception routine's uops, or with an EX redirect
  pending.
- **After** (clocks; the manual's figure last): `JSR (A2)` + `RTS` 13 ->
  9.9 (8); `JSR 0(A2)` + `RTS` 13.5 -> 10.4 (9); `LEA 4(PC),A0` + `JMP
  (A0)` 11.3 -> 8.2 (5); a call whose leaf returns by `MOVEA.L (A7)+,A0`
  / `JMP (A0)` 16.4 -> 13.4 (6), four deep 33.9 -> 30.9 (27). Excess over
  the manual on the 168 cases 269.4 -> 250.9; none newly under its figure.
- **Left:** the target's words still take four clocks to reach the
  queue; the 68040's figure assumes they arrive at once.
- **Off:** `AGR = 0`.
- **Verified:** tests/timing sets 1-4; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-60 (360 runs) pass. Not yet on the board.

## 27. A load of the line being filled is answered from the line buffer

- **Documented:** MC68040UM 4.6.1: the line read buffer holds each long
  word as it arrives, "where it is immediately available to the IU".
- **Before** (entry 25 left it): the first load of a missed line is
  answered at its own beat, but a second load of the same line waited in
  DC1 (its lookup stale) until the whole line was installed.
- **Change** (`ap68040_dmu.sv`, parameter `LB_LD`, default 1): while a
  fill finishes after its load's early answer, a load of the same logical
  line, in the same space, privilege and function code (`lb_va`, `lb_s`,
  `lb_fc`: the same page, so the same translation and cache mode), goes
  on from DC1 (`lb_adv1`) and DC2 answers it from the line buffer
  (`bo_line`) once the long words it needs have arrived (`bo_got`). Not
  with a store older than it in EX or WB (stores wait for the engine and
  are not in the buffer), a fill that has met a bus error or TCI so far, a
  victim still to push, a snoop in progress, a split, locked or MOVE16
  access. The load's lookup is marked spent (`x.ok` 0), so should the
  buffer not answer it, its engine job looks again after the install
  (E_S_XL), as for a lookup an install overtook.
- **After** (`tests/timing` SUITE=4 with +WAITS=4 +BWAITS=1, about the
  board's beats): a miss followed by the next long word of its line
  15.9 -> 12.6 clocks a turn; the other cases unchanged. Ideal memory:
  unchanged (the beats arrive back to back).
- **Off:** `LB_LD = 0`.
- **Verified:** tests/timing sets 1-4; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-60 (360 runs) pass. A planted fault
  (the answer from the wrong long word of the buffer) fails 6 of 120 runs
  (seeds 1-20): the sweep reaches the path, though not often. Not yet on
  the board.

## 28. The code sampler (observation only)

- **Change:** `ap68040.sv` parameter `PROF` (cpu040 sets it): a 16-bit
  LFSR ticks once in 65,535 clocks; the first instruction D1 starts after
  a tick is written to the next of four slots as {PC, operation word,
  next word}. The slots replace the last-trap capture in the perf
  snapshot (words 23-26). `scripts/perflog.py` polls the snapshot about
  every 8 ms and prints them as `P` lines (the counter rows keep their
  interval, and readers of the counters skip them);
  `scripts/perf_prof.py` prints the profile of a time window: the PCs by
  share of samples with their words, and the runs of nearby PCs (the
  loops). About 380 samples a second.
- **Purpose:** to see what code a test or the Mac OS spends its time in,
  and to check that code against the manual's figures on the bench (it
  is not a target to tune to).
- **Verified:** in simulation the samples match the program image (PC,
  operation word, next word); the tick is 65,535 clocks.

## 29. Exception entry and RTE

- **Documented:** MC68040UM 10.5: TRAP #n 16 clocks, an A-line
  (unimplemented) trap 16, RTE of a format $0 frame 13 (all with the
  handler's first fetch). Together: `TRAP #0` + `RTE` 29.
- **Before:** `TRAP #0` + `RTE` 49 clocks (29), `A-line` + `ADDQ.L
  #2,2(A7)` + `RTE` 51 (31). From a trace: the exception routine's first
  uop reached AG 6 clocks after the trap left WB (three cycles of
  back-file writes of the routine's operands, then the sequencer's start,
  then its emit); RTE's frame-length uop (RTEF) took two EX cycles while
  the SP update behind it waited for its result; and RTE redirected from
  WB, as every SR write does, so its return was fetched only after its
  last uop had gone through the whole back end.
- **Change** (`ap68040_backend.sv`, `ap68040_useq.sv`):
  - The routine starts during the back-file writes: `exc_go` comes two
    cycles before the last write, the sequencer may emit the routine's
    uop while the entry is still pending (`exc_mode`; the old stream
    still issues nothing), and AG takes it in the last write cycle
    (`xw_last`), loading it as the last write lands. The routine reads
    its operands in AG, a cycle later.
  - RTEF is a one-cycle EX operation (a 4-bit case on the format word).
  - RTE's last uop joins the AG redirect of entry 26 (`AGR`): AG reads the
    return PC its second uop loaded (the scratch register T2) once no
    older uop is to write it, and turns the front end round, for a
    format $0 or $2 frame. In EX, an RTE so predicted keeps the fetch
    (`rte_keep`: no WB redirect) when it changes only the CCR -- the SR's
    system byte stays as it is, so the uops behind it, decoded with the
    current S and M (A7 is chosen at decode), privilege, trace and
    interrupt mask, are still right; the restored CCR goes to the front
    flags in EX. Any other RTE refetches from WB as before.
- **After** (clocks; the manual's figure last): `TRAP #0` + `RTE` 49 ->
  40 (29); `A-line` + `ADDQ` + `RTE` 51 -> 42 (31); calls 4 deep with a
  `TRAP #0` + `RTE` leaf 78.4 -> 69.4 (57). Most of what is left is the
  two refills (the handler's and the return's, about 6 clocks each, open
  item 2) and the SP update's wait for RTEF. Excess over the manual on
  tests/timing sets 1-4 (172 cases with a figure) 216.3 -> 211.3; none
  newly under its figure.
- **Not changed:** `LINK` after `UNLK` (6.9 for 5 on the bench): the
  extra clocks are `LINK` waiting in AG for the A6/A7 `UNLK` loads.
  MC68040UM 10.1 gives each instruction's lead and base time but no
  figure for an address register written by the instruction before, so
  this is not counted as over the manual.
- **New bench cases** (tests/timing set 5, a set of its own so the
  stacks and lines it leaves do not change sets 1-4; self-checking: a wrong path
  ends in `BRA.S *`, a timeout): RTE restores the CCR the trap stacked
  (the handler changes Z, a Bcc follows the RTE); RTE into user mode, then
  `MOVE.L D7,-(A7)` must go to the USP (a second trap checks it).
- **Off:** `AGR = 0` turns off the RTE redirect with the jumps'.
- **Verified:** tests/timing sets 1-5; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-60 (360 runs) pass. Planted faults: the
  kept RTE without its CCR (set 5 times out), kept on any SR change (set
  5's user-mode case times out; lc040 and machine did not see it, hence
  the case), the routine one cycle earlier than its operands (lc040: a
  wrong frame). Not yet on the board.

## 30. A wrong guess turns the front end round in the clock it leaves EX

- **Documented:** MC68040UM 10.5: Bcc 2 clocks taken, 3 not; DBcc 3
  looping, 4 at the exit, "whatever happened before" (1.x: the 68040
  fetches and decodes both paths). Entry 23 left a wrong guess costing
  the decoder, D2 and the back end after the words arrive.
- **Before:** a mispredicted branch (or a jump the front end did not
  follow) set the redirect registers as it left EX (`ex_early`): the
  fetch, D1 and D2 saw it a clock later, with the branch in WB. From a
  trace of a DBRA exit: words in the queue at R+1, D1 R+2, D2 R+3, AG
  R+4, the branch having left EX at R.
- **Change** (`ap68040_backend.sv`): the redirect outputs (`redir_v`,
  `redir_pc`, `redir_br`, `fe_flush`, the return stack to restore) are
  the registered ones (`*_q`, for AG, WB, refetch and exception
  redirects) or, in the clock a wrong guess leaves EX (`ex_go = adv_ex
  && ex_early`), that redirect itself, unregistered; it wins over a
  registered one landing in the same clock (an AG redirect made the
  clock before, then on the wrong path), and an AG redirect is not made
  in its clock. Everything else stays where it was: `eredir_pend` holds
  AG's intake until WB's kill, and WB does not redirect again.
- **Tried and dropped:** deciding a Bcc/DBcc in AG when no older uop in
  flight writes the flags (or the DBcc counter), and turning the front
  end round from there (as entry 26's jumps). It fired, but a redirect
  that early mostly finds the other path not yet in the shadow entries,
  and the fetch's own lookup then takes longer than EX's redirect three
  clocks later, which finds it held: `BNE.S` taken 3.86 -> 4.09. Limited
  to paths the shadow already held it gained 0.1 clock over sets 1-4.
  What is left of a wrong guess is the front end's depth: queue, D1, D2,
  AG, DC1, DC2 before EX (the manual's R+1 would need a decoded copy of
  the other path).
- **After** (clocks; the manual's figure last): DBRA's exit after one
  turn 11.75 -> 11.25 (8), after seven 29.53 -> 29.27 (26); alternating
  BEQ loop 11.56 -> 11.06 (9); LFSR-driven BCC loop 10.79 -> 10.28 (8);
  ROL/BCC carry every other time 13.06 -> 12.54 (9); `PEA` + `RTS` 14.22
  -> 13.22 (9); `TRAP #0` + `RTE` 40 -> 39 (29), A-line 42 -> 41 (31);
  call 1 deep with a TRAP leaf 51.94 -> 49.94 (36). Slower: the two-turn
  `SUBQ`/`BGE.S` loop 12.80 -> 12.95 (8). Excess over the manual on sets
  1-4 211.3 -> 199.3; none newly under its figure.
- **Off:** none (the registered path is the old timing with `ex_go`
  held low).
- **Verified:** tests/timing sets 1-5; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-60 (360 runs) pass. Planted faults: D1
  and D2 not flushed with the unregistered redirect (sets 1 and 3 time
  out, machine stops, memsweep 48 of 48 fail); an AG redirect made in
  the clock of EX's (memsweep 38 of 48 fail; the bench and the directed
  tests did not see it). Not yet on the board.

## 31. A load miss: the bus a clock sooner, the answer in its beat's clock

- **Documented:** MC68040UM 10.1: a miss adds "the number of clocks for
  the memory access (first bus cycle if the operand access results in a
  line memory access)"; 4.6.1: the line read buffer makes the requested
  long word "immediately available to the IU".
- **Before** (a trace on ideal memory): a load that missed held DC2 two
  clocks before its line read reached the bus (E_S_START only copied
  DC2's lookup for E_S_ACT) and two after the beat with its long word (the
  answer registered as `e_dc2_done`, DC2 moving on the clock after), about
  4 clocks over the rule. Board: about 420,000 data line fills a second
  in Norton's busy window.
- **Change** (`ap68040_dmu.sv`):
  - `FAST_SSTART`: a cachable, unlocked load that is not split, not
    MOVE16 and not the PA_NS read has E_S_START's copy made as the job is
    scheduled and starts in E_S_ACT (not when a line goes into its set at
    that edge, which spends the lookup). A serialized read keeps
    E_S_START: it waits in E_S_ACT for the older instructions anyway, and
    retried a clock sooner it was counted twice by the VRAM read strobe
    (run_cpu040 profile caught it).
  - `FAST_ANS`: the beat that completes a load's bytes (EARLY_LD, all its
    bytes in that beat) releases DC2 in its own clock: `dc2_rdy`, and the
    operand taken from the bus for `ldata` and AG's capture. The answer's
    registered effects stay; when DC2 moved on with it, `e_dc2_done`
    stays clear and the lookup's update goes to the uop's next stage.
    That beat may also be the last clock of the fill's victim steps
    (`fv` = 3), which only uses what the stolen read already registered:
    with FAST_SSTART the first beat lands there.
- **After** (tests/timing set 4, ideal memory; the manual's figure
  last): a load miss with a clean victim 10.25 -> 8.30 clocks a turn (6);
  a miss and then the line's next long word 15.54 -> 9.57; a miss used at
  once with six `ADDQ` behind it 16.04 -> 15.04. A dirty victim's load
  10.77 -> 10.80 (its push is another path).
- **Bench note:** the set 4 store-miss cases are dominated by the
  replacement counter: it is global and steps once per line installed,
  and the walk comes back to each set every 64 lines, so a set's four
  lines tend to share a way and push each other (dirty) inside the timed
  loop. Their figures moved both ways with this load-only change (clean
  `MOVE.L D0,(A1)` 13.37 -> 17.53, dirty 15.04 -> 10.61) and are not a
  measure of a store miss until the cases are made robust. Excess over
  the manual on sets 1-4: 199.3 -> 201.7, all of it those store cases.
- **Off:** `FAST_SSTART = 0`, `FAST_ANS = 0`.
- **Verified:** tests/timing sets 1-5; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-60 (360 runs) pass. Planted faults: the
  answer's bytes taken from the beat's first byte (memsweep 44 of 48
  fail; the bench and the directed tests did not see it), the answer kept
  after DC2 moved on with it (machine stops, memsweep 46 of 48 fail).
  Not yet on the board.

## 32. A store miss answers DC2 at its last beat; DC1 frees what has no access

- **Documented:** MC68040UM 4.4.2: a copyback write miss reads its line
  "in the same manner as for a read miss", and the new line "is then
  updated with the write data"; 10.1: a miss adds the first bus cycle.
  4.1: the data cache's replacement counter steps once an access and once
  a replacement.
- **Before** (a trace on ideal memory): a store that missed held DC2
  through E_S_START, the line read, and E_FILL_INS, E_S_NEXT, E_S_DONE
  after the last beat, 12 clocks; DC2 then moved on with DC1 empty,
  because DC1 held any instruction, `LEA` included, while the engine was
  busy (`dm_hold1`), a bubble after every miss.
- **Change** (`ap68040_dmu.sv`):
  - `FAST_STDONE`: a store's own fill (FAST_STMISS) installs its line
    and answers DC2 at the last beat's TA, the store a hit in the way
    just installed (what E_FILL_INS, E_S_NEXT and E_S_DONE did, 3 clocks
    sooner). The install lands as the engine goes idle, two clocks before
    the store writes in WB; a dirty victim waits in the push buffer for
    E_IDLE as before. And a copyback store's job skips E_S_START as a
    load's does (FAST_SSTART's `ss_fast` now takes stores).
  - `FREE_DC1`: DC1 holds for the engine only an instruction with a
    memory access (`m1.v`); one with none goes on to DC2.
- **Bench change** (tests/timing set 4): the miss cases now empty the
  data cache (`CPUSHA DC`) before a 256-line fill and walk 64 lines, one
  a set. Before, the counter stepped a multiple of four times between
  two lines of one set 64 lines apart, so a fill of any length replaced
  one way a set and the walk's later lines evicted its own earlier ones
  (or hit lines of the case before): the "clean victim" store case was
  mostly dirty victims, and figures swung with unrelated changes. Now
  each walk line evicts a fill line, clean or dirty as named.
- **After** (set 4 with the new bench, HEAD -> this change; the manual
  6): store miss, clean victim 16.14 -> 12.38; dirty 24.14 -> 19.12;
  load miss, clean 9.22 -> 8.25; a miss used at once with six `ADDQ`
  17.22 -> 15.25; the line's next long word 12.22 -> 12.25; dirty-victim
  load 19.02 and `ADDQ.L #1,(A1)` 17.14 / 24.12 unchanged (the push and
  the read-modify-write's own path, still to do). Sets 1-3 and 5 as
  before (set 1 excess 50.7 -> 50.4).
- **Off:** `FAST_STDONE = 0`, `FREE_DC1 = 0`.
- **Verified:** tests/timing sets 1-5; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-60 (360 runs) pass. Planted faults: the
  released store a hit in the wrong way (memsweep 32 of 48 fail, a set 3
  timeout), DC1 letting memory accesses past a busy engine too (memsweep
  20 of 48 fail; the directed tests did not see either). Not yet on the
  board.

## 33. The line buffer answers from the arriving beat and just after the install

- **Documented:** MC68040UM 4.6.1: the line read buffer's data is
  available to the IU as it arrives.
- **Before:** on the board, build 32 (changelog 32) took Norton's Sort
  from 0.888 to 0.865, the one test that fell. Its hot code (sampled at
  $011BC486, 76% of the window) is a quicksort partition: `ADDQ.L #4,A3 /
  CMP.L (A3),D5 / BHI` up, `SUBQ.L #4,A2 / CMP.L (A2),D5 / BLS` down, a
  three-move swap. FREE_DC1 let the `ADDQ`/`SUBQ` leave DC1 during a fill,
  so the load behind it now passed DC1 on the line-buffer path (LB_LD)
  instead of waiting in AG. A 4-byte scan after a miss needs the line's
  last beat at its third load, and the buffer never answered that beat:
  it answered only beats already collected, and the last beat's TA ends
  the fill (the install, the engine idle). A load arriving in DC2 as the
  fill ended had its lookup spent too. Either way it took the engine's
  full lookup again (E_S_START, E_S_XL, E_S_XLW, E_S_XL2, E_S_ACT, E_S_RD,
  ...): about 11 clocks for a load the line buffer held.
- **Change** (`ap68040_dmu.sv`), `LB_BEAT`:
  - The line buffer's answer counts the beat arriving this clock with the
    collected ones (`lb_beat`), its long word merged from the bus.
  - In the clock after an answered load's fill installs its line
    (`lb_post`), a load of that line with a spent lookup is answered from
    `bo_line`, still whole, and no job is started for it (`lb_post_ans`
    in `dc2_slow`). Not with an older store in EX or WB, as for the
    buffer's answer.
- **Bench:** set 5 gains Norton's partition loop, its code and alignment
  as sampled: 2048 random longs (a fixed generator), one partition about
  their median, with the cache emptied first and with it warm and dirty
  from the copy; the result checked (every long below where A3 ended
  under the pivot, every one from it on not; else `BRA.S *`, a timeout).
  And three checked cases of a store into a line being filled and a load
  of what it stored (a miss, `MOVE.L D1,d(A1)`, `MOVE.L d(A1),D2` for d
  = 4, 8, 12).
- **After** (clocks for one partition, cache emptied first; build 31,
  build 32, this change): ideal memory 26,474 -> 28,202 -> 24,990;
  board-like memory (4 waits, 1 a beat) 31,566 -> 30,133 -> 28,333. Sets
  1-5 as before.
- **Off:** `LB_BEAT = 0`.
- **Verified:** tests/timing sets 1-5; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-60 (360 runs) pass; set 5 also with 4/1,
  2/2 and 1/0 waits. Planted faults: the arriving beat not merged into the
  answer (the machine test stops; set 5 times out with board-like waits;
  memsweep did not see it). Not caught by any test, kept as safeguards:
  `lb_post_ans` without its line match, and without the older-store
  exclusion -- nor, the same, LB_LD's own exclusion (unchanged): a store
  to the filling line cannot be past DC2 ahead of such a load (its lookup
  is stale until the install, and a store older than the miss would have
  allocated the line itself), and a load with a lookup spent otherwise (an
  ATC miss) is not lined up with that clock by any test. Not yet on the
  board.

## 34. The branch history table: 256 entries to 1024

- **Documented:** MC68040UM 10.5: Bcc 2 clocks taken, 3 not, whatever
  happened before (1.x: both paths fetched and decoded). This core
  guesses, and a wrong guess costs the front end's depth (entry 30), so a
  guess the table could have made right is a cost the manual does not
  have.
- **Before:** D1's Bcc table (the static rule, backward taken, inverted
  after two disagreements; entry notes in `ap68040_decode.sv`) had 256
  counters indexed by PC[8:1]. Code 512 bytes apart shares a counter, and
  branches that agree with the static rule count it back down: a run of
  64 different taken `BNE.S`, executed again a pass later, was guessed
  wrong about half the time (3.86 clocks, the manual 2), and the not-taken
  runs paid for counters other code had raised.
- **Change** (`ap68040_decode.sv`, `ap68040_backend.sv`, `ap68040.sv`):
  1024 counters indexed by PC[10:1] (the training address from EX widened
  to match): both copies, the LUT RAM D1 reads and the block RAM training
  reads.
- **After** (clocks; the manual's figure last): `BNE.S` taken 3.86 -> on
  its figure (2); `BNE.S` not taken in a row 3.78 -> (3); `BNE.W` not
  taken in a row 4.70 -> (3); `BNE.W` not taken / `MOVEQ` 4.39 -> (4);
  ROL/BCC loop, carry every other time 12.54 -> 10.53 (9); two-turn
  `SUBQ`/`BGE.S` loop 12.95 -> 12.25 (8). Excess over the manual: set 1
  50.4 -> 50.1, set 3 42.9 -> 35.9; none newly under its figure.
- **Left:** a branch the table cannot learn (data-dependent, or a pattern
  a 2-bit counter does not hold) still costs the front end's depth when
  guessed wrong.
- **Verified:** tests/timing sets 1-5; run_cpu040 smoke, lc040, machine,
  mmu, profile; memsweep seeds 1-60 (360 runs) pass. (A guess cannot
  change a result: EX checks every one.) Not yet on the board.

## 35. The dirty victim's push two clocks sooner; read-modify-write misses as a load's

- **Documented:** MC68040UM 10.1: a data-cache miss adds the first bus
  cycle; 4.6.2: a dirty victim goes to the push buffer and is written
  after the line read; 4.6.1: the requested long word is available as it
  arrives. An unlocked read-modify-write's read (ADDQ #,(An) and the
  like) is a load's; its write is a hit in the line just installed.
- **Before:** the push left E_IDLE through E_PUSHV_B (its request set up)
  and E_BUS (the request raised): two clocks before the BIU saw it, which
  a fill (E_S_ACT, entry 25) no longer spends. An unlocked
  read-modify-write miss went through E_S_START, and after its fill
  E_FILL_INS, E_S_ACT, E_S_NEXT and E_S_DONE: about 5 clocks a load or a
  store miss no longer spends (entries 25, 32).
- **Change** (`ap68040_dmu.sv`): FAST_PUSH: E_IDLE sets up the buffered
  victim's push and raises the request itself, as E_S_ACT does for a
  fill (the snooper finds the line in the push buffer that clock, in the
  queued push from the next, as before). FAST_RMW: an unlocked
  read-modify-write takes E_S_START's fast copy (ss_fast) and the load's
  last-beat answer (the line installed, the operand from the line, the
  lookup a hit in the way installed for the write in WB).
- **Bench** (set 4, 64-line walk; clocks an iteration, hit figure 6):

  | Case | Ideal before | Ideal after | Board-like before | Board-like after |
  |---|---|---|---|---|
  | load miss, dirty victim | 19.02 | 17.02 | 31.19 | 28.16 |
  | store miss, dirty victim | 19.12 | 17.12 | 31.03 | 28.11 |
  | ADDQ.L #1,(A1) miss, clean victim | 17.14 | 12.38 | 27.14 | 22.56 |
  | ADDQ.L #1,(A1) miss, dirty victim | 24.12 | 17.12 | 33.14 | 28.11 |

  Clean load and store misses unchanged (8.25, 12.38).
- **Left:** the push still waits one clock in E_IDLE after the fill
  (lb_post's answer needs that clock). The push's beats take two clocks
  each, with a dead clock after the first: that is the machine side (the
  store buffer and its acknowledge contract), whose real timing (MEMCjr)
  no document gives.
- **Off:** FAST_PUSH = 0 / FAST_RMW = 0 restore the previous paths.
- **Verified:** tests/timing sets 1-5, ideal and board-like (no timeouts,
  nothing newly under the manual); run_cpu040 smoke, lc040, machine, mmu,
  profile; memsweep seeds 1-60 pass. Planted faults: the RMW's write sent
  to the wrong way (memsweep 40 of 48 fail); the push to the wrong address
  (memsweep 28 of 48, set 5 timeout); the push buffer not emptied (set 1
  and set 5 timeouts, memsweep 28 of 48). The machine test caught none of the three. Not yet
  on the board.

## 36. The fetch BTB: 256 entries to 1024 (A90, 2026-12-16)

- **Why:** the fetch BTB (ap68040_fetch.sv, `BTB_AW` in ap68040_pkg.sv) was 256 entries direct-mapped and never resized with the history table (entry 34), so it covered 1 KB of code: taken branches 1 KB apart evicted each other, and each miss on a branch the decoder then guesses taken is a decoder redirect. In sim a 3 KB loop loses all 80 conflict redirects; the timing suite fits in 1 KB and does not change.
- **Cost:** about +4 M10K (four 512 x 54 arrays at three M10Ks each, against two each at 128 deep), no ALMs: the target-word RAMs and MLAB valid bits are dead with BTIC=0. BTB_AW 9 would cost no M10K.
- **Board (A90 vs A88):** Norton Video .945 -> .949 (Rects .829 -> .834, CBits S/A .995 -> 1.01, CBits S/M .789 -> .796), CPU unchanged at .900; Speedometer Graphics .889 -> .890, Mono 7.349 -> 7.334 s.
- **Looked at, not kept:** LOOP_PRED=1 (about +427 ALMs, sort partition 1.5% slower, cannot help the unrolled kit rows); the A89 counter trial (a counter crossing the threshold jumps to the far end: neutral on the board, patch in local/patches/A89-bht-counter-farend.patch); DBcc through the history table (DBRA fall-out 5.00, below silicon's 5.56).

## 37. A store that misses in the set a fill is filling goes on (SAME_SET_ST, 2026-12-16)

- **Why:** DC1 treats a lookup of the set an early fill (EARLY_LD) is installing in as stale, so a store to that set waited in DC1 for the whole fill, then the install clock, a quiet re-read, DC1 -> DC2 and E_IDLE: 5 idle bus clocks before its write-allocate. A `MOVE.L (A0)+,(A1)+` copy whose source and destination lie a multiple of 1 KB apart (the kit's sort setup: $78000 -> $7C000) met it on every line. Kit 2's miss rows add up to the copy's cost a line on silicon (12.68 + 17.48 + 3 x 5.06 = 45.4) but not on the core (47.9 summed, 54 measured).
- **Change:** a copyback store miss of another line than the fill's (a stale miss stays a miss: the install adds only the fill's line) goes on to DC2; that fill's install doesn't spend its lookup, and E_IDLE's FAST_STMISS picks the victim from the live valid bits. A hit, a miss of the fill's own line, and the clock after an install still wait; a victim restore after TCI or a bus error still spends the lookup. Only registered terms reach `dm_hold1`. About 15-20 ALMs.
- **Sim (+SB=1 +WAITS=2 +BWAITS=1):** copy rows (tests/timing set 5, new) 25,029 -> 23,826 and, after a dirty 4K, 27,728 -> 26,708; a read-then-allocate line 54 -> 51 clocks (R 13, idle 2, A 13, idle 1, P 13, idle 9). The 2 idle clocks left are FAST_STMISS's own request latency; an allocate requested at the fill's last TA would take them (30-50 ALMs, not done). Kit miss rows (profile-sdram 19-26) unchanged. Timing sets 1-5 in four bus configurations, smoke, mmu, machine, lc040, profile-sdram and 2,300 memsweep runs pass.
- **Watch:** DC1 paths in the timing report (`ss_q` is fed from the hit and the translated address). The TCI/bus-error restore path is not exercised by any test.

## 38. The same-set store's allocate asked for at the fill's last TA (ALLOC_PRE, 2026-12-18)

- **Why:** after entry 37 a read-then-allocate copy line still had 2 idle bus clocks between the read fill's last TA and the allocate's TS: E_IDLE's clock, where FAST_STMISS sets the fill up, then the BIU's request clock. PRE_PUSH (entry 35) already asks for a dirty victim's push back to back at an early fill's last TA.
- **Change:** while an early fill is on the bus with DC2 holding a SAME_SET_ST store (`m2_ssm`, its set the fill's), no push waiting and nothing older than the store but loads in EX and WB, the DMU asks for the store's line read from registers (`ap_pre`, a third `b_breq` source beside the engine's and `pp_pre`), the way it picks (`ap_tln`) worked out from the set's valid bits with the install laid over them. The BIU starts it at the last TA (B2B); E_IDLE takes the grant before any other job (`ap_take`), as FAST_STMISS would have, already granted. Nothing else can come first in that clock (wb_slow, ex_wq, mt_v and the MOVE16 stores cannot rise at that edge); a kill at the TA edge or in E_IDLE leaves the granted fill running as a killed job, as one killed on the bus. A sim check fails the run if a grant reaches E_IDLE where E_IDLE would not have taken the store (a kill aside) or would have picked another way.
- **EARLY_ST in the victim's last step:** with the TS a clock sooner the victim steps (fv 1-3, started in E_IDLE) were still on their last step at the store's first beat, so EARLY_ST (which waited for fv 0) no longer answered the store there and the push after the allocate lost its B2B start: half the gain. EARLY_ST now also answers in the clock of fv 3 (not frozen): the victim goes into the push buffer and its way invalid at the same edge the store is answered as a hit in that way.
- **Sim (warm clocks, before / after):** copy 8K and copy 8K after a dirty 4K (tests/timing set 5): `+SB=1 +WAITS=2 +BWAITS=1` 23,826 / 23,024 and 26,708 / 26,028 (a read-then-allocate line 51 -> 49 clocks: R 13, A 13 B2B; the 161 read-push-allocate lines unchanged); ideal memory 18,559 / 18,141 and 20,229 / 19,739; `+WAITS=2 +BWAITS=1` 27,242 / 26,440 and 30,453 / 29,773; `+WAITS=4 +BWAITS=1` 29,842 / 29,040 and 33,535 / 32,855. With ideal memory only, the EARLY_ST change also answers store misses whose first beat comes during fv 3: set 1 "D-cache write miss" 1,152 -> 959, set 4 store miss clean / dirty victim 730 -> 474 and 1,160 -> 963 (64 iterations); with any wait state the beat comes later and nothing else in sets 1-5 changes but cold first passes. Kit rows (profile-sdram, the silicon comparison) identical, the whole profile output byte for byte.
- **Tests:** tests/timing sets 1-5 in four bus configurations (only the rows above); smoke, mmu (30), machine (2), lc040 (98), profile-sdram PASS; memsweep plain seeds 1-120 (720 runs), M16=1 seeds 1-40 (240), M16=1 IRQ=200 seeds 1-40 (240), M16=1 IRQ=100 seeds 41-80 (240), and a stress variant (gen.py weighted to memory-to-memory MOVE, OPS=3000) seeds 101-140 plain and 201-230 with M16 and IRQ=200 (420 runs): all pass. Coverage is thin: a sim-only counter saw 134 early allocates in the 1,440 standard runs and 89 in the 420 stress runs (EARLY_ST in fv 3: 5,124 and 3,658). A planted fault (the take not loading `f_tag`) fails 12 of 120 stress runs (seeds 101-120). The kill paths through `ap_take` and the BIU not granting at the TA (the fetch taking the B2B) are not known to be exercised.
- **Cost:** estimated 40-55 ALMs (the `b_breq` mux's third source, about 40 bits, most of it; `ap_pre`'s AND; two flops of `ap_tln`), not checked in a fit report. `b_req`/`b_breq` now depend on DC2's record and the m3/m4 kinds (registers): check the BIU request paths in the timing report.

## 39. Counters for what a wrong guess finds in the shadow (observation only, 2026-12-18)

- **Why:** entry 30's AG Bcc decision gained only 0.1 clock on sets 1-4 even limited to paths the shadow held, and on the board Mono still spends 18% of its clocks refilling after redirects (19% of its conditional branches guessed wrong, A88). Whether its wrong guesses find their path in the shadow decides between retrying the AG decision and improving the shadow's coverage.
- **Change:** `ap68040_fetch.sv` `dbg_sx` (through `dbg_f[191:186]`, `ap68040` `dbg_pev[63:58]`, `cpu040` into `perf_counters` input `shadow`) ORed into counters 58-63, which count nothing with VRAM in the SDRAM (vram_ddr3 not built): 58 back-end redirects for a wrong guess (`redir_br`: Bcc/DBcc and also jumps and returns, which never ask for a shadow), 59 those that loaded a shadow entry, and for the rest the path 60 on its way in F1/F2, 61 its request still waiting for F0, 62 nothing held or waiting for any path (the remainder: other paths held); 63 shadow chunks dropped in F1 (cache miss, uncachable, fault, walk). Taken in the redirect's clock and compared the clock after, off the redirect path. `scripts/perf_report.py` prints the breakdown and the share of conditional wrong guesses found, when c50-c55 hold these counts. No timing change.
- **Sim (tests/timing):** SUITE=3 2,472 redirects: found 1,929, on its way 103, waiting 195, nothing held 195, dropped chunks 121; SUITE=4 458: found 136, nothing held 292, dropped chunks 261; profile-sdram 156: found 155; all PASS.
- **Cost:** about 45 flops and two 31-bit compares, estimated 40-60 ALMs; not checked in a fit report.

## 40. AG takes the target during the backend flush (A96)

- After an EX redirect, WB kills the younger stages before its registered flush. With SKID off and no new front-end flush, AG can accept the first target uop in that clock. The operand reads follow the same enable. Simulation checks the PC and that the old stages are empty.
- Timing sets 1-5 (+SB=1 +WAITS=2 +BWAITS=1) vs A95: no slower rows. Sort partition 26576 -> 26198 clocks cold, 26117 -> 25700 warm and dirty. Smoke, LC040, MMU and machine passed.
- Board: Norton CPU .905, Branches .990, Instruction .792, Sort .934, Tree .915, Search .824.

## 41. Instruction fetch takes TA directly and restarts on fill completion (A97, reverted)

- Restored A96 RTL after a Speedometer heap failure on A97. Cause unknown. Kept timing suite 7 and the profile counter checks.

- Fetch uses the BIU's same-clock read data and successful termination. Errors still arrive registered. A live cacheable fill starts F0 on the final beat. The burst wraps to a long word outside the requested suffix, so F1 uses only words written earlier.
- Timing suites 1-5 vs A96 (+SB=1 +WAITS=2 +BWAITS=1): 193 warm rows unchanged, 152 cold faster, eight slower (up to 16 clocks on A-line trap/RTE). Suite 7 cold 8K stream 9721 -> 8697 clocks, warm 8277 -> 8128. Warm branch chains improved at all four offsets with these waits. At zero waits offset 0 slowed 2565 -> 2692 clocks.
- Board: Mono 7.321 -> 7.237 s, Two 8.024 -> 7.961 s. Norton Video .951 -> .959, Lines .784 -> .798, CBits S/M .801 -> .811. CPU unchanged except Search .824 -> .822.

## 42. Start predecode on an instruction cache hit (A98)

- With half-line fetch and BTIC off, a hit feeds the predecode ROM directly when F2 is empty. A stalled F3 repeats its ROM address. Fill and bus timing remain as in A96.
- Timing suites 1-5 and 7 vs A96 (+SB=1 +WAITS=2 +BWAITS=1), excluding empty markers: 51 of 193 warm rows faster, two dirty victim rows one clock slower. Four cold regressions, worst +25 clocks on sequential not-taken BNE.S. Sort partition 26198 -> 25776 clocks after cache clear and 25700 -> 25323 warm dirty. LEA/JMP 259 -> 227 over 32 jumps. Suite 7 warm branch chains save 63-64 clocks at all offsets with these waits and at zero waits.

## 43. Reuse the sequential lookup for a predicted target (B00)

- With half-line fetch and BTIC off, a predicted branch, call or return can start the target lookup in F1. Shadow requests retain priority. Plain branches to the same or preceding cache set keep the normal restart. Without both exclusions, short DBRA loops already faster than the LC 475 gained more clocks.
- Timing suites 1-5 and 7 vs 9ad42d4 (+SB=1 +WAITS=2 +BWAITS=1): 10 warm and 13 cold rows faster, none slower. JSR (A2) / RTS 284 -> 255 clocks for 32 pairs. Warm BRA.S chains saved 190-193 clocks per 320 branches. Sort and the DBRA self loops were unchanged. Suite 8 checks nested calls and returns at eight alignments.

## 44. Overlap aligned copyback RMW execution with line fill (B01)

- Unlocked, aligned long-word operations can take the operand at the requested beat. WB waits for the installed line and uses the normal hit path. Only plain stores may merge into the fill buffer. Set EARLY_RMW=0 for B00 timing.
- Kit 2 ADDQ.L #1,(A1) miss, clocks per line (clean/dirty), profile-vsdram +SCAN=640: B00 22.00/23.89, B01 18.89/20.33, LC 475 19.40/17.46. Board stability unverified. See docs/EARLY_RMW_A81_CRASH.md.

## 45. Use the installing way for a waiting copyback store (B02)

- SAME_SET_ST now lets a plain store to the load's own line leave DC1 when the successful fill writes the tag. WB writes the cache normally.
- Suite 5 checked store/read at +4/+8/+12, SB=1 WAITS=2 BWAITS=1, copyback warm clocks per line: 30.36 to 28.36 at all three offsets. Write-through unchanged. FILL=1 in tests/memsweep exercises partial and full stores with readback.

## Considered, not done: the decoded shadow path (both Bcc paths decoded)

- **Documented:** MC68040UM 1.x, 10.5: the 68040 fetches and decodes both
  paths of a conditional branch; Bcc costs 2 clocks taken, 3 not, with no
  guessing. This core guesses (static rule, the history table of entry
  34) and fetches the other path (entry 23, the shadow), but a wrong guess
  still refills the decoder: about 4.2 clocks a redirect on the board.
- **Measured** (board capture of build 24, per Norton test, 2026-11-29):

  | Test | Wrong guesses /1000 instr | Decoder redirects /1000 | Clocks refilling |
  |---|---|---|---|
  | Branches | 40 | 11 | 11% |
  | Instruction | 0 | 0 | 0.1% |
  | Sort | 59 | 15 | 13.5% |
  | Tree | 59 | 37 | 14% |
  | Search | 13 | 5 | 3.6% |

- **Predicted gain:** with the other path decoded a wrong guess costs
  about 1 clock, so about three quarters of the conditional branches'
  refill goes (the decoder's own redirects stay). Sort about +9% (0.910 ->
  ~0.99), Tree +7% (0.894 -> ~0.95), Search +2% (0.801 -> ~0.82), Branches
  about +3% (the arithmetic says +7%, but a book-exact core should land
  near the Quadra 700's 1.00 on a test that runs from the cache: more
  than that would be an over-fast path). Norton CPU overall about +0.015
  to +0.02 (0.898 -> ~0.915). A history-based predictor was also weighed
  and set aside: Sort's partition compares random data with the pivot and
  no predictor learns it; it would be a better guess, not the documented
  method.
- **Why not:** room. The fetch shadow alone cost 971 ALMs; a second decode
  path and its decoded state are estimated at 1,500-2,500. The build is at
  39,348 of 41,910 ALMs (94%, 2,562 free), and the SE/30-method floppy
  port, wanted on this machine, needs about 1,200. Moving VRAM to SDRAM
  would free less than `vram_ddr3`'s 2,527 ALMs (its clock crossing, an
  arbiter port and part of the scanout remain; net perhaps 1,000-1,800,
  unmeasured) and costs graphics speed. Both together would put the chip
  at 97-99%, where timing closure is in doubt. About 2 points of Norton
  CPU are not worth the floppy. Decided with Daniel 2026-11-29: leave the
  branches as they are; the room goes to the floppy.

## Tried, not kept: global history in the Bcc table (2026-12-16)

- **Why:** the board's A88 Speedometer Mono profile (local/shots/perf/report_a88_mono_run2_cursor_aside.txt) spends 18% of its clocks refilling after a redirect, with 19% of conditional branches guessed wrong. The hardware kit has the core paying far more than a real LC 475 for a branch no table learns: alternating BEQ loop 15.04 against 10.62, LFSR-driven BCC 10.50 against 8.62. The decoded shadow path (below) stays out of reach: the build is at 41,338 of 41,910 ALMs (99%).
- **The board's 15.04 is a phase, not the depth alone:** the bench runs the same loop at 11.06. Its counter sits at 1 in one phase and crosses 1 and 2 in turn in the other, so the board guesses wrong every time and the bench every other time.
- **Tried (patch in local/tests/ghb_selector_attempt.patch):** GHB, the last 1-8 conditional Bcc outcomes (D1's own guesses, reloaded from the back end's real outcomes at every flush, EX training with the history it was guessed with). First XORed into the top of the index: the sort partition 14% slower from aliasing with code nearby. Then as a selector of 2**GHB counters in each entry (no new aliasing): every branch row better (alternating BEQ 11.06 -> 10.01, the two-turn SUBQ/BGE loop 12.25 -> 9.98, ROL/BCC every other time 10.53 -> 9.03, LFSR with GHB 2 10.28 -> 9.99), but the sort partition was still 9-14% slower. Wrong guesses there barely changed (1012 -> 1039); decoder redirects went from 8 to 2134. The fetch BTB keeps no history, so a guess that changes with the history disagrees with the fetch each time it changes, and each disagreement is a decoder redirect (about 4.7 clocks). Following the BTB when the counter is weak cut them to 1407 (still 9% slower) and made a combinational loop through D1's consume logic.
- **Left:** a history predictor here would need the fetch BTB to see the same history, or a chooser that keeps random branches on one stable guess. Neither fits the room.
