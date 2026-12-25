# Performance work: what worked, what didn't, what's next

Updated 2026-12-22 (B04 board results). Work is paused at B04 for the first release. Details in [AP68040_changelog.md](../AP68040_changelog.md).

## Goal and rules

- Match a real 25 MHz LC 475. Visible target: Speedometer 4.02 Graphics ratio >= 1.00 in all five colour modes (Mono, Two, Four, Eight, Sixteen) against the Quadra 605 reference times (6.907 / 7.634 / 8.696 / 10.589 / 13.580 s, `local/speedometer-scores.xlsx` sheet Reference).
- Do not build paths faster than silicon. The MC68040 User's Manual figures (section 10) and the real-hardware test kit (Dec 9 LC 475 captures, `docs/REAL_HW_TEST_KIT.md`) are the reference. Being too fast is a bug, but for now speed comes first.
- Not allowed by policy: pacer holds to slow things down, a CPU clock raise, DUAL issue, a ROM line cache.
- B01 with compact counters used 40,523 of 41,910 ALMs (97%) with +0.395 ns worst setup slack. Under 1 ns negative setup slack is acceptable on dev builds.

## How to measure

- **Board:** every test build goes to the bedroom MiSTer's `_Alt-II` folder via `scripts/push-core.ps1` (A-numbered tags). Record Speedometer runs (R rows) and Norton System Info (N rows) in `local/speedometer-scores.xlsx`. Bedroom runs follow a fixed procedure and repeat well, so the last run is a valid baseline. The user trusts Norton subtest deltas more than Speedometer. Standard config: 480p, 100 MB (36 MB in recent rows), 32-bit, 128K disk cache.
- **Board counters:** `rtl/perf_counters.sv` plus `scripts/perflog.py` (capture) and `scripts/perf_report.py` (report), and `scripts/perf_prof.py` for the code sampler (entry 28). `docs/PERF_COUNTERS.md` documents them. Stall counters 50-57: conditional branches, wrong guesses, decoder redirects, refill clocks, pacer holds, AG waits, load-behind-store. A94 counters 58-63 measure shadow coverage at EX. For A95 use `--early-shadow` (see PERF_COUNTERS.md).
- **Sim (WSL, Verilator):** `tests/timing` (manual-figure clocks, SUITE 1-5; `local/tests/run_t.sh` for the copy rows); `tests/run_cpu040.sh smoke|lc040|machine|mmu|profile|profile-sdram|profile-vsdram`. profile-sdram's "kit method" rows compare with silicon. Only profile-vsdram models VRAM as the hardware has it. `tests/memsweep` is the random regression; plant a fault to prove that a new path is covered.

## Score history (bedroom, Speedometer Graphics / Mono s / Norton CPU / Norton Video)

| Build | Change | Graphics | Mono s | CPU | Video |
|---|---|---|---|---|---|
| A30 | store buffer, VRAM posting off | 0.704 | | | |
| A37 | store fast path | 0.743 | 9.21 | .738 | .760 |
| A41 | RAM/ROM line-fill bursts | 0.75 | 9.2 | .754 | .781 |
| A46-A51 | MOVE16 fast paths, early stores, VRAM line burst | 0.776 -> 0.813 | 8.27 | .815 | .934 |
| A84 | FAST_NSRD (frame-buffer reads) | 0.887 | 7.353 | .892 | .941 |
| A88 | PRE_PUSH back on | 0.889 | 7.349 | .900 | .945 |
| A90 | fetch BTB 1024 | 0.890 | 7.334 | .900 | .949 |
| A91 | SAME_SET_ST | 0.890 | 7.319 | .900 | .949 |
| A92 | ALLOC_PRE | 0.889 | 7.328 | .898 | .952 |
| A96 | AG restart | 0.892 | 7.321 | .905 | .951 |
| A97 | earlier instruction fetch (reverted) | 0.896 | 7.237 | .905 | .959 |
| A99 | board run, source revision unconfirmed | 0.914 | 7.129 | .913 | .961 |
| B00 | predicted target lookup | 0.914 | 7.135 | .913 | .963 |
| B01 | aligned copyback RMW, compact counters | 0.916 | 7.132 | .913 | .963 |
| B02 | waiting copyback store released at line install | 0.916 | 7.121 | .913 | .963 |
| B04 | shorter scanout grant path, smaller counters (no CPU change) | 0.915 | 7.104 | .913 | .963 |
| B10 | first release candidate (no CPU change), living room MiSTer | 0.916 | 7.101 | .913 | .964 |

B10 at 36 MB: 7.101 / 7.804 / 8.439 / 9.814 / 12.635 s, average ratio 1.027, Benchmark Mix 0.954. Level with B04.

