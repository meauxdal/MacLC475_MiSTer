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

## Kit 2 pre-boot disk

Returned 2026-12-09 as `refs/LC475 Test Kit/LC475_PreBoot_Tests_results.hda` (the whole 512 MB card, SHA-256 `d7e04f73…`; ignored by git). The disk is kit 2's crash-resume build (boot checksum `261CC720`). Split with `gen/split_allinone_results.py` and `kit2/_for_us/2_LC475_PreBoot_Tests.manifest.json` into `*_hardware_lc475_kit2_2026-12-09.jsonl` and `progress_hardware_lc475_kit2_2026-12-09.json`. Nothing says which unit ran it; its ID row shows 36 MB, as unit A had.

All seven suites finished in one boot with no hang, so the crash-resume path was never needed: cpu 730 rows, fpu 270, saverestore 8, timing 413, integration 1328, mmu_full 25, hw 69. The comparison set is the core's run of the same disk, `results/lc475_core/*_core_A71_kit2_2026-12-09.jsonl` (100 MB RAM, 1 MB VRAM).

### cpu, fpu, saverestore, integration, mmu_full

`score_vs_oracle.py --ccr-policy silicon`, real hardware as the oracle: fpu, saverestore and integration have 0 real diffs. mmu_full's only real diffs are SRP in the four PFLUSH rows (`$023FFA00` against `$063FFA00`), which follows the RAM size.

cpu: the 717 old rows match. The 13 odd-target change-of-flow rows all take vector 3 on silicon, with a format $2 frame whose address is the target with bit 0 cleared and whose PC is **the faulting instruction's own address in every case**. The scorer reports 3 real diffs, but it derives a spurious +2 layout delta from the JMP frame PCs here (the two runs are the same image and every `trap_state.pc` agrees), which hides three more. Read directly, A71 differs from silicon in six rows:

| Row | Silicon frame PC | A71 |
|---|---|---|
| JMP (A0), JMP (1,A0), JMP (1,PC) | own address | own + 2 |
| JMP (0,A0,D1.W) | own address | own + 6 |
| JSR (A0) to `$1801` | own address | the odd target |
| JSR (1,PC) | own address | the odd target |

A71 predates `a7ccee4`, which makes every JMP mode stack its own address; silicon now confirms that for (An), (d16,An), (d8,An,Xn) and (d16,PC). A71 also stacks the odd target for JSR; the RTL now stacks the JSR's own address in every mode, and `tests/tb_lc040.sv` covers JSR (A0) and (d16,PC). In both JSR rows silicon leaves A7 unchanged, as the core does. BSR, BRA, Bcc taken, DBcc taken and RTS already match.

`BNE.B *+3` not taken faults on silicon too (vector 3, PC = the BNE, address = its odd target): a 68LC040 validates a Bcc target whether or not the branch is taken, as the core does. The row's label ("no fault") is wrong, not the core.

### timing

`gen/compare_timing.py` (cycles per unit, real against A71). Over the 200 measurable rows per mode, the core is 1.09x real in write-through (81 rows more than 12% slower, 31 faster) and 1.01x in copyback (42 slower, 27 faster). The empty-marker overhead reads 0.00 on silicon in write-through but 1.99 on the core. Real hardware answers most of the open questions from the core's A64 notes in `results/lc475_core/README.md`:

