/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 Elle Ball */

/* progress.c -- crash resume for the all-in-one pre-boot disk (see
 * progress.h). The tester never sends photos or answers, so a hang must
 * cost as little as possible and be recorded on the disk itself: the
 * procedure is just "if the screen stops changing, power-cycle". */

#include "bench_types.h"
#include "freestanding.h"
#include "jsonl_writer.h"
#include "progress.h"

extern volatile i16 g_handoff_refnum;
extern volatile i16 g_handoff_drive;
extern u32 g_prog_offset, g_suite_index, g_suite_count;
extern u32 g_suite_table[];          /* (offset, length) per suite */
extern u32 g_next_offset, g_next_length;
extern void paint_string(u32 row, u32 col_byte, const char *s, u32 max_chars);

/* Benches that checkpoint with progress_step define this as 1. */
extern const u32 g_bench_resumable __attribute__((weak));

#define MAX_SUITES   8
#define MAX_HANGS    8               /* then give the suite up */
#define ST_PENDING   0
#define ST_RUNNING   1
#define ST_DONE      2
#define ST_HUNG      3               /* gave up: hung, not resumable */

typedef struct {
    u32 state;
    u32 step;                        /* last step started */
    u32 bytes;                       /* results committed when it started */
    u32 hangs;                       /* boots that found it still running */
} SuiteProg;

typedef union {
    struct {
        u32 magic[2];                /* "LC475PRG" */
        u32 version;
        u32 boots;                   /* cold boots (suite 0 entries) */
        SuiteProg s[MAX_SUITES];
        u8  scratch[PROG_SCRATCH];   /* the running suite's own state */
    } r;
    u8 raw[512];
} ProgRec;

static ProgRec g_rec __attribute__((aligned(16)));
static u32 g_resuming;
static u32 g_committed;              /* writer bytes at the last commit */

#ifdef PROG_REHEARSE
/* Rehearsal disks only (CDEFS=-DPROG_REHEARSE, never shipped): fake the
 * hangs a real machine might have, once each, so the resume path can be
 * tried on the core with a reset standing in for the power cycle.
 *   suite 4 (timing, not resumable): hangs at entry -> skipped;
 *   suite 6 (mmu_full): hangs at row 3 -> resumes at row 4;
 *   suite 7 (hw): hangs at the MAP group for $50xxxxxx (step 23+$50). */
static void fake_hang(void)
{
    asm volatile ("move.w #0x2700,%%sr" ::: "memory");
    paint_string(52, 4, "REHEARSAL HANG: reset the core", 40);
    for (;;) ;
}
#define REHEARSE(cond) do { if (cond) fake_hang(); } while (0)
#else
#define REHEARSE(cond) ((void)0)
#endif

static i16 prog_io(int is_read)
{
    JwCtx c;
    c.refnum = g_handoff_refnum;
    c.drive = g_handoff_drive;
    c.base_offset = g_prog_offset;
    c.max_bytes = sizeof g_rec;
    return jw_disk_io(&c, g_prog_offset, g_rec.raw, sizeof g_rec, is_read);
}

static char *put_dec(char *o, u32 v)
{
    char t[11];
    int n = 0;
    do { t[n++] = (char)('0' + v % 10); v /= 10; } while (v);
    while (n) *o++ = t[--n];
    *o = 0;
    return o;
}

static void say(u32 row, const char *a, u32 n1, const char *b, u32 n2)
{
    char buf[64], *o = buf;
    const char *s;
    for (s = a; *s; ) *o++ = *s++;
    o = put_dec(o, n1);
    for (s = b; *s; ) *o++ = *s++;
    if (n2 != 0xFFFFFFFFU) o = put_dec(o, n2);
    *o = 0;
    paint_string(row, 4, buf, 60);
}

u32 progress_dispatch(void)
{
    u32 me = g_suite_index, n = g_suite_count, s;
    SuiteProg *p;

    if (g_prog_offset == 0 || n == 0 || n > MAX_SUITES || me >= n)
        return PROG_RUN;
    if (prog_io(1) != 0)
        return PROG_RUN;             /* unreadable: plain chain as before */
    if (g_rec.r.magic[0] != 0x4C433437U || g_rec.r.magic[1] != 0x35505247U) {
        f_memset(&g_rec, 0, sizeof g_rec);
        g_rec.r.magic[0] = 0x4C433437U;      /* "LC47" */
        g_rec.r.magic[1] = 0x35505247U;      /* "5PRG" */
        g_rec.r.version = 1;
    }
    if (me == 0) g_rec.r.boots++;
    say(28, "boot ", g_rec.r.boots, ", suite ", me + 1);

    for (;;) {
        for (s = 0; s < n; s++)
            if (g_rec.r.s[s].state < ST_DONE) break;
        if (s == n) {
            prog_io(0);
            paint_string(40, 4, "ALL TESTS FINISHED. Power off now.", 40);
            return PROG_ALL_DONE;
        }
        if (s != me) {
            prog_io(0);
            g_next_offset = g_suite_table[2 * s];
            g_next_length = g_suite_table[2 * s + 1];
            return PROG_CHAIN;
        }
        p = &g_rec.r.s[me];
        if (p->state == ST_PENDING) {
            p->state = ST_RUNNING;
            p->step = 0;
            p->bytes = 0;
            p->hangs = 0;
            f_memset(g_rec.r.scratch, 0, PROG_SCRATCH);
            prog_io(0);
            REHEARSE(me == 3);
            return PROG_RUN;
        }
        /* Still RUNNING from an earlier boot: it died in step p->step. */
        p->hangs++;
        say(40, "suite ", me + 1, " hung at step ", p->step);
        if (&g_bench_resumable == 0 || !g_bench_resumable ||
            p->hangs > MAX_HANGS) {
            p->state = ST_HUNG;
            continue;                /* on to the next pending suite */
        }
        g_resuming = 1;
        prog_io(0);
        return PROG_RUN;
    }
}

void progress_suite_done(void)
{
    if (g_prog_offset == 0 || g_suite_index >= MAX_SUITES) return;
    g_rec.r.s[g_suite_index].state = ST_DONE;
    prog_io(0);
    if (g_suite_index + 1 >= g_suite_count)
        paint_string(104, 4, "ALL TESTS FINISHED. Power off now.", 40);
}

void progress_begin(JsonlWriter *w)
{
    SuiteProg *p;
    g_committed = 0;
    if (!g_resuming) return;
    p = &g_rec.r.s[g_suite_index];
    jw_resume(w, p->bytes);
    jw_puts(w, "{\"name\":\"HUNG\",\"step\":");
    jw_putul(w, p->step);
    jw_puts(w, ",\"hangs\":");
    jw_putul(w, p->hangs);
    jw_puts(w, "}\n");
    jw_commit_line(w);
    g_committed = w->written + w->used;
}

u32 progress_first_step(void)
{
    return g_resuming ? g_rec.r.s[g_suite_index].step + 1 : 0;
}

void progress_step(JsonlWriter *w, u32 step)
{
    SuiteProg *p;
    u32 now = w->written + w->used;
    if (now != g_committed) {        /* per-suite disks commit here too */
        jw_commit_line(w);
        g_committed = now;
    }
    if (g_prog_offset == 0) return;
    p = &g_rec.r.s[g_suite_index];
    p->step = step;
    p->bytes = now;
    prog_io(0);
    REHEARSE(!g_resuming && ((g_suite_index == 5 && step == 3) ||
                             (g_suite_index == 6 && step == 23 + 0x50)));
}

u8 *progress_scratch(void)
{
    return g_rec.r.scratch;
}
