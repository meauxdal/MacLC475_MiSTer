/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 Elle Ball */

/* timing_bench_main.c -- supervisor-mode timing bench (LC 475 addition).
 *
 * Runs the instruction and memory timing kernels of tests/timing/gen.py
 * (the same ones the Verilator bench times in clocks) on the real machine
 * and times them with VIA1 timer 2 (783.36 kHz). gen.py, run with HW=1,
 * relocates its program to TIMING_BASE and turns each test into a
 * callable fragment with two loops of K turns: setup + body, then setup
 * alone (timing_hw.h). Each loop is bracketed by timing_sample markers.
 *
 * For each cache mode (write-through, then copyback, set through DTT0
 * over $00xxxxxx as the simulator does) and each suite:
 *   1. load the suite's image and the shared data at TIMING_BASE,
 *   2. calibration pass, K = 1: the first, cold run of every test,
 *   3. pick K per test so the timed loop lasts about 20000 ticks (well
 *      inside the 16-bit timer's 83 ms wrap),
 *   4. timed pass,
 *   5. write one JSONL row per test:
 *      {"name","suite","mode","units","um","bsetup","K",
 *       "cal":[a,b],"vec_cal","ticks":[a,b],"vec"}
 *      a and b are the two loops' timer ticks; body clocks per unit =
 *      (a - b) * (CPU Hz / 783360) / (K * units).
 * A first row, "ENV", records the machine state the numbers depend on.
 *
 * Tests run with VBR = TIMING_BASE (the image's vectors for the A-line
 * and TRAP cases, the recovery stubs for the rest), interrupts masked,
 * and the VIA1 timer 2 interrupt disabled; all of it is put back before
 * any OS call. */

#include "bench_types.h"
#include "eject.h"
#include "freestanding.h"
#include "jsonl_writer.h"
#include "exc_frame.h"
#include "timing_hw.h"

extern volatile i16 g_handoff_refnum;
extern volatile i16 g_handoff_drive;
extern u32  g_results_offset;
extern u32  g_results_max_bytes;

extern void install_vbr(void);
extern void install_fline_shim(void) __attribute__((weak));
extern void use_recovery_vbr(void);
extern u32  vbr_table[256];

extern void paint_string(u32 row, u32 col_byte, const char *s, u32 max_chars);
extern void display_wipe(u32 rows);

extern void timing_sample(void);
extern u32  g_t2ch;
extern u32  g_tlog;

#define TB(off)   ((u8 *)(TIMING_BASE + (off)))
#define TARGET_TICKS 20000UL
#define K_MAX     16000UL
#define K_SPECIAL 16UL      /* walkers, cold cases, sort, line fill, RTE */

static u16 r_cal_a[TIMING_N_TESTS], r_cal_b[TIMING_N_TESTS];
static u16 r_a[TIMING_N_TESTS], r_b[TIMING_N_TESTS];
static u16 r_k[TIMING_N_TESTS];
static u8  r_vcal[TIMING_N_TESTS], r_vec[TIMING_N_TESTS];
static u16 r_frame[TIMING_N_TESTS][8];  /* first 8 words of a trap's frame */
static u32 g_itt0_os;

/* Low-memory globals: the address goes through an empty asm so GCC does
 * not treat a fixed small address as a zero-length object. */
static u32 lm32(u32 a) { asm ("" : "+r"(a)); return *(volatile u32 *)a; }
static u16 lm16(u32 a) { asm ("" : "+r"(a)); return *(volatile u16 *)a; }

static JwCtx g_jw_ctx;
static JsonlWriter g_jw;

/* ---- control registers (MOVEC through D0) ---- */
#define MOVEC_RD(ctrl) ({ u32 v_; asm volatile (".short 0x4E7A," #ctrl \
    "\n move.l %%d0,%0" : "=g"(v_) : : "d0"); v_; })
static void wr_dtt0(u32 v) {
    asm volatile ("move.l %0,%%d0\n .short 0x4E7B,0x0006" : : "g"(v) : "d0", "memory");
}
static void wr_itt0(u32 v) {
    asm volatile ("move.l %0,%%d0\n .short 0x4E7B,0x0004" : : "g"(v) : "d0", "memory");
}
static void wr_vbr(u32 v) {
    asm volatile ("move.l %0,%%d0\n .short 0x4E7B,0x0801" : : "g"(v) : "d0", "memory");
}

