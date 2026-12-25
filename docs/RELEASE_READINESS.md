# Release readiness

Updated 2026-12-25. Baseline is B04 (843b60a). Performance work is frozen for the first release.

## Release candidate changes since B04

- `rtl/vram_scan.sv`: a scanout read that landed in the clock of a new line request, with another read in flight, was not counted. The fetch then waited forever and the picture stopped until reset. Seen in simulation only.
- `MACLC475_DEBUG` is off: no perf counters, DDR3 snapshot or Debug OSD page.
- The OSD follows the other Mac cores: floppy first, Video and Advanced pages, the same labels. The joystick button definitions are gone; nothing used them.
- **Floppy Write** (off by default, live) replaces Write Protect on the same status bit, with the opposite meaning.
- New under Advanced: **Clear PRAM and reset** and **Interrupt (NMI)**.
- A PRAM image picked while the Mac runs waits for the next reset, with **Changes pending** shown.
- `MacLC475.sdc` gives the fitter extra margin on the scaler's HDMI paths, its horizontal counter included. That counter was the whole of the miss in the build before B10 (-0.068 ns).

B05 (dbb00ac) has only the first two changes. It missed timing on the HDMI clock: setup -0.177 ns, 39,584 ALMs.

## B04 results (36 MB)

- Speedometer 4.02 against a Quadra 605: Graphics 0.915, CPU 1.049, Benchmark Mix 0.954, colour average 1.027 (Mono 0.972, Two 0.979, Four 1.025, Eight 1.080, Sixteen 1.078).
- Norton System Info against a Quadra 700: CPU 0.913, Video 0.963.
- Fit: 40,436 of 41,910 ALMs, 426 of 553 RAM blocks. Timing met, worst setup +0.002 ns (HDMI).

## Release plan

Forums and Discord first. The core goes into the official MiSTer distribution after our Main_MiSTer patch is accepted (cff6933, `is_mac_scsi_optimized()` for `maclc475`).

## Before release

- [x] Build the candidate. All setup and hold slacks positive. B10 (2fdd616, 2026-12-25, seed 40): worst setup +0.269 ns (HDMI), 75 MHz +0.638, worst hold +0.214, 39,617 ALMs, 420 RAM blocks. The normal report covers the 100 C corner only; a separate check of all four corners is clean too: worst setup +0.121 ns (HDMI) and 75 MHz +0.299, both at slow -40 C, worst hold +0.081 at fast -40 C.
- [x] Simulation regressions at 0a9ffac (same RTL as B10): CPU, MMU, memory sweep, timing, scanout, sound, PRAM, ADB, VIA and floppy all pass. `tests/tb_dafb_ntsc.sv` fails on its own stale starting value since b3f5713 and passes with that corrected. The video startup guard bench was not run.
- [ ] Thousands of colors: B10 shows every line one pixel too far right, with the last pixel lost and a stray one at the left. Fixed in `rtl/dafb.sv` after B10 and checked pixel by pixel in `tests/tb_dafb_pixels.sv`; it needs a new build. On that build: timing met, the picture right in Thousands at 640x480p, 640x480i and 512x384p, one Speedometer run level with B10, and the soak.
- Test B10, the highest tag on both MiSTers. B09 and B11 were second copies of B07 and B08 (which missed timing), deleted from both on 2026-12-25; the next build may be tagged B11 again.
- [x] One Norton and one Speedometer run match B04. B10 on the living room MiSTer at 36 MB, 2026-12-25: every Norton CPU figure is the same as B04 (0.913 overall) and Video is 0.964 (0.963). Speedometer Graphics 0.916, CPU 1.049, Benchmark Mix 0.954, colour average 1.027 (Mono 0.973, Two 0.978, Four 1.030, Eight 1.079, Sixteen 1.075). The largest Norton drop is DrawText, 0.815 to 0.810.
- [x] Heap check: `hc` in MacsBug is clean around a save and a quit in Speedometer. B10, 2026-12-25: six checks, all ok, no crash. They were Speedometer after a full run, then the Finder; Speedometer after a save and before a quit, then the Finder after that quit; Speedometer before a save and quit together, then the Finder after that quit. After shutdown, the Machine Records file on living's disk is intact, with the three B10 saves in it (B10, B10a, B10b). A97 crashed here after a save, on the way back to the Finder, with a corrupt Speedometer heap; when the heap went bad and why were never found. The Machine Records file it left unreadable is no clue: the save wrote it correctly, and the crash only kept the Mac from updating the file's length on disk.
- [ ] Soak: extended normal use on the same RBF without a crash, with cold boots, resets and changes of monitor mode and memory size.
- [x] Floppy: with Floppy Write off, a disk mounts locked. With it on, on a disposable disk, create a folder, eject, remount and find it there. Elle confirmed floppies working on 2026-12-25.
- [x] Clear PRAM and reset: the machine restarts on default settings and they stick after a core reload. Elle confirmed it working on 2026-12-25.
- [x] PRAM image picked while the Mac runs: the Mac keeps running, **Changes pending** shows, and **Apply and reset** brings it up on the new PRAM. Elle confirmed it working on 2026-12-25.
- [x] Interrupt (NMI): one press enters MacsBug once, and `g` resumes. Used for all six heap checks on B10.
- [x] CD-ROM mounts and reads with our patched Main. Elle confirmed it on 2026-12-25.
- [ ] Stock Main 20261203: the Mac starts, and hard disks, floppies, PRAM and the menus work. The CD-ROM drive is expected to be missing: `ncr53c96.sv` only answers as SCSI ID 3 once Main returns the drive's identity block, and stock Main doesn't do that for this core. Check that a CD image picked there does no harm. PRAM confirmed on stock by Elle on 2026-12-25 (bedroom, B10).
- [ ] The RBF goes in `releases/MacLC475_YYYYMMDD.rbf`, unchanged from the one that was soaked.

## Known limits

- No CD-ROM drive without our Main patch.
- No FPU, as in the LC 475's 68LC040.
- 68 and 100 MB need a 128 MB SDRAM module. Smaller modules fall back to 36 MB.
- No sound input, LocalTalk or expansion slot.
- Ethernet and MT32-pi are compiled out for room.
