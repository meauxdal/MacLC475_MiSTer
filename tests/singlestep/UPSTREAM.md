# Upstream: SingleStepTests

Vendored from Dani's `SingleStepTests/` in github.com/alanswx/MacQuadra800_MiSTer, branch `dual-memory-ddr3-lean`, commit `b370a05` (2026-11-05). Everything under this folder came from there unless it is listed under "Local changes" below. Left out: `prebuilt/` (built disk images) and `preboot/iotest/fixtures/iotest.hda.gz` (16 MB fixture); both can be rebuilt or fetched from upstream.

Purpose here: the real LC 475 test kit described in `docs/REAL_HW_TEST_KIT.md`. Upstream targets a Quadra 800 (full 68040 with FPU, Quadra 800 chipset); the LC 475 work adds timing, 68LC040 FPU trap recording and an LC 475 hardware suite.

## Toolchain (WSL Ubuntu)

- Retro68, m68k only (`build-toolchain.bash --no-ppc --no-carbon`), installed to `~/repos/Retro68-build/toolchain/bin/`. That is the default `RETRO68` in `preboot/common/make/common.mk`, so no env var is needed.
- rb-cli from the rusty-backup repo, lean Linux build: `cargo build --release --locked --bin rb-cli --no-default-features --features pure-zstd,remote,crypto,yaml`. The `.hda` build scripts default to a path that doesn't exist; pass `RB=$HOME/.local/bin/rb-cli` (full path, since `wsl bash -lc` doesn't reliably have `~/.local/bin` on PATH).
- Template disk the `.hda` scripts start from (APM + Apple_HFS at partition 1), made with rb-cli:

```
rb-cli new volume hfs hfs.img --size 39M --name SSTest -q
rb-cli new hd apm testdisk.hda --size 40M --partition rest:Apple_HFS:SSTest --fill 1=hfs.img --align 32K -q
rb-cli mac-scsi-bless -q testdisk.hda
```

Build the all-in-one disk: in `preboot/supervisor_bench`, `RB=$HOME/.local/bin/rb-cli ./build_allinone_hda.sh <template.hda> <out.hda>`; check the boot checksum with `python3 ../../gen/boot_cksum.py <out.hda>`.

## Local changes

- `preboot/supervisor_bench/payload_entry_cpu.s`: the final "DONE" moved from pixel row 56 to row 92. At 56 it overprinted the "Power off and extract /Results.jsonl" line (row 52) on every suite's last screen; 92 also clears the F-line shim report rows (64, 76).
- Exception frames: `recovery.s` saves the 64 bytes at the trap's stack pointer into `g_exc_frame`; `common/runtime/exc_frame.h` writes them as `"frame":[...]` (16-bit words, length from the frame's format code) on every trapped row of the cpu, fpu, cpu_fpu (integration, saverestore) and mmu benches.
- 68LC040 mode: `exc_frame.h` `detect_fpu()` runs FNOP once at start; fpu and cpu_fpu rows carry `"fpu":0/1`. With no FPU, `fpu_bench_main.c` leaves out the FP half of the state dumps and the preloads (all 270 are `FMOVE #imm,FPn` only), so the instruction under test is the first F-line op and its own vector and frame are recorded. Extra fields only; row order and existing fields are unchanged, so `gen/score_vs_oracle.py` still lines rows up.
- Timing suite (new): `preboot/supervisor_bench/timing_bench_main.c` + `timing_sample.s`, Makefile target `timing`, chained into the all-in-one disk between `mmu_full` and `integration` (results region 128 KB). Its kernels come from this repo's `tests/timing/gen.py` run with `HW=1 BASE=0x100000`, which relocates the Verilator timing program and emits each test as a fragment with two VIA1-timer-2-timed loops of K turns (setup + body, setup alone). Six suites, 206 tests: gen.py's five plus a hardware-only sixth (VRAM, ROM, VIA1 and MOVE16 accesses), each in write-through and copyback mode (DTT0 over `$00xxxxxx`). Rows: `{"name","suite","mode","units","um","bsetup","K","cal":[a,b],"vec_cal","ticks":[a,b],"vec"}`, ticks at 783.36 kHz; a leading `ENV` row records VIA/ROM/screen addresses, MemTop/BufPtr/HeapEnd, SP and the cache/MMU control registers, and whether the span at `TIMING_BASE` was free (if not, the suite is skipped).