/* _HwPriv FlushInstructionCache: pushes the data cache and invalidates
 * both caches on the 68040 (raw CPUSHA bus-errors on real Quadra 800
 * silicon, finding 16). Must run with the OS's A-line vector in place. */
static void flush_icache(void) {
    asm volatile (
        "moveq #1,%%d0           \n"
        ".short 0xA198           \n"
        : : : "d0", "a0", "a1", "d1", "d2", "memory"
    );
}

static void write_name(JsonlWriter *w, const char *name) {
    jw_putc(w, '"');
    while (*name) {
        if (*name == '"' || *name == '\\') jw_putc(w, '\\');
        jw_putc(w, *name);
        name++;
    }
    jw_putc(w, '"');
}

static void kv(JsonlWriter *w, const char *key, u32 v) {
    jw_puts(w, ",\""); jw_puts(w, key); jw_puts(w, "\":"); jw_putul(w, v);
}

static void format_hex32(char *out, u32 v) {
    const char *digits = "0123456789ABCDEF";
    int i;
    for (i = 7; i >= 0; i--) { out[i] = digits[v & 0xF]; v >>= 4; }
    out[8] = '\0';
}

static void load_suite(int s, u32 vram, u32 rom, u32 via) {
    u32 *vec = (u32 *)TB(0);
    int i;
    f_memset(TB(0), 0, TIMING_SPAN);
    f_memcpy(TB(0), timing_imgs[s], timing_img_len[s]);
    f_memcpy(TB(TIMING_DATA_OFF), timing_data, sizeof(timing_data));
    /* Vectors the image leaves empty go to the bench's own table. */
    for (i = 2; i < 256; i++) if (vec[i] == 0) vec[i] = vbr_table[i];
    *(u32 *)TB(TIMING_SLOT_VRAM) = vram;
    *(u32 *)TB(TIMING_SLOT_ROM)  = rom;
    *(u32 *)TB(TIMING_SLOT_VIA)  = via;
    flush_icache();
}

/* One pass over suite s (1-based) in cache mode dtt0; cal = K of 1. */
static void run_pass(int s, u32 dtt0, u32 dtt0_os, int cal) {
    volatile u16 *ktab = (volatile u16 *)TB(TIMING_KTAB);
    volatile u16 *log  = (volatile u16 *)TB(TIMING_LOG);
    int t, i = 0;
    char buf[12];

    /* Registers carried between tests start from zero each pass, the
     * walkers at their first lines (D0-D7 = [0..7], A0-A6 = [8..14]). */
    f_memset(TB(TIMING_SLOT_REGS), 0, 15 * 4);
    ((u32 *)TB(TIMING_SLOT_REGS))[8 + 3] = TIMING_BASE + 0x40000UL;  /* A3 */
    ((u32 *)TB(TIMING_SLOT_REGS))[8 + 4] = TIMING_BASE + 0x60000UL;  /* A4 */
    *(u32 *)TB(TIMING_SLOT_A5) = (u32)timing_sample;

    for (t = 0; t < TIMING_N_TESTS; t++) {
        const TimingTest *tt = &timing_tests[t];
        u32 vec;
        if (tt->suite != s) continue;
        ktab[i] = cal ? 0 : (u16)(r_k[t] - 1);
        log[4*i] = log[4*i+1] = log[4*i+2] = log[4*i+3] = 0;

        format_hex32(buf, (u32)t);
        paint_string(28, 4, "test ", 5); paint_string(28, 9, buf + 5, 3);
        paint_string(28, 14, tt->name, 60);

        asm volatile ("move.w #0x2700, %%sr" : : : "memory");
        wr_dtt0(dtt0);
        /* Fetches through a transparent window too, for either privilege:
         * the RTE-to-user case runs user code, which the OS page tables
         * may not allow. */
        wr_itt0(0x0000C000UL);
        wr_vbr(TIMING_BASE);
        vec = (u32)invoke_test_with_recovery(TB(tt->entry));
        asm volatile ("move.w #0x2700, %%sr" : : : "memory");
        use_recovery_vbr();
        wr_itt0(g_itt0_os);
        wr_dtt0(dtt0_os);
        if (vec && !r_frame[t][0] && !r_frame[t][3]) {
            int j;
            for (j = 0; j < 8; j++) r_frame[t][j] = g_exc_frame[j];
        }

        if (cal) {
            r_vcal[t]  = (u8)vec;
            r_cal_a[t] = vec ? 0 : (u16)(log[4*i] - log[4*i+1]);
            r_cal_b[t] = vec ? 0 : (u16)(log[4*i+2] - log[4*i+3]);
        } else {
            r_vec[t] = (u8)vec;
            r_a[t] = vec ? 0 : (u16)(log[4*i] - log[4*i+1]);
            r_b[t] = vec ? 0 : (u16)(log[4*i+2] - log[4*i+3]);
        }
        i++;
    }
}