- Write-through stores: real 5 cycles (core 6). Read-modify-write (`ADD.L D0,(A0)`, `ADDQ.L #1,(A0)`): real 7 (core 14). Store then load of the same long word: real 8 (core 16). `BCHG #3,(A0)`: real 9 (core 14). `MOVE.L D0,-(A7)` / `MOVE.L (A7)+,D0`: real 8 (core 16). These are the biggest gaps and match the Norton memory-traffic deficit. Since then a write-through store that hits updates the cache through the fast store port and makes the plain bus write a miss makes, so a load of its bytes stays on the fast path: the profile bench's load/ADDQ/store loop went from 16 to 8 clocks an iteration (not yet measured on hardware).
- Copyback store miss with write-allocate: real 17.4-17.6 cycles (A71 27.5-31.7). The kit times a row as K turns of setup + body less K turns of setup alone (`tests/timing/gen.py`, HW), and the miss rows' setup starts with CPUSHA DC, so a store-miss row also carries the push of the dirty line each store left: a CPUSHA push in the "clean victim" row, a victim push inside the walk in the "dirty victim" row. `sh tests/run_cpu040.sh profile-sdram` reproduces A71: RAM goes through lc475_flp_sdram, sdram_beat32, sdram.sv and a CL2 pin-level chip model (`PROFILE_ARGS=+SCAN=640` adds the 8 bpp VRAM_SDRAM scanout), and cases 19-24 run the kit's turns. Clean store 32.3, clean read 14.3, dirty store 29.3, dirty read 13.2, against A71's 31.7, 14.1, 29.0, 14.9 on hardware. The store miss alone takes 18.0 there (14.1 with zero-wait RAM), and most of the gap is on the CPU side: with zero-wait RAM (`profile`) the clean store row is still 28.2, because CPUSHA spends about 14 clocks on each dirty line (seven DMU push states, then four write beats of two clocks each), against about 5 for a victim push. Silicon's clean and dirty rows agree (17.40, 17.48), so its CPUSHA push costs what a victim push does. Fixed after A71 by the DMU's `FAST_CPUSH`: the scan pushes a dirty line straight from E_M_SCAN2 and goes on at the next way, about 6 clocks a line at zero wait; zero-wait clean store row 28.2 -> 20.3 (dirty 19.2). Not yet built or measured on hardware. The SDRAM path added about 10 to the dirty-victim store row (29.3 against 19.2 at zero wait): a read waited for the write FIFO to empty, and each 16-bit write took 3-4 clk_ram. Since 2026-12-12 sdram_beat32 lets a read pass queued writes to other lines (per-slot line tags; VRAM reads still wait), and a write is one controller access whose two WRITEs go back to back, with queued longwords in an open row following at three clk_ram each (seven before). profile-sdram with `+SCAN=640`, FAST_CPUSH and these: clean store 24.0, clean read 13.9, dirty store 26.1, dirty read 18.3 (24.7, 14.2, 31.2, 16.4 before). The dirty read row rises only because the kit subtracts the setup turn, whose CPUSHA push got cheaper; every turn got faster. In the read walk the DMU already fills first and pushes the victim after, at two clocks a longword from the CPU side, and each switch between the fill's row and the victim's (both in bank 0, since a bank is an 8 MB slab) costs a PRECHARGE and an ACTIVE. Folding row bits into the bank number moved the rows by under a cycle (with all four banks folded the scanout lost its own bank and the clean rows got worse), so it was dropped. The old note here (slow fill beats on hardware) is wrong: in the SDRAM bench the fill's later beats come one a clock from the retained line, and scanout, refresh and the MMU (TC $C000 with every access transparent) each move these rows by under a cycle. A77 on hardware (36 MB): clean store 23.08, clean read 13.95, dirty store 23.37, dirty read 16.16; a store miss there still cost about 3 clocks more than a load miss, because DC2 held the store until its fill's last beat and the next store reached DC2 about four clocks after. Since 2026-12-13 the DMU's `EARLY_ST` answers the store at its fill's first beat, as a load is, and WB merges its bytes into the line read buffer, so the line is installed dirty with them. With the store also released in the first beat's own clock (`FAST_ANS`, as a load is) and a load's line read started from E_IDLE (`FAST_LDMISS`, a clock before E_S_ACT would), a store miss and a read miss both cost 12.2 a line in profile-sdram (`+SCAN=640 +SCAN_START=400`; 16.2 and 13.2 before), and the kit rows go to clean store 19.18, clean read 13.12, dirty store 21.20, dirty read 15.08 (from 22.90, 13.75, 23.68, 16.18). What is left in the dirty rows is mostly SDRAM: the victim (around $30000) and the next fill (around $20000) share bank 0 in different rows, so each victim write costs the fill a PRECHARGE and an ACTIVE (a fill's first beat 8-12 clocks after TS instead of 6). Not yet built or measured on hardware. Read miss line fill: real 12.4 (core 14). MOVE16 RAM to RAM real 11-12 (core 15-16); to VRAM real 9.4-10 (core 15-16).
- SDRAM profile comparisons: use `PROFILE_ARGS="+SCAN=640 +SCAN_START=400"` to keep cases 19-24 in visible lines at 12b2de4. Check each turn's scanout bursts against 40 per 794 clocks as timings change. At the default start, vertical blank covers much of the dirty setup-only turn (680 bursts in 49179 clocks). Starting at line 400 gives 2536 bursts in 50400 clocks and changes the setup-subtracted dirty read from 18.49 to 16.18 clocks per line (16.24 without video). These are simulation results.
- Exceptions: TRAP #0 / RTE real 52 in write-through, 34 in copyback (core 65, 39); A-line / RTE real 65 (core 82). MOVEM.L 14 registers out and back real 91 (core 107).
- `sort line partition`, a whole-program row: real 45.9k / 42.9k cycles (wt / cb), core 63.3k / 60.3k, so the core is about 1.38x slower there.
- VRAM reads real 5.2 cycles (core 6-7); RAM to VRAM long-word copies real 5.7 (core 5.0).
- Where silicon is slower than the core: an address-register write costs about one cycle more than the UM says (ADDA.L 3, SUBA.L and MOVEA.L 2, MOVEA.W 3; core matches the UM), a taken BNE.S is 4 (core 2), BNE not taken in a row 4 (core 3), `DBRA` loop 4 (core 3), `MOVEA.L (A0),A0` pointer chase 2-3 in copyback. NOP is 8, as the UM says (core 12). EXG D0,D1 is 1 (core 3). In copyback BSR/RTS is 9-10 and JSR (xxx).L/RTS 10.6 (core 7-8). `MOVEQ #7,D0 / DBRA D0,itself` is 37 (core 29).

