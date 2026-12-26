# LC475 core runs of the all-in-one bench

`*_core_A64_2026-12-06.jsonl`: the unmodified upstream all-in-one disk (b370a05, boot checksum `63E52243`) on the LC475 core build `MacLC475_A64_20261205.rbf`, bedroom MiSTer, split with `gen/split_allinone_results.py`.

Scored against the real Quadra 800 (`results/allinone/*_hardware_quadra800_2026-08-28.jsonl`) with `gen/score_vs_oracle.py --ccr-policy silicon`:

- cpu: 717 rows, 0 real diffs (undefined CCR bits included).
- mmu_full: 24 rows, 0 real diffs.
- fpu (270), saverestore (8), integration (1328): every row traps with vector 11, as a 68LC040 must. Uninformative as recorded: the harness loads FPU state before each row, so even the no-FPU debug row traps in the harness and the instruction under test never runs. Needs the LC040 mode in the FPU benches (see `docs/REAL_HW_TEST_KIT.md`).

`*_core_A64_lc040mode_2026-12-06.jsonl`: the same core with the exception-frame and 68LC040 FPU mode changes (`ed4d355`, boot checksum `8E4FF4EE`).

- FPU detection works: every fpu, saverestore and integration row has `"fpu":0`.
- fpu: the no-FPU debug row (`MOVEQ #5,D0`) now runs (vector 0); the other 269 rows trap vector 11 on the instruction under test with a format $4 frame: SR, PC of the next instruction, `$402C`, effective address, PC of the faulting instruction (for `FADD.X FP1,FP0`: faulting `$4CCCC`, next `$4CCD0`, EA 0).
- integration: 1328 rows, all format $4; 80 rows with a memory operand carry a nonzero EA and a 6-byte instruction. saverestore: 8 rows, format $4 (FSAVE/FRESTORE: 2-byte instruction, EA set).
- cpu: frames by format as the 68040 defines them: $0 for illegal and TRAP #n, $2 for CHK, divide by zero, TRAPV and address error, $7 for the bus error.
- mmu_full: the two fault rows' frames are INVALID in this run (stack read after translation was switched off); fixed in the following commit, recheck on the next run.

`timing_core_A64_2026-12-06.jsonl` and `mmu_full_core_A64_timing_2026-12-06.jsonl`: the same core with the timing suite (`58f7a1c`, boot checksum `3EF27237`). This is the core's baseline for comparison with the tester's real LC 475 runs.

- mmu_full: the fault frames are now valid format $7: SR, PC, `$7008`, EA `$00009010`, SSW `$0405` (ATC fault, write, supervisor data).
- timing: 206 tests in write-through and copyback, none trapping. Cycles per unit = (ticks[0] - ticks[1]) / K × (25 MHz / 783.36 kHz) / units. The empty marker reads 0.00 and simple ALU ops 1.00. ALU, shift, bitfield, MUL and DIV match the 68040 UM exactly.
- Differences from the UM worth checking on real hardware: write-through stores about 6 cycles (UM 1), read-modify-write about 14; copyback store then load of the same long word 4 (UM 2); read miss line fill about 14; copyback store miss 28-32 (write-allocate); NOP 12 (UM 8); EXG 3 (UM 1); LEA/JMP (A0) 8.2 (UM 5); DBRA falling through about 3 extra; TRAP/RTE about 10 over in copyback. VRAM reads 6-7, writes 4; ROM cached; a VIA1 read 31.4 (one E-clock).

`hw_core_A65_2026-12-06.jsonl`: the LC 475 hardware probe suite (`supervisor_bench/hw_bench_main.c`, suite 7 of the all-in-one disk, boot checksum `F3859CC5`). This was the final dress rehearsal of the whole disk, on `MacLC475_A65_20261206.rbf` with 36 MB RAM (a configuration a real owner might have) and 480i output on. The other six suites on that disk gave the same per-vector counts as the runs above. This is the core's baseline for the tester's runs. The core's answers that real hardware should settle:

