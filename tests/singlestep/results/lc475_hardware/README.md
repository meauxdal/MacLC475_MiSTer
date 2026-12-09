# Real LC 475 results from the tester kit

First returned kit, 2026-12-09, one machine ("unit A"). The tester returned only the two card images: no photos and no answers to the kit's questions, so everything known about the machine comes from what the tools saved. The two returned card images are in `refs/LC475 Test Kit/` (ignored by git): `LC475_AutoTests_result.hda` (the pre-boot disk, unchanged, SHA-256 `dace7645…`) and `LC475_Benchmarks_result.hda` (the user's trimmed benchmark disk: MacBench 2.0, Snooper 2.0, Speedometer 4.02 and Norton System Info 3.1.3 on the desktop, with the core's own run of each already on the disk for comparison).

What the disks say about the machine: Macintosh LC 475, 68LC040 (no FPU, FNOP traps), ROM `$067C` 1 MB, 36 MB RAM, 512 KB VRAM, 640x480 at 8 bits, System 7.5.5 with AppleTalk active, boot disk an ATA CF card ("CF 512MB", rev 2007) behind the AztecMonster. The 36 MB is the 4 MB on the board plus a 32 MB SIMM in the single slot, which is the LC 475's maximum. Snooper sees an ISO ADB Keyboard II and a mouse, so this is likely a European unit.

The Norton file stores the full Gestalt table (selector + 4-byte value pairs in its resource fork, starting at `addr`). The real table and the core's (`nsi313/MacLC475_20261209`) are identical, including `mach` 89, `hdwr` `$01A0081B`, `ram ` 36 MB, `lram` `$023F4C00`, `romv` `$067C`, `proc` 5, `mmu ` 4 and `fpu ` 0, apart from three entries that come from settings and peripherals: `atlk` (AppleTalk 60 real, 0 on the core, which had AppleTalk off), `ppc ` (`$1002` against `$1000`, which follows AppleTalk) and `kbd ` (11 = ISO Keyboard II real, 4 = Extended Keyboard on the core).

## Pre-boot disk

Split with `gen/split_allinone_results.py` and the kit's manifest. Only the first three suites wrote results; `mmu_full`, `timing`, `integration` and `hw` regions are empty (all zero), so the run stopped during or before saving `mmu_full`. The core ran the same disk to the end (`results/lc475_core/`).

Scored with `gen/score_vs_oracle.py --ccr-policy silicon`, real LC 475 as the oracle and the core's `*_core_A64_lc040mode_2026-12-06.jsonl` as the candidate:

- cpu: 717 rows, 0 real diffs (undefined CCR bits included), payload layout delta -0x14.
- fpu: 270 rows, 0 real diffs. Every row but the no-FPU debug row traps vector 11 with a format $4 frame, as on the core; all 269 frames match once the layout delta is applied.
- saverestore: 8 rows, 0 real diffs, frames match.

One difference the scorer does not flag, because the frame is outside its CPU comparison: `EXC: JMP (A0) where A0=$1801`. Both stack a format $2 frame (vector 3) whose address field is the target with bit 0 cleared, but the stacked PC differs. Silicon stacks the JMP's own address (equal to the row's `trap_state.pc`); the core stacks that address + 2. The core had followed WinUAE's gencpu and the cputest 68040 AE group (opcode + 2, or + 6 for the indexed modes). The RTL now stacks the JMP's own address for every mode; only (An) is confirmed on silicon, and `tests/tb_lc040.sv` covers (A0) and (d8,A0,Xn). `score_vs_oracle.py` now compares exception frames for cpu and fpu rows (format $7 fields the 68040 leaves undefined are classified `frame-undef`), so it reports this row as the only REAL diff against A64.

## Benchmark disk

Decoded with `tests/kit/decode_bench_results.py` from the files the tester saved (no screenshots came back). The core's comparison runs are the ones the user saved on the kit disk before sending it (MacBench and Norton files dated 2026-12-09, build A71 (confirmed by the user)). Settings differ: the core ran with AppleTalk off and a 128K disk cache and 1 MB VRAM.

MacBench 2.0 (desktop file `LC475`): Processor 7.10, Floating Point 0.84, Video Mix 8.89. Core: 6.33, 0.77, 7.76 (0.89, 0.92, 0.87 of real). Disk and CD tests not run.

Speedometer 4.02 (`LC475_Speedometer` record): KWhetstones 289.98, Dhrystones 18603.8, Eight bit colour test 10.699 s (only test run; ratio to the Quadra 605 0.990). Core: 268.54, 16571.7, 10.555 s (0.93, 0.89, and 1.4% faster at 8 bits).

Snooper 2.0 (desktop report): CPU 11.6 ms, video 10.6 s, memory 14.0 MB/s, integer 625 / 1250 kIOPs, FP 44.6 kFLOPs, SCSI read 2.78 MB/s, write 1.00, seek 0.84 ms; reports the CPU as 24 MHz. Core report on the disk: CPU 13.0 ms, video 11.9 s (both 0.89 of real), and it reports the CPU as 33 MHz.

Norton System Info 3.1.3 (`LC475_SysInfo`), raw subtest rates (higher is faster) and core/real:

| CPU | Real | Core/real | | Video | Real | Core/real |
|---|---|---|---|---|---|---|
| BMove/A | 15.915 | 0.803 | | Rects | 648 | 0.810 |
| BMove/M | 10.309 | 0.620 | | Round/Rects | 457 | 0.906 |
| Mem R/W | 19.950 | 0.753 | | Ovals | 382 | 0.927 |
| Function | 5.780 | 1.063 | | Lines | 4993 | 0.794 |
| Bit Shifts | 15.228 | 1.012 | | Picture | 22.227 | 0.804 |
| Mult/Div | 16.349 | 0.902 | | CBits S/A | 3945.8 | 0.887 |
| Branches | 16.783 | 0.983 | | CBits S/M | 3068.1 | 0.796 |
| Instruction | 15.000 | 0.678 | | CBits L/A | 752.8 | 0.768 |
| Sort | 14.286 | 0.897 | | CBits L/M | 505.8 | 0.708 |
| Tree | 19.262 | 0.832 | | DrawText | 862.4 | 0.788 |
| Search | 1.663 | 0.814 | | Scrolling | 9.873 | 1.098 |

The register-only tests (Function, Bit Shifts, Branches) match within a few percent, so the core's clock and ALU timing are right. The gap is in memory traffic: block moves, memory read/write, the Instruction test and the large CopyBits all run at 0.6 to 0.8 of real hardware. Real Disk (12 subtests) and FPU (18 subtests, software FPU) figures are recorded too; the core did not run those.
