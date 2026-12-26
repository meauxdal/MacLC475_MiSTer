# Mac LC 475 for MiSTer

A MiSTer FPGA implementation of the Macintosh LC 475.

## Setup

- An SDRAM module of 64 MB or more is required. The 68 MB and 100 MB memory settings need 128 MB.
- The Macintosh LC 475 ROM has an MD5 hash of 76FAB51D93F024D805FAFD8F5C8F46A3. MiSTer expects it at games/MacLC475/boot0.rom. ROM images are not provided.
- Mount a SCSI hard disk image, a CD-ROM image or a 3.5" floppy image from the OSD.
- Memory, model and monitor changes take effect with **Apply and reset**.
- The CD-ROM drive needs a version of Main_MiSTer with LC 475 CD-ROM support. Without it, the Mac sees no CD-ROM drive.
- For BIN/CUE discs, select the `.cue` file and keep the referenced `.bin` file alongside it.
- Floppies are write-protected until **Floppy Write** is turned on.
- To keep settings such as the startup disk, mount a PRAM image (`.nvr`, 512 bytes) under **Advanced**. An image picked while the Mac runs is loaded by **Apply and reset**; the menu shows **Changes pending** until then. **Clear PRAM and reset** is there too.
- **Interrupt (NMI)** under **Advanced** is the programmer's switch, for MacsBug.

## Status

Mac OS 7.5.5 runs. Speed is close to a real Quadra 605: Speedometer 4.02 rates the core 0.95 on its benchmark mix and 1.03 on its colour tests, where a Quadra 605 is 1.0.

Like the LC 475 itself, the core has no FPU. Sound input, LocalTalk and the expansion slot are not implemented.

## License

This core is distributed under the GNU General Public License, version 2 or (at your option) any later version; see [LICENSE](LICENSE). Individual files keep the notices of their authors.

Files written for this core that carry an `SPDX-License-Identifier: GPL-2.0-or-later` header are Copyright (C) 2026 Elle Ball.

Other people's work in this repository:

- The core started from the Macintosh Quadra 800 core, [alanswx/MacQuadra800_MiSTer](https://github.com/alanswx/MacQuadra800_MiSTer), by Dani, Alan Steremberg and contributors. That includes the 68040 CPU, the DDR3 VRAM, store buffer and ROM cache, and `tests/singlestep` (see [its UPSTREAM.md](tests/singlestep/UPSTREAM.md); the LC 475 additions there are marked in each file).
- Daniel Baum wrote the SWIM2, the floppy chain, the SDRAM VRAM path and many of the timing benches.
- The `se30_*` modules come from db0's MacSE30_MiSTer core.