static void pick_k(int s) {
    int t;
    for (t = 0; t < TIMING_N_TESTS; t++) {
        const TimingTest *tt = &timing_tests[t];
        u32 a, k;
        if (tt->suite != s) continue;
        a = r_cal_a[t] ? r_cal_a[t] : 1;
        k = TARGET_TICKS / a;
        if (k < 1) k = 1;
        if (k > K_MAX) k = K_MAX;
        if (tt->um < 0 && tt->suite <= 5 && k > K_SPECIAL) k = K_SPECIAL;
        r_k[t] = (u16)k;
    }
}

static void write_rows(JsonlWriter *w, int s, const char *mode) {
    int t;
    for (t = 0; t < TIMING_N_TESTS; t++) {
        const TimingTest *tt = &timing_tests[t];
        if (tt->suite != s) continue;
        jw_puts(w, "{\"name\":"); write_name(w, tt->name);
        kv(w, "suite", (u32)s);
        jw_puts(w, ",\"mode\":\""); jw_puts(w, mode); jw_putc(w, '"');
        kv(w, "units", tt->units);
        jw_puts(w, ",\"um\":");
        if (tt->um < 0) jw_puts(w, "-1"); else jw_putul(w, (u32)tt->um);
        kv(w, "bsetup", tt->bsetup);
        kv(w, "K", r_k[t]);
        jw_puts(w, ",\"cal\":["); jw_putul(w, r_cal_a[t]); jw_putc(w, ',');
        jw_putul(w, r_cal_b[t]); jw_putc(w, ']');
        kv(w, "vec_cal", r_vcal[t]);
        jw_puts(w, ",\"ticks\":["); jw_putul(w, r_a[t]); jw_putc(w, ',');
        jw_putul(w, r_b[t]); jw_putc(w, ']');
        kv(w, "vec", r_vec[t]);
        if (r_vec[t] || r_vcal[t]) {
            int j;
            jw_puts(w, ",\"frame\":[");
            for (j = 0; j < 8; j++) {
                if (j) jw_putc(w, ',');
                jw_putul(w, r_frame[t][j]);
            }
            jw_putc(w, ']');
        }
        jw_puts(w, "}\n");
    }
}

