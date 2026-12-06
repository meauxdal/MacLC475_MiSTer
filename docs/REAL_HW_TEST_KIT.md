# Real LC 475 test kit (plan)

A tester has several real Macintosh LC 475s and will run tests for us. This plan says what we send them, what we want back, and how each result feeds the core. Status: plan only, nothing built yet.

## Principles

- **Same bits on both sides.** Every disk image we send also runs on the core. A difference between the two is then a core bug (or a known, recorded difference between real units), never a setup difference.
- **Machine-readable results.** Our own tools write JSONL or text files to a Results folder. Screenshots and photos only for third-party tools that can't save a report.
- **Bespoke tests are the core of the kit.** Third-party benchmarks and diagnostics are cheap extras; our own tests can measure exactly what the core needs.
- **Several machines are a feature.** Running everything on every unit tells us how much real units differ, so we know which core gaps are meaningful.
- **Few round trips.** One kit, one procedure, one returned folder per machine. Follow-up kits only for specific questions the first results raise.

## What we send

System 7.5.5 throughout: period-correct for the LC 475 and for the published Speedometer, Norton and MacBench figures, lighter than 7.6.1 or 8.1 (fewer extensions, less background activity, less benchmark noise), and it supports the LC 475 without a separate enabler. Nothing in 8.1 (HFS+ mainly) helps a small test disk.

**Matching the core to each machine:** the core's usual test setup (100 MB RAM) is impossible on a real LC 475 (36 MB maximum). For comparison runs the core is set to the tester's RAM size, VRAM size, monitor, addressing mode and disk cache, all read from their TattleTech report, and the same kit image is used.


1. **Kit HDA** (bootable System 7.5.5, extensions fixed): our Mac OS test app, Snooper 2.0, TattleTech, a Mac diagnostics program, Speedometer 3, Norton System Info, MacBench, and a short ReadMe with the procedure.
2. **Pre-boot HDA**: boot block plus freestanding payload that runs in supervisor mode before Mac OS (privileged instructions, MMU, cache control, timing with interrupts off). Writes JSONL results back to its own disk.
3. **Optional NetBSD/mac68k image**, installed and booted on the core first. The tester only boots it and saves `dmesg`.
4. **A floppy test disk image** (and instructions to write it to a real floppy) for the floppy checks.

If the tester can't take raw images (no BlueSCSI, ZuluSCSI or SCSI2SD), fall back to `.sit` archives of the apps plus the pre-boot payload as a floppy image.

## What we want back, per machine

- The Results folder from the kit HDA and the pre-boot disk.
- TattleTech report, Snooper and diagnostics reports (saved files where possible, screenshots otherwise).
- Benchmark screenshots, including every Norton subtest page.
- **Photos**: CPU chip top marking (mask set), RAM and VRAM SIMMs, logic board revision.
- A few lines of free text: storage device, monitor, PDS card, CPU upgrades, anything unusual.

The diagnostics tools and TattleTech answer most of a questionnaire on their own. The photos cover what software can't see. The **68LC040 mask set** matters: some early revisions mishandle the F-line trap that software FPU emulators rely on, so units may differ there, and the core should match one revision on purpose.

## Bespoke tests

Built on the existing SingleStepTests framework in `MacII_MiSTer/SingleStepTests` and `MacIIvi_MiSTer/SingleStepTests` (MAME-generated corpora, the `macos_bench` CpuBench app, the `preboot` supervisor bench, the diff tool; 1319/1320 on a real Mac II). Retarget a copy into this repo rather than linking across repos.

### 1. Integer CPU corpus on the 68040

- Regenerate the baseline on MAME's 68040 (`maclc475` or `quadra605`). Treat MAME as a starting point only: its 68040 is Musashi-based and gets some 040 details wrong. Real LC 475 results become the golden file, as with the IIvi's real-silicon corrections.
- User-mode rows go in the Mac OS app; privileged rows (CACR, MOVEC, RTE frames) go in the pre-boot bench.

### 2. 68040-only additions

- MOVE16 (all forms, alignment), CINV/CPUSH (line, page, all; both caches).
- 68040 MMU: TC, URP, SRP, ITT0/1, DTT0/1, MMUSR; PTEST and PFLUSH in their 040 encodings; table walks, U/M bit updates, write protect. Translation-off rows are safe on real hardware; live-translation rows run only in the pre-boot bench.
- Exception stack frames: format $7 access error, format $4 (LC040 F-line and unimplemented FP), format $2, format $3. Compare the whole frame, not just the vector.
- Misaligned operands and operands across cache lines (ties to the AP68040 FAST_SPLIT work).

### 3. FPU corpus, reclassified

The 1,328-row FPU corpus from the Mac II is kept, but its expected results depend on the CPU:

- **Stock 68LC040**: every FPU instruction traps through vector 11 with the 040 frame. One pass over the whole corpus checks the trap and its frame for every opcode form; this is also where mask-set differences show.
- **Full 68040 (upgraded unit, if any)**: the hardware-implemented subset must give the Mac II results bit for bit. Transcendentals and other unimplemented operations must trap (unimplemented FP / unsupported data type) with the right frame instead of returning a value.