- Identity: Gestalt `mach` 89 (LC 475), `proc` 5, `mmu ` 4, `fpu ` 0 (no FPU, FNOP traps), `rom ` 1 MB, `romv` $067C, `cput` undefined (-5551); ROM checksum `$FF7439EE`; ID register `$5FFFFFFC` = `$A55A2221`; BoxFlag `$53`; PRAM read through Cuda without error.
- Address map (one read per MB): RAM `$00-$3F` never bus-errors, and beyond the installed 36 MB it reads 0. The 1 MB ROM repeats through all of `$40-$4F`. All of `$50-$5F` answers without a bus error and reads 0 outside the decoded registers. `$60000000-$F8FFFFFF` and `$FA000000-$FFFFFFFF` bus-error. In `$F9`, only the first 2 MB answer.
- VRAM: 1 MB, mirrored once in `$F9000000-$F91FFFFF`; `$F9200000` and up bus-error. DAFB answers only in its first 1 KB (`$F98FFFFC` bus-errors).
- I/O block: the walk at +$FFC of each 4 KB page hits VIA1 (2 pages), VIA2 (2 pages) and SWIM2 (`$1E000`, `$1F000`); every other page reads 0. The SCSI, SCC, EASC, MEMCjr and I/O-config pages answer 0 at that offset.
- Tick rates in VIA1 T2 ticks: VIA1 CA1 13020-13026 (60.15 Hz), DAFB VBL and VIA2 CA1 13065-13072 (59.94 Hz, the core's 640x480 timing, measured with 480i on, so this is the field rate; a real LC 475 on a 13" monitor runs 66.7 Hz).

`*_core_A71_kit2_2026-12-09.jsonl` and `progress_core_A71_kit2_2026-12-09.json`: the kit 2 pre-boot disk (crash resume, new suite order, 13 odd-target change-of-flow rows; boot checksum `261CC720`, image SHA-256 `fc58761e…`) run unbroken on `MacLC475_A71_20261207.rbf`, living-room MiSTer. This is the comparison set for kit 2's returned images.

- cpu: 730 rows. The 717 old rows score 0 real diffs against the A64 lc040mode run. All 13 new rows take vector 3 on the core, including `BNE.B *+3` NOT taken: the backend validates a Bcc/DBcc target whether or not it is taken (following cputest), and that row asks silicon whether a 68LC040 does the same (its label assumes it does not). A71 predates the odd-JMP frame fix, so the JMP rows stack the old opcode + 2 here.
- mmu_full: every row now starts from the OS's MMU state and the results are committed after each row. Against the A64 timing run the only real diffs are the four PFLUSH rows, whose MMU registers now read the OS's values (TC `$C000`, SRP, ITTs/DTTs) instead of what the row before them left.
- A rehearsal build (`CDEFS=-DPROG_REHEARSE`) faked hangs in timing (entry), mmu_full (row 3) and hw (map `$50`), with a core reload for each power cycle: timing was skipped, mmu_full and hw carried on and each recorded one `HUNG` row, every other row came out the same, and the next boot showed only "ALL TESTS FINISHED".

`*_core_A77_kit2_4MB_2026-12-13.jsonl` and `progress_core_A77_kit2_4MB_2026-12-13.json`: the same kit 2 disk (fresh copy, SHA-256 `fc58761e…`) on `MacLC475_A77_20261213.rbf` (c1793ad: FAST_CPUSH, reads passing queued writes, longword write streaming, early copyback fills), bedroom MiSTer, all seven suites done with no hangs. The machine had **4 MB** RAM (settings had been reset), not the 100 MB of the A71 run or the 36 MB of silicon, so `memtop`, `bufptr` and the memory controller's registers differ, and the test buffers sit in a different part of the SDRAM.

- cpu: 1 real diff against silicon (A71 had 3): the JSR odd-target frame PCs now match. New: `EXG A0,A7` stacks SR $2708 where silicon has $2704. EXG sets no flags, and the 36 MB run below has no such diff, so it comes from the 4 MB environment.
- fpu, saverestore and integration are byte-identical to A71. The mmu_full and hw diffs follow the 4 MB environment.
- timing against silicon (`gen/compare_timing.py`, geometric mean over 200 rows per mode): write-through 0.95x (A71 1.09x), 66 rows more than 12% faster, 31 slower. Copyback 1.00x (A71 1.01x). Write-through exception, MOVEM and call/return rows are now faster than silicon (MOVEM.L 14 regs out and back 72 against 91, A-line/RTE 59 against 65). Two copyback sections' empty-marker rows read 2.0 instead of 0.
- Kit copyback miss rows (silicon / A71 / A77; `profile-sdram +SCAN=640` gave 23.01 / 13.70 / 25.95 / 16.18 with `+SCAN_START=400`): clean store 17.40 / 31.66 / 23.10, clean read 12.43 / 14.07 / 13.96, dirty store 17.48 / 29.02 / 23.83, dirty read 12.27 / 14.87 / 16.02. The bench predicted the clean rows and the dirty read rise. The dirty store row came out 2 cycles under the bench. Line filling rows 28.4-30.0 real are now 31-33 (A71 39-40). MOVE16 RAM to RAM 12.0 real, 14.5 core; to VRAM 10.1 real, 14.4 core.

`*_core_A71_kit2_36MB_2026-12-13.jsonl` and `*_core_A77_kit2_36MB_2026-12-13.jsonl` (with their `progress_` files): fresh copies of the kit 2 disk run back to back on the bedroom MiSTer at 36 MB, the silicon unit's size, on `MacLC475_A71_20261207.rbf` and `MacLC475_A77_20261213.rbf`. Each finished in one boot with no hangs, and `ENV` matches silicon in both.

- Repeatability: A71 at 36 MB on the bedroom MiSTer matches the original A71 run (100 MB, living room) in every suite but mmu_full and hw, which follow the RAM size. Timing flags only 3 of 412 rows, the largest being write-through MOVE16 (about 16 to 13.8). A77 at 36 MB matches A77 at 4 MB to within a few tenths on every kit row. Hardware runs of a build are repeatable to well under a cycle.
- cpu against silicon: A71 3 real diffs (JMP (0,A0,D1.W), JSR (A0) and JSR (1,PC) frame PCs), A77 0.
- timing against silicon (geometric mean, 200 rows per mode): write-through A71 1.085x, A77 0.948x; copyback A71 1.011x, A77 1.002x.
- Kit copyback miss rows (silicon / A71 / A77): clean store 17.40 / 31.77 / 23.08, clean read 12.43 / 14.02 / 13.95, dirty store 17.48 / 29.21 / 23.37, dirty read 12.27 / 14.70 / 16.16.
- Now faster than silicon in write-through only: MOVEM.L 14 regs out and back 72.0 (real 91.5, A71 107.0), MOVEM.L D0-D3 22.0 (30.4), A-line/RTE 58.9 (65.3). The copyback rows match silicon (MOVEM 33.0 against 33.1), so the gap is in write-through store bursts: about 2.8 clocks extra per store against silicon's 4.1.
- Unchanged in both: `EXG D0,D1` 3.00 against 0.96 real and `EXG A0,A1` 3.00 against 2.00. One copyback section's empty-marker row reads 2.00 on A77 (0 on A71).

`*_core_A78_kit2_36MB_2026-12-13.jsonl` (with its `progress_` file): a fresh kit 2 disk on `MacLC475_A78_20261213.rbf` (DMU `EARLY_ST`, `FAST_LDMISS` and same-clock store release, 0d3f9f3) at 36 MB on the bedroom MiSTer. It finished in one boot with no hangs, and `ENV` matches silicon.

- cpu, fpu, saverestore, integration and mmu_full are byte-identical to A77. hw differs only in run-to-run values (VIA timer reads, tick phase, uninitialised memory in MAP).
- timing against silicon (geometric mean, 200 rows per mode): write-through 0.946x, copyback 0.998x. The write-through MOVEM, A-line and EXG rows are unchanged from A77.
- Kit copyback miss rows (silicon / A77 / A78; the profile-sdram bench predicted 19.18 / 13.12 / 21.20 / 15.08 for A78): clean store 17.40 / 23.08 / 19.28, clean read 12.43 / 13.95 / 13.18, dirty store 17.48 / 23.37 / 20.98, dirty read 12.27 / 16.16 / 14.86. The clean rows now fall inside the compare tool's tolerance. All four rows landed within 0.25 of the bench.
- The ADDQ.L #1,(A1) miss rows (read-modify-write) did not move: clean 24.19 (A77 23.99, real 19.40), dirty 24.32 (24.27, real 17.46). The early store answer doesn't help a store that follows its own load miss in the same instruction. This is now the largest kit miss-row gap.
- Also faster than A77: sort line partition cold 56363 (A77 57546, real 42935) and warm 71882 (73478, real 56310); miss then next long word 17.45 (18.08, real 13.49).

`*_core_A80_kit2_36MB_2026-12-14.jsonl` (with its `progress_` file): a fresh kit 2 disk on `MacLC475_A80_20261214.rbf` (ae1ebb5: A78 with `FAST_LDMISS` reverted, `EARLY_ST` and the same-clock store release kept) at 36 MB on the bedroom MiSTer. It finished in one boot with no hangs, and `ENV` matches silicon. A80 boots Mac OS and runs the full Speedometer suite, which A78 did not.

- cpu, fpu, saverestore, integration and mmu_full are byte-identical to A77 and A78. hw differs from A78 only in run-to-run values (Ticks, Time, VIA timer registers, uninitialised VRAM).
- timing against silicon (geometric mean, 200 rows per mode): write-through 0.949x, copyback 1.001x. The write-through MOVEM, A-line and EXG rows are unchanged.
- Kit copyback miss rows (silicon / A77 / A78 / A80): clean store 17.40 / 23.08 / 19.28 / 18.87, clean read 12.43 / 13.95 / 13.18 / 13.99, dirty store 17.48 / 23.37 / 20.98 / 21.01, dirty read 12.27 / 16.16 / 14.86 / 16.21. As expected, the store rows keep A78's gain (EARLY_ST) and the load rows return to A77's values (no FAST_LDMISS).
- The other load-miss rows also return to A77: miss then the next long word 18.11 (A78 17.45, real 13.49), line filling 33.3 (A78 32.2, real 29-30), sort line partition cold 57407 and warm 73186 (A78 56363 / 71882, real 42935 / 56310).
- ADDQ.L #1,(A1) miss rows are unchanged: clean 23.99 (real 19.40), dirty 24.30 (real 17.46). This is still the largest kit miss-row gap and the target of the planned `FAST_RMW` change.

`*_core_A84_kit2_36MB_2026-12-15.jsonl` (with its `progress_` file): a fresh kit 2 disk on `MacLC475_A84` (c75fb0c: `FAST_NSRD` on, a frame buffer read started from E_IDLE; `EARLY_RMW`, `PRE_PUSH` and `FAST_LDMISS` off) at 36 MB on the bedroom MiSTer. It finished in one boot with no hangs, and `ENV` matches silicon.

- cpu, fpu, saverestore, integration and mmu_full are byte-identical to A80. hw differs only in run-to-run values.
- timing against silicon (geometric mean, 200 rows per mode): write-through 0.947x, copyback 0.998x (A80 0.949x / 1.001x).
- VRAM reads (silicon / A80 / A84), both modes: MOVE.L 5.24 / 6.81 / 5.79, MOVE.W 5.22 / 6.44 / 5.45, MOVE.B 5.22 / 6.05 / 5.05. This is what the profile-vsdram sim predicted for `FAST_NSRD` (5.8 / 5.5 / 5.3). The remaining MOVE.L gap is the read cache miss every second line.
- MOVE16 rows did not move: write-through RAM to RAM 15.14 (real 11.18), RAM to VRAM 15.03 (real 9.39); copyback 14.47 / 14.44 (real 12.03 / 10.14).
- One unexplained change: write-through "miss, then use + 6 x ADDQ" went from 20.01 to 22.53 (real 18.42), while the same row in copyback went from 22.38 to 22.13. `FAST_NSRD` only touches frame buffer reads, so this may be run-to-run variation; check it on the next kit run.

`*_core_A88_kit2_36MB_2026-12-16.jsonl` (with its `progress_` file): the kit 2 disk on `MacLC475_A88_20261215.rbf` (3e6fb0f: A84 plus the MOVE16 fast paths, victim selection fix and `PRE_PUSH` back on) at 36 MB on the bedroom MiSTer. The image was the copy named `SST_kit2_A83_36MB_20261215.hda`; there is no A83 run. It finished in one boot with no hangs. The results screen at the end drew its text as smeared horizontal bars; the recorded results are unaffected. Split with the kit's manifest, which lives outside the repo at `D:/MiSTer/Macintosh/97 Hardfiles/LC475 Test Kit/kit2/_for_us/2_LC475_PreBoot_Tests.manifest.json`.

- cpu, fpu, saverestore, integration and mmu_full are byte-identical to A84. `ENV` differs from silicon in `heapend` only (77776 against 99280; A84 matched), unexplained and possibly tied to the odd results screen; memtop and bufptr match.
- timing against silicon (geometric mean, 200 rows per mode): write-through 0.943x, copyback 0.991x (A84 0.947x / 0.998x).
- MOVE16 (silicon / A84 / A88): write-through RAM to RAM 11.18 / 15.14 / 11.57, RAM to VRAM 9.39 / 15.03 / 11.54; copyback 12.03 / 14.47 / 10.70 and 10.14 / 14.44 / 10.70.
- Copyback miss rows (silicon / A84 / A88): read miss 12.68 / 14.27 / 13.56, write miss 17.58 / 21.26 / 18.92, dirty victim read 12.27 / 16.86 / 14.14, dirty victim store 17.48 / 21.20 / 19.17. ADDQ.L #1,(A1) miss rows barely moved: clean 23.52 (real 19.40), dirty 23.27 (real 17.46).
- Sort line partition, copyback (silicon / A84 / A88): cache emptied 42935 / 57343 / 55315, warm dirty 56310 / 73202 / 70829, result checked 16721 / 17231 / 17040. The miss-heavy passes are still 26-29% slower than silicon while the cached pass is within 2%, far more than the single-miss rows' 1-2 clock gaps explain.
- Write-through "miss, then use + 6 x ADDQ" is 20.41 (A84 22.53, A80 20.01, real 18.42): A84's jump was run-to-run variation or is gone.
