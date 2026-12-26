/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 Elle Ball */

/* progress.h -- crash resume for the all-in-one pre-boot disk.
 *
 * A 512-byte /Progress file records, per suite, whether it is pending,
 * running, done or given up, which step it last started, and how many
 * result bytes it had committed by then. Every payload checks it at
 * entry (progress_dispatch, from payload_entry_cpu.s), so after a hang
 * and a power cycle the disk carries on by itself:
 *
 *   - suites already done are skipped (chained past);
 *   - a suite that was running when the machine died is either resumed
 *     at the step after the one that hung (benches that opt in with
 *     g_bench_resumable and checkpoint with progress_step), or marked
 *     hung and skipped;
 *   - once every suite is done or hung, the screen says so and stops.
 *
 * Results of a resumed suite carry a {"name":"HUNG",...} row for each
 * step that hung. Per-suite disks (g_prog_offset == 0) skip all of it. */
#ifndef PROGRESS_H
#define PROGRESS_H

#include "bench_types.h"
#include "jsonl_writer.h"

#define PROG_RUN       0   /* progress_dispatch: run this payload's suite */
#define PROG_CHAIN     1   /* g_next_offset/length set: chain there now */
#define PROG_ALL_DONE  2   /* nothing left to run */

#define PROG_SCRATCH   64  /* bench-owned bytes saved with each step */

u32  progress_dispatch(void);
void progress_suite_done(void);

/* For benches. progress_begin reloads the writer and records the hung
 * step on a resumed run; progress_first_step is where to carry on (0 on
 * a fresh run); progress_step commits the results so far and records
 * that `step` is starting. */
void progress_begin(JsonlWriter *w);
u32  progress_first_step(void);
void progress_step(JsonlWriter *w, u32 step);
u8  *progress_scratch(void);

#endif