void bench_main(void) {
    JsonlWriter *w = &g_jw;
    u32 via, rom, scr, vram, sp, memtop, bufptr, heapend;
    u32 cacr, tc, dtt0_os, dtt1, itt0, itt1;
    u16 row;
    volatile u8 *t2cl, *t2ch, *acr, *ifr, *ier;
    u8 ier0, acr0;
    int ok, m, s;
    static const char *const mode_name[2] = { "wt", "cb" };
    static const u32 mode_dtt0[2] = { 0x0000C000UL, 0x0000C020UL };

    install_vbr();
    if (&install_fline_shim) install_fline_shim();

    g_jw_ctx.refnum      = g_handoff_refnum;
    g_jw_ctx.drive       = g_handoff_drive;
    g_jw_ctx.base_offset = g_results_offset;
    g_jw_ctx.max_bytes   = g_results_max_bytes;
    jw_init(w, &g_jw_ctx);

    display_wipe(480);
    paint_string(4, 4, "SUPERVISOR TIMING BENCH (VIA1 T2)", 40);

    /* Machine state, from the ROM's low-memory globals. */
    via     = lm32(0x01D4);             /* VIA */
    rom     = lm32(0x02AE);             /* ROMBase */
    scr     = lm32(0x0824);             /* ScrnBase */
    row     = lm16(0x0106);             /* ScreenRow */
    memtop  = lm32(0x0108);             /* MemTop */
    bufptr  = lm32(0x010C);             /* BufPtr */
    heapend = lm32(0x0114);             /* HeapEnd */
    asm volatile ("move.l %%sp,%0" : "=g"(sp));
    cacr = MOVEC_RD(0x0002);  tc = MOVEC_RD(0x0003);
    itt0 = g_itt0_os = MOVEC_RD(0x0004);  itt1 = MOVEC_RD(0x0005);
    dtt0_os = MOVEC_RD(0x0006);  dtt1 = MOVEC_RD(0x0007);
    /* A 16-aligned stretch of VRAM below the text this bench paints. */
    vram = (scr + (u32)row * 300UL + 15UL) & ~15UL;

    /* The image's span must be free RAM: below MemTop and BufPtr, above
     * the heap, and not holding our stack. */
    ok = memtop >= TIMING_BASE + TIMING_SPAN
      && (bufptr == 0 || bufptr >= TIMING_BASE + TIMING_SPAN)
      && heapend <= TIMING_BASE
      && !(sp >= TIMING_BASE && sp < TIMING_BASE + TIMING_SPAN);

    jw_puts(w, "{\"name\":\"ENV\"");
    kv(w, "ok", (u32)ok);       kv(w, "base", TIMING_BASE);
    kv(w, "via", via);          kv(w, "rom", rom);
    kv(w, "scrnbase", scr);     kv(w, "screenrow", row);
    kv(w, "vram_test", vram);   kv(w, "memtop", memtop);
    kv(w, "bufptr", bufptr);    kv(w, "heapend", heapend);
    kv(w, "sp", sp);            kv(w, "cacr", cacr);
    kv(w, "tc", tc);            kv(w, "itt0", itt0);
    kv(w, "itt1", itt1);        kv(w, "dtt0", dtt0_os);
    kv(w, "dtt1", dtt1);        kv(w, "n_tests", TIMING_N_TESTS);
    jw_puts(w, "}\n");

    if (!ok) {
        paint_string(16, 4, "SKIPPED: timing span not free RAM", 40);
    } else {
        t2cl = (volatile u8 *)(via + 0x1000);
        t2ch = (volatile u8 *)(via + 0x1200);
        acr  = (volatile u8 *)(via + 0x1600);
        ifr  = (volatile u8 *)(via + 0x1A00);
        ier  = (volatile u8 *)(via + 0x1C00);
        g_t2ch = (u32)t2ch;
        g_tlog = TIMING_BASE + TIMING_LOG;

        asm volatile ("move.w #0x2700, %%sr" : : : "memory");
        ier0 = *ier;
        acr0 = *acr;
        *ier = 0x20;                    /* T2 interrupt off */
        *acr = (u8)(acr0 & ~0x20);      /* T2: timed mode */
        *t2cl = 0xFF;
        *t2ch = 0xFF;                   /* start: free-runs from here on */

        for (m = 0; m < 2; m++) {
            for (s = 1; s <= TIMING_N_SUITES; s++) {
                char buf[4];
                paint_string(16, 4, "mode ", 5); paint_string(16, 9, mode_name[m], 2);
                buf[0] = (char)('0' + s); buf[1] = 0;
                paint_string(16, 14, "suite ", 6); paint_string(16, 20, buf, 1);
                load_suite(s - 1, vram, rom, via);
                run_pass(s, mode_dtt0[m], dtt0_os, 1);
                pick_k(s);
                run_pass(s, mode_dtt0[m], dtt0_os, 0);
                write_rows(w, s, mode_name[m]);
            }
        }

        asm volatile ("move.w #0x2700, %%sr" : : : "memory");
        *ifr = 0x20;                    /* drop any T2 flag we caused */
        *ier = (u8)(0x80 | (ier0 & 0x20));   /* T2 enable as it was */
        *acr = acr0;
    }

    paint_string(4, 4, "TIMING BENCH DONE - writing results...", 45);
    jw_flush(w);
    {
        char buf[12];
        format_hex32(buf, (u32)(u16)w->last_err);
        paint_string(40, 4, "ioResult=", 9);
        paint_string(40, 13, buf + 4, 4);
    }
    paint_string(52, 4, "Power off and extract /Results.jsonl", 40);
}
