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
