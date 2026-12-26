/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 Elle Ball */

/* exc_frame.h -- exception stack frame capture and FPU detection, shared
 * by the supervisor benches (LC 475 additions, see tests/singlestep/
 * UPSTREAM.md).
 *
 * recovery.s copies the 64 bytes at the exception's stack pointer into
 * g_exc_frame before it unwinds, so a crashed row can report the whole
 * frame the CPU pushed: SR, PC, format/vector word and any extra words
 * (format $2/$3 address, format $4 effective address and faulting PC,
 * format $7 access-error state). write_exc_frame() emits only as many
 * words as the frame's format says; an unknown format dumps all 32.
 *
 * detect_fpu() runs FNOP once under recovery: a 68040 executes it, a
 * 68LC040 takes vector 11. Benches record the answer in every row
 * ("fpu":0/1) so a returned results file identifies the CPU it ran on.
 */
#ifndef EXC_FRAME_H
#define EXC_FRAME_H

#include "bench_types.h"
#include "jsonl_writer.h"

extern u16 g_exc_frame[32];                 /* recovery.s */
extern int invoke_test_with_recovery(u8 *entry);

/* Frame length in words for each 68040 format code; 0 = unknown. */
static inline u32 exc_frame_words(u16 fmt_vec)
{
    switch (fmt_vec >> 12) {
    case 0x0: case 0x1: return 4;
    case 0x2: case 0x3: return 6;
    case 0x4:           return 8;
    case 0x7:           return 30;
    default:            return 0;
    }
}

/* Emits ,"frame":[w0,w1,...] (16-bit words, decimal). */
static inline void write_exc_frame(JsonlWriter *w)
{
    u32 n = exc_frame_words(g_exc_frame[3]);
    u32 i;
    if (n == 0) n = 32;
    jw_puts(w, ",\"frame\":[");
    for (i = 0; i < n; i++) {
        if (i) jw_putc(w, ',');
        jw_putul(w, g_exc_frame[i]);
    }
    jw_putc(w, ']');
}

/* Returns 1 if an FPU executes FNOP, 0 if it traps. `buf` must hold 6
 * bytes; `flush` makes the freshly written code visible to the CPU. */
static inline int detect_fpu(u8 *buf, void (*flush)(void))
{
    int vec;
    buf[0] = 0xF2; buf[1] = 0x80;               /* FNOP = F280 0000 */
    buf[2] = 0x00; buf[3] = 0x00;
    buf[4] = 0x4E; buf[5] = 0x75;               /* RTS */
    flush();
    vec = invoke_test_with_recovery(buf);
    asm volatile ("move.w #0x2700, %%sr" : : : "memory");
    return vec == 0;
}

#endif
