# LC475 core runs of the all-in-one bench

`*_core_A64_2026-12-06.jsonl`: the unmodified upstream all-in-one disk (b370a05, boot checksum `63E52243`) on the LC475 core build `MacLC475_A64_20261205.rbf`, bedroom MiSTer, split with `gen/split_allinone_results.py`.

Scored against the real Quadra 800 (`results/allinone/*_hardware_quadra800_2026-08-28.jsonl`) with `gen/score_vs_oracle.py --ccr-policy silicon`:

- cpu: 717 rows, 0 real diffs (undefined CCR bits included).
- mmu_full: 24 rows, 0 real diffs.
- fpu (270), saverestore (8), integration (1328): every row traps with vector 11, as a 68LC040 must. Uninformative as recorded: the harness loads FPU state before each row, so even the no-FPU debug row traps in the harness and the instruction under test never runs. Needs the LC040 mode in the FPU benches (see `docs/REAL_HW_TEST_KIT.md`).