The CPU type is detected at run time and recorded in the results, so one kit serves both kinds of machine.

### 4. Timing (highest value)

`tests/timing` already measures instruction and bus timing in BCLK clocks in simulation, and `AP68040_changelog.md` compares those to the MC68040 User's Manual, not to measurements. Port the same kernels to the pre-boot bench:

- Each kernel runs in a long unrolled loop with interrupts off, timed by the VIA timer; an empty loop of the same shape is subtracted. Report clocks per iteration at 25 MHz.
- Modes as in `gen.py`: caches on write-through, caches on copyback (DTT0 as Mac OS sets it), caches off.
- Add memory and video kernels: RAM read, write and copy (byte, word, long, MOVE16), VRAM read and write at each depth, ROM read, VIA access, and noncachable I/O space.
- The same payload on the core gives directly comparable numbers. This is the ground truth for the bus-fidelity goal and the graphics gap.

### 5. Machine identity and registers

- Gestalt dump, PRAM dump, ROM checksum and version, machine ID, VIA timer rate.
- DAFB/video controller and monitor sense readbacks at each depth and monitor setting.
- Cuda version and ADB device list.

### 6. Floppy

- Read a known disk and checksum every sector; write a pattern disk and read it back; copy a file of known content and verify. Covers the unverified "Install 01" corruption on real hardware and gives SWIM2 behaviour to compare with `tests/lc475_swim2`.

## Third-party tools

Licensing is not a concern: abandonware on a private image for a single tester. Include all of these rather than picking one:

- **Snooper 2.0**: benchmarks plus hardware tests. Also run on the core: any hardware test failing there is a free bug report.
- **MacTest Pro**: hardware tests and system information; same use on the core.
- **TattleTech**: full configuration report.
- **Apple System Profiler**: a second configuration report, in Apple's own terms.
- **Newer Technology Gauge Series** (Gauge Pro and friends): measured CPU clock, cache and FPU detection, bus speed.
- **TechTool** (free MicroMat version): RAM test and a saved PRAM dump.
- **SCSIProbe**: SCSI bus listing (IDs, device types, driver), for comparing against the core's SCSI emulation.
- **MacsBug** installed, so any crash stops in the debugger and the tester can photograph the registers and stack instead of just a bomb box.
- **Benchmarks**: Speedometer (3.23 and 4.x), Norton System Info (more than one version), MacBench. Fixed procedure from the standard test config (graphics comparison at 512x384), several runs each.

## NetBSD and A/UX

- NetBSD/mac68k supports the LC 475. We install it on the core and ship the image; the tester boots it and saves `dmesg`. Comparing boot logs line by line shows exactly which hardware probes differ. A from-scratch install on their side is not worth their time.
- A/UX: likely needs an FPU, so only worth trying on a unit upgraded to a full 68040. Low priority.

## Work order

1. Copy the SingleStepTests framework into `tests/singlestep/` and get the integer corpus running on the core's AP68040 in Verilator.
2. Regenerate the MAME 68040 baseline; add the 040-only rows and the reclassified FPU expectations.
3. Port `tests/timing` kernels and the memory/video kernels to the pre-boot bench; run on the core.
4. Add identity, register and floppy tests; build the kit HDA and pre-boot HDA; run both on the core end to end (this is the dress rehearsal).
5. Write the one-page procedure; send the kit.
6. Diff returned results against the core; file each difference as a core issue or a recorded unit-to-unit difference.

## Core results so far

The core has already run the full Mac OS CpuBench integer corpus (`Results.jsonl`, 717 rows). Against the IIvi golden file: 661/715 match, 18 expected traps match. Most of the rest is harness noise, not CPU bugs, because the Mac OS app's scratch area sits at a heap address rather than MAME's `$1800`:

- PEA, EXG with address registers, `MOVE.L A6,D0`, MOVEM with address registers: the stored value is the scratch address itself, so it differs on every machine.
- Absolute-address and memory-indirect reads (`$1820`, `([bd,A6]...)`): under Mac OS these read low memory, not the planted test data.
- MOVEC CACR/VBR/SFC/DFC: these read live Mac OS state. The core's CACR `$80008000` (both 68040 caches on) is correct for an LC 475.

Rows that only a real LC 475 can settle (undefined flags, where the 68040 may differ from the 68020/030 and from MAME):

- ABCD, SBCD, NBCD: N and V bits (core `$11`, MAME and real Mac II `$19`/`$1B`).
- CHK.L in bounds: Z (core sets it).
- CHK2/CMP2: N bit.
- DIVS/DIVU overflow: N and Z.
- `BSR.W / RTD #4` traps with a bus error on the core and `EXG A0,A7` traps with vector 4; both also misbehave on the real Mac II, so they may be harness problems, but the LC 475 result tells us which.

Before the kit goes out: make the harness address-independent (store results relative to the scratch base, plant test data in the app's own buffer instead of low memory), then rerun on the current core build with the exact kit image so both sides use the same app binary.

## Still unknown

- What storage the tester has (raw images versus `.sit` and floppy images). We'll find out when the kit is ready.
- Whether any unit has a full 68040. Expect at least one stock 68LC040; the FPU tests detect the CPU and adapt either way.
