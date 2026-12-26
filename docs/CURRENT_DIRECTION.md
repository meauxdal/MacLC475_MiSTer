# Current direction

Updated 2026-12-22.

- First release. Performance work is frozen at B04; see [release readiness](RELEASE_READINESS.md).
- Until then, only fixes for faults go in. Each one restarts the soak.

## Fixed

- One builder, `MacLC475.qpf`. Stock `sys`.
- 25 MHz machine, 75 MHz SDRAM, 4 KB caches, no FPU. Ethernet and MT32-pi off.
- VRAM is in SDRAM (`VRAM_SDRAM`), so a 64 MB or larger module is needed.
- Floppy is the SE/30 drive and image chain on a SWIM2 (`rtl/lc475_floppy.v`), through Main's standard image I/O.
- Release builds leave `MACLC475_DEBUG` out. Add it to the qsf for performance work ([counters](PERF_COUNTERS.md)).

## After the release

- Mono and Two are about 0.2 s short of a Quadra 605. See [performance history](PERFORMANCE_HISTORY.md).
- Free resources without changing cycle counts.

## Working rules

Own routine decisions. Ask for resources, consequential ambiguity or hardware observations. Elle runs Quartus builds and long scripts.
