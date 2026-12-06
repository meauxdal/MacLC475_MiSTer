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