B04 at 36 MB: 7.104 / 7.800 / 8.483 / 9.806 / 12.593 s, average ratio 1.027, Benchmark Mix 0.954. Mono and Two remain 197 and 166 ms over reference. Fit and timing passed.

B01 at 36 MB: 7.132 / 7.839 / 8.449 / 9.783 / 12.614 s, average ratio 1.026. Mono and Two remain 225 and 205 ms over reference. No crashes reported. The B01 Norton screenshot shows both B00 and B01 relative to the Quadra 700.

A99 colour times 7.129 / 7.863 / 8.479 / 9.815 / 12.610 s, average ratio 1.024. Mono and Two need another 222 and 229 ms respectively. Norton Branches 1.00, Instruction .793, Sort .959, Tree .925, Search .828. The local direct predecode commit is labelled A98.

A92 Speedometer ratios: Mono 0.943, Two 0.950, Four, Eight and Sixteen above 1.0 (colour average 1.004). Speedometer's CPU score was 1.40 through A51 and 1.03 from A84 on; the cause is not recorded here (the pacer, entries 3-4, holds instructions to their manual clocks). For reference, a real Q605 scores Graphics 1.00 and CPU 0.88.

### B10 beside the real LC 475

Speedometer 4.02's own comparison window, 2026-12-25: B10 and the `LC475` record in `Machine Records Master`. Quadra 605 = 1.0. The real machine ran only the 8-bit colour test.

| Test | B10 | Real LC 475 | Difference |
|---|---|---|---|
| Benchmark Mix average | 0.95 | 1.01 | -6% |
| Towers | 1.06 | 1.01 | +5% |
| Permutations | 1.03 | 0.98 | +5% |
| Puzzle | 0.98 | 1.02 | -4% |
| Quicksort | 0.96 | 1.00 | -4% |
| KWhetstones | 0.93 | 0.99 | -6% |
| Int. Matrix | 0.94 | 1.00 | -6% |
| Queens | 0.91 | 0.98 | -7% |
| Dhrystones | 0.96 | 1.08 | -11% |
| Bubble Sort | 0.89 | 1.00 | -11% |
| Sieve | 0.87 | 1.02 | -15% |
| 8-bit colour | 1.08 | 0.99 | +9% |
| CPU | 1.05 | 0.88 | +19% |
| Graphics | 0.92 | 1.01 | -9% |
| Math | 4.43 | 4.69 | -6% |
| PR | 1.24 | 1.16 | +7% |

## What worked

CPU (ap68040, `rtl/ap68040_faster/rtl`):
- Pacer: instructions take at least their manual clocks (entries 3, 4, 10). This was for accuracy, not speed.
- Data cache misses: store miss 22 -> 15 clocks (5); answered before the victim's push (19); the bus a clock sooner and the answer at the load's own beat (25, 31); a store miss answered at its last beat (32); line buffer answers from the arriving beat (27, 33); dirty push two clocks sooner, RMW misses handled as loads (35); a same-set store goes on during a fill (37, SAME_SET_ST); its allocate asked for at the fill's last TA (38, ALLOC_PRE).
- Cross-line operands and stores: second lookup in DC1 (1, 2, 6). Caches sized to the 68040's 4 KB (7).
- Front end: queue 8 -> 16 words (8), half-line fetch (9), BTB-place wait (11), refill after a redirect 3 clocks shorter (21), shadow fetch of a Bcc's other path (23, 24), jumps redirected from AG (26), a wrong guess redirects in the clock it leaves EX (30), branch history table 256 -> 1024 (34), fetch BTB 256 -> 1024 (36, A90).
- Smaller fixes: exception stacking through the D-cache (12), return stack restored after exceptions (13, 14), PEA/JSR (An) scratch wait removed (15), byte compare for loads next to stores (16), load-after-store matched by PA19-4 (20), exception entry and RTE (29).
- DMU fast paths (A84-A88): FAST_NSRD (frame-buffer read), FAST_M16RD and FAST_M16ST (MOVE16), and PRE_PUSH. These brought the big step from 0.81 to 0.89 Graphics, together with the A52-A83 work between them.

Machine side:
- Store buffer with VRAM posting off (A27/A30). Posting VRAM stores hung the machine (A28, A29).
- RAM/ROM line-fill bursts (A41), the VRAM read fast path (A39, which needed a kill fix after A38 crashed), VRAM stores retiring at TA (A40), and the VRAM line-read burst on line-cache hits (A50).
- `swim2_memory` passes the beat in its select clock, and a line's second beat is acked when the line turns valid (entries 17, 18).
- VRAM moved to SDRAM (`VRAM_SDRAM=1` in the qsf).

## What didn't work (don't retry without a new idea)

