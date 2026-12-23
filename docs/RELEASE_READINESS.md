# Release readiness

Updated 2026-12-22. Baseline is B04 (843b60a). Performance work is frozen for the first release.

## Release candidate changes since B04

- `rtl/vram_scan.sv`: a scanout read that landed in the clock of a new line request, with another read in flight, was not counted. The fetch then waited forever and the picture stopped until reset. Seen in simulation only.
- `MACLC475_DEBUG` is off: no perf counters, DDR3 snapshot or Debug OSD page.

## B04 results (36 MB)

- Speedometer 4.02 against a Quadra 605: Graphics 0.915, CPU 1.049, Benchmark Mix 0.954, colour average 1.027 (Mono 0.972, Two 0.979, Four 1.025, Eight 1.080, Sixteen 1.078).
- Norton System Info against a Quadra 700: CPU 0.913, Video 0.963.
- Fit: 40,436 of 41,910 ALMs, 426 of 553 RAM blocks. Timing met, worst setup +0.002 ns (HDMI).

## Before release

- [ ] Build the candidate. All setup and hold slacks positive.
- [ ] One Norton and one Speedometer run match B04.
- [ ] Heap check: after a full Speedometer run, `hc` in MacsBug is clean before saving and again before closing. A97 left a corrupt heap here; the cause was never found and the later builds have not been checked.
- [ ] Soak: extended normal use on the same RBF without a crash, with cold boots, resets and changes of monitor mode and memory size.
- [ ] Floppy: on a writable disposable disk, create a folder, eject, remount and find it there.
- [ ] CD-ROM mounts and reads with stock Main.
- [ ] The RBF goes in `releases/MacLC475_YYYYMMDD.rbf`, unchanged from the one that was soaked.

## Known limits

- No FPU, as in the LC 475's 68LC040.
- 68 and 100 MB need a 128 MB SDRAM module. Smaller modules fall back to 36 MB.
- No sound input, LocalTalk or expansion slot.
- Ethernet and MT32-pi are compiled out for room.