### hw

`gen/compare_hw.py`. The ROM answers alike (Gestalt `mach` 89, `proc` 5, `mmu ` 4, ROM checksum and header, BoxFlag). Differences from the core:

- RAM space: physical reads answer up to `$022FFFFC`; `$023FFFFC` and every megabyte through `$3FFFFFFF` bus-error. The core never bus-errors in `$00-$3F` and reads 0 past its RAM. Why the 36th megabyte faults at +$FFFFC is open (bank layout of 4 MB on board plus a 32 MB SIMM).
- `$50-$5F` I/O space: on silicon the read at +$FFFFC of every megabyte bus-errors through `$5EFFFFFC`, and in `$5F` only `$5FFFFFFC` (the ID register) answers. The core answers everywhere in `$50-$5F`.
- I/O page walk (+$FFC of each 4 KB page): silicon bus-errors on `$50004000-$50007FFF`, `$5000A000-$5000BFFF`, `$5000F000`, `$50010000-$50013FFF`, `$50016000-$50017FFF`, `$5001A000-$5001DFFF` and every page from `$50020000` to the end of the walk at `$5003FFFF`. Pages `$50008000`, `$50009000` and `$5000E000` read `$FF`, `$50018000` and `$50019000` read `$22`, SWIM2 at `$5001E000`/`$5001F000` reads `$2E` (core `$CE`). The core answers 0 on every page.
- VRAM: this unit has 512 KB. `$F9000000-$F907FFFF` stores; `$F9080000-$F90FFFFF` answers `$FFFFFFFF` without storing; `$F9100000` and up bus-error (the core's 1 MB mirrors once through `$F91FFFFF`). In the 16 MB map, `$F90-$F97` megabytes 1-7 bus-error and DAFB answers in `$F98-$F9B`.
- DAFB, MEMCjr, Swatch, clock generator and RAMDAC register reads float in the upper bits on silicon (`$300FFFxx`, `$FFFFFFxx`) where the core returns zero-extended values; the low bits also differ in many registers. DAFB register 15 (`$F980003C`) and 47 (`$F98000BC`) bus-error on silicon.
- The I/O config words at `$50018000` read nonzero in most words on silicon; the core returns 0 apart from words 0 and 2.
- VIA1 port A (ORA, no handshake) reads `$F7` on silicon against `$32` on the core.
- Ticks: VIA1 CA1 13020-13029 ticks (60.15 Hz) on both. The DAFB VBL status bit and VIA2 CA1 never changed on silicon during the probe (0 samples); the core saw 9 of each at 59.94 Hz.
