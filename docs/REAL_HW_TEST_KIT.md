# Real LC 475 test kit (plan)

A tester has several real Macintosh LC 475s and will run tests for us. This plan says what we send them, what we want back, and how each result feeds the core. Status: first kit assembled (pre-boot disk plus a benchmark disk with four tools, each in two versions); see [tests/kit/README.md](../tests/kit/README.md) for how it is built and [the tester procedure](../tests/kit/TESTER_PROCEDURE.txt). First kit came back on 2026-12-09 from one unit, and kit 2's pre-boot disk the same day (all seven suites); results and the comparison with the core are in [tests/singlestep/results/lc475_hardware](../tests/singlestep/results/lc475_hardware/README.md).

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

### Starting point

The Quadra 800 pre-boot kits in `local/quadra-single-step-tests` (2026-08-28b: `cpu`, `fpu`, `saverestore`, `mmu_full`, `integration`, plus an all-in-one HDA with a 1 MB results region) and the Mac OS CpuBench app already exist. The core matches a real 68040 on the integer corpus (717/717). So functional CPU correctness is settled except for the FPU path, and the tester's time is best spent on what we have no ground truth for: **timing, LC040-specific behaviour, the LC 475's own chipset, and the undefined corners of the machine.** Every test records raw values (cycle counts, register words, whole stack frames), not just pass or fail, so one run answers questions we haven't thought of yet.

### 1. Timing (highest value)

Nothing in the existing kits measures time, and `tests/timing` plus `AP68040_changelog.md` compare the core to MC68040 User's Manual figures, not to measurements. Add a pre-boot `timing` suite:

- The `tests/timing` kernels, each in a long unrolled loop with interrupts off, timed by the VIA timer, empty loop subtracted, reported as clocks per iteration.
- Cache modes as in `gen.py`: write-through, copyback (DTT0 as Mac OS sets it), caches off.
- Memory kernels: RAM read, write and copy at byte, word, long and MOVE16; line-crossing and misaligned operands; read-after-write and write-burst cases that expose write buffering.
- VRAM read and write at every depth, with and without video active if the hardware allows blanking; ROM read; VIA, SCSI and SWIM2 register access; noncachable I/O space.
- Interrupt and exception latency: VIA timer interrupt to first handler instruction; TRAP and bus-error round trips.
- Each kernel run several times; report minimum, median and maximum so jitter (refresh, video contention) is visible.

The same payload on the core gives directly comparable numbers. This is the ground truth for the bus-fidelity goal and the graphics gap.

### 2. FPU path on the 68LC040

The Q800 `fpu` and `saverestore` suites expect a working 68040 FPU. On a stock LC 475 they must instead record what happens:

- Detect the CPU at start (the FPU's presence and the PCR/version information where readable) and write it to the results.
- On a 68LC040: run every FPU corpus row and record the vector, the full exception stack frame (format, effective address, saved PC, opcode words) and the registers on entry. This checks the core's trap behaviour opcode by opcode, and the mask-set bug shows up here if a unit has it.
- On a full 68040 (an upgraded unit, if any): run the suites as they are; the unimplemented operations must trap with the right frame instead of returning a value.

### 3. The LC 475's own hardware

The Q800 `integration` suite targets Quadra 800 hardware; retarget it to the LC 475 rather than running it as is. Probes, each saving raw readings:

- **Address map**: walk the whole 32-bit space in coarse steps and record, per region, whether a read bus-errors, returns data, mirrors another region, or returns open-bus values. Then refine around every boundary. The core's address decoder can be checked against it directly.
- **Register reset and idle values**: VIA1 and VIA2-equivalent registers, DAFB and video controller registers, SWIM2, SCSI, EASC/sound, all read before Mac OS has touched them (pre-boot) and again after.
- **Video**: DAFB register readbacks and monitor sense for each depth and monitor setting; VBL rate measured with the VIA timer; VRAM size detection and mirroring.
- **Sound**: EASC register behaviour and FIFO timing (fill rate, interrupt timing).
- **Cuda**: version, PRAM contents, ADB device list, response latency.
- **SCSI**: register readback, phase timing, pseudo-DMA throughput.
- **Floppy**: read a known disk and checksum every sector; write a pattern and read it back; copy a file of known content and verify. Covers the unverified "Install 01" corruption and gives SWIM2 behaviour to compare with `tests/lc475_swim2`.

### 4. Machine identity

Gestalt dump, ROM checksum and version, machine ID, PRAM dump, VIA timer rate, CPU detection result. Saved by the Mac OS app alongside the TattleTech report.

### Harness changes

- One all-in-one LC 475 pre-boot HDA (same layout as the Q800 one: suites plus a results region), plus the Mac OS app on the kit HDA. Keep the Q800 integer suite in, as a cheap confirmation run.
- Results include the kit version, the machine's ROM checksum and CPU detection, so returned files identify themselves.
- Each suite writes its results before the next one starts, so a crash late in the run doesn't lose earlier data; a crash in a suite is itself recorded on the next boot. Built for kit 2 (`supervisor_bench/progress.c`): a 512-byte `/Progress` file holds each suite's state, the step it last started and the bytes it had committed. After a hang the tester only power-cycles: suites already done are skipped, `mmu_full` (per row) and `hw` (per register block, 8-page I/O group, and 16 MB of the address map) carry on after the step that hung and record a `HUNG` row for it, and any other suite is marked hung and skipped. The two suites that can hang real hardware run last. `split_allinone_results.py` prints the record from a returned image. Rehearse with a `CDEFS=-DPROG_REHEARSE` build, which fakes three hangs.
- Run the finished kit on the current core build first, exactly as the tester will, and keep those results as the comparison set.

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

1. Find the source that built the Q800 kits and bring it into this repo (`tests/singlestep/`).
2. Timing suite: port the `tests/timing` kernels and add the memory, VRAM, I/O and latency kernels; run on the core.
3. FPU suites: CPU detection and the LC040 trap-recording mode.
4. LC 475 hardware suite: address map, register values, video, sound, Cuda, SCSI, floppy. First part done (`supervisor_bench/hw_bench_main.c`, last suite of the all-in-one disk): identity with Gestalt and PRAM, register dumps, I/O page walk, VRAM size and mirroring, tick and VBL rates, and a whole-space address map. Still to do: sound FIFO timing, SCSI phase timing and throughput, floppy read/write, Cuda latency, and finer boundary walks.
5. Build the all-in-one pre-boot HDA and the kit HDA; run both on the current core exactly as the tester will (the dress rehearsal). Pre-boot HDA done and rehearsed on A65; benchmark HDA built (`tests/kit`), not yet booted on the core.
6. Write the one-page procedure; send the kit. Procedure written (`tests/kit/TESTER_PROCEDURE.txt`).
7. Diff returned results against the core; file each difference as a core issue or a recorded unit-to-unit difference.

## Still unknown

- Storage: answered. The tester has an AztecMonster CF adapter and writes our raw `.hda` images to the card with `dd`. The first kit's benchmark disk holds only Speedometer 4.02 and 3.23, MacBench 3.0 and 2.0, Norton Utilities 3.5.3 with Norton System Info 3.1.3, and Snooper 2.0 and 1.0; the other tools above are for a later kit.
- Whether any unit has a full 68040. Expect at least one stock 68LC040; the FPU tests detect the CPU and adapt either way.