- **AG Bcc decision** (entry 30): deciding Bcc in AG when no older uop writes the flags. Unrestricted it was slower (BNE.S taken 3.86 -> 4.09), because the early redirect finds the other path not yet in the shadow. Limited to paths the shadow held, it gained +0.1 clock over sets 1-4. Blocked on the shadow-coverage measurement below.
- **Global history in the Bcc table (GHB)** (changelog "Tried, not kept"; patch in `local/tests/ghb_selector_attempt.patch`): the fetch BTB has no history, so decoder redirects went 8 -> 2134 and sort ran 9-14% slower. Sort's partition compares random data; no predictor learns it.
- **LOOP_PRED**: +427 ALMs, sort 1.5% slower.
- **Bcc counter far-end trial** (A89): neutral.
- **DBcc through the BHT**: 5.00 clocks, faster than silicon's 5.56. Rejected.
- **Fill passes push**: there is only one push buffer, so it has nothing to act on.
- **RMW write merging** (A81): passed simulation but corrupted the Mac OS heap on hardware. B01 forwards aligned long words and holds the write until installation. See `docs/EARLY_RMW_A81_CRASH.md`.
- **VRAM store posting** (A28/A29): hangs.
- **PRE_PUSH** crashed in A83 and was fixed by store_holds (da239c9); it is on since A88.
- **Decoded shadow path** (both Bcc paths decoded): the only lever that closes Mono's gap alone (~7%), but it needs 1,500-2,500 ALMs and there is no room. Decided against on 2026-11-29 (the room went to the floppy).

## Where the time goes now

- Mono (A88 board profile `local/shots/perf/report_a88_mono_run2_cursor_aside.txt`): IPC 0.30; refill after redirects 18.2% of clocks, pacer hold 15.5%, AG register wait 5.1%; 19.2% of conditional branches guessed wrong, 51 wrong guesses and 30 decoder redirects per 1000 instructions, about 7.3 clocks per redirect. The code is spread out: the A-trap dispatcher at 408099B0 is 15.6% of samples, plus short calls and returns, and app code in RAM.
- Kit rows, ours vs silicon (clocks per line): dirty store 19.17 / 17.48, dirty read 14.21 / 12.27; clean store 18.45 / 17.58, clean read 13.50 / 12.68; copy line 49 / 45.4. `ADDQ.L #1,(A1)` miss is still 4-6 clocks slow.
- A92 lost slightly on Norton Search (.822 -> .809), CBits S/M (.796 -> .782) and Mono (+9 ms). The suspect is ALLOC_PRE taking the bus ahead of a waiting instruction fetch.

## What's next (in order)

1. **A97 heap crash: not seen on B10, cause unknown.** After three Mono and three Two runs and a save, A97 faulted on the way back to the Finder. MacsBug found a corrupt free master pointer list; when it went bad is unknown. The Machine Records file on bedroom became unreadable, but not from the heap corruption: all 65 records and the resource map were written correctly, and only the directory kept the length from before the save (103,109 bytes instead of 104,707), because the crash came before the Mac updated it. Repaired on bedroom's disk image on 2026-12-25. B10 passed six heap checks around a full run, two saves and the quits after them (2026-12-25). If it comes back, check the heap before the save and straight after it, and keep the saved file.
2. **B01 aligned RMW.** Compare Kit 2 at 36 MB with B00 (clean/dirty ADDQ misses 24.22/23.70 clocks). Check the heap through Speedometer colour tests, save and close. B00 overall was flat vs A99, with Two at 7.845 s. Copyback JSR (A2)/RTS took 8.00 clocks vs A99 8.97 and silicon 10.07.
3. **Split A92's losses:** gate `ap_pre` (ap68040_dmu.sv ~1474) off while the fetch has a bus request pending, or build with EARLY_ST's fv-3 term off, to see which half moved Search and CBits.
4. **Dirty writeback.** A95 profile-vsdram +SCAN=640 saw two idle clocks after 504 of 512 dirty store pushes. A95 board Mono and Two spent under 0.002% of clocks in these gaps with zero extra RAM line write data clocks. Revisit only for memory-heavy workloads.
5. **Clean miss rows, the `ADDQ.L #1,(A1)` miss (FAST_RMW idea, mind the A81 crash), copy line 49 vs 45.4.**
6. **Room for the decoded shadow:** compile `perf_counters` out of play builds (848 ALMs); `iosb` (5,866 ALMs) has not been examined. This is only worth it if steps 1-5 leave Mono and Two short.

Untested by sim: ALLOC_PRE's kill paths and the BIU not granting at the TA; SAME_SET_ST's TCI/bus-error restore. A92's timing report has not been reviewed (watch `b_req`/`b_breq` from DC2/m3/m4 registers).
