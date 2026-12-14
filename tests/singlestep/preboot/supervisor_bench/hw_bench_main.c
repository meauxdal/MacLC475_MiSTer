/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 Elle Ball */

/* hw_bench_main.c -- LC 475 hardware probe suite (LC 475 addition).
 *
 * Records what the machine's own hardware answers, as raw values, so a
 * run on a real LC 475 can be diffed against the same run on the core
 * (docs/REAL_HW_TEST_KIT.md, "The LC 475's own hardware"). Rows, in the
 * order they are taken (safest first, the address walk last):
 *
 *   ID     machine identity from the ROM, in the OS's own state: control
 *          registers, low-memory globals, ROM header, FPU detection,
 *          Gestalt answers and the whole 256-byte PRAM (via Cuda).
 *   REG    register dumps per device (VIA1, VIA2, SCSI, SWIM2, EASC,
 *          MEMCjr, the I/O config words, the ID register, DAFB). Only
 *          registers with no read side effect are read: no VIA ORB, T1CL,
 *          T2CL or SR, no 53C96 FIFO or interrupt register, no SWIM2 data,
 *          error or parameter register, no DAFB VBL-clear or palette data.
 *   IOWALK one byte read at +$FFC of every 4 KB page of the I/O block.
 *   VRAM   size and mirroring: a distinct tag written at every 128 KB of
 *          $F9000000-$F93FFFFF, all read back, originals restored.
 *   TICK   periods, in VIA1 T2 ticks (783.36 kHz), of the VIA1 CA1 tick,
 *          the DAFB VBL status bit and VIA2 CA1 (slot interrupt).
 *   MAP    the whole 32-bit space, one longword read at +$FFFFC of every
 *          megabyte; one row per 16 MB with each read's vector (2 hex
 *          digits each, 00 = data came back) and the values. Runs of
 *          all-fault rows with the same pattern are merged ("n").
 *
 * Accesses are physical: the OS's tables cover $00-$7F, so each probe
 * sets DTT0 over its own quarter ($00-$3F copyback, as the timing bench
 * does over $00; $40-$7F cache-inhibited) and $80-$FF is the OS's own
 * DTT1 window (physical, cache-inhibited). Every probe runs under
 * recovery, so a bus error is a result (vector 2 and its frame), not a
 * crash. The screen shows what is being probed; if the machine hangs,
 * that line is the result. The writer commits after every section. */

#include "bench_types.h"
#include "eject.h"
#include "freestanding.h"
#include "jsonl_writer.h"
#include "exc_frame.h"
#include "progress.h"

extern volatile i16 g_handoff_refnum;
extern volatile i16 g_handoff_drive;
extern u32  g_results_offset;
extern u32  g_results_max_bytes;

extern void install_vbr(void);
extern void install_fline_shim(void) __attribute__((weak));
extern void use_recovery_vbr(void);
extern void use_os_vbr(void);

extern void paint_string(u32 row, u32 col_byte, const char *s, u32 max_chars);
extern void display_wipe(u32 rows);

extern u32 g_pa, g_pv;
extern void probe_rl(void), probe_rw(void), probe_rb(void), probe_wl(void);
extern u32 gestalt_call(u32 selector, u32 *response);
extern u32 read_xpram(u8 *buf, u32 count_start);

#define IO_BASE    0x50000000UL
#define DAFB_BASE  0xF9800000UL
#define VRAM_BASE  0xF9000000UL
#define TICK_TIMEOUT 300000UL   /* ~380 ms of T2 ticks */

static JwCtx g_jw_ctx;
static JsonlWriter g_jw;

/* Crash resume (progress.h): every step below is numbered and
 * checkpointed before it runs, so a probe that hangs a real machine
 * costs only its own step; after the power cycle the suite carries on at
 * the next one. Numbers must not depend on what the machine answers. */
const u32 g_bench_resumable = 1;
#define STEP_ID      0
#define STEP_REG     1      /* 12 register blocks: 1..12 */
#define STEP_IOWALK 13      /* 8 groups of 8 pages: 13..20 */
#define STEP_VRAM   21
#define STEP_TICK   22
#define STEP_MAP    23      /* 256 x 16 MB: 23..278 */
static u32 g_first;         /* first step to run (0 unless resumed) */
static int go(JsonlWriter *w, u32 step) {
    if (step < g_first) return 0;
    progress_step(w, step);
    return 1;
}
static u32 g_dtt0_os;
static u8  g_fpu_buf[8];
static u8  g_pram[256];

static u32 lm32(u32 a) { asm ("" : "+r"(a)); return *(volatile u32 *)a; }
static u16 lm16(u32 a) { asm ("" : "+r"(a)); return *(volatile u16 *)a; }
static u8  lm8(u32 a)  { asm ("" : "+r"(a)); return *(volatile u8 *)a; }

#define MOVEC_RD(ctrl) ({ u32 v_; asm volatile (".short 0x4E7A," #ctrl \
    "\n move.l %%d0,%0" : "=g"(v_) : : "d0"); v_; })
static void wr_dtt0(u32 v) {
    asm volatile ("move.l %0,%%d0\n .short 0x4E7B,0x0006" : : "g"(v) : "d0", "memory");
}
static u16 get_sr(void) { u16 v; asm volatile ("move.w %%sr,%0" : "=d"(v)); return v; }
static void set_sr(u16 v) { asm volatile ("move.w %0,%%sr" : : "d"(v) : "memory"); }
static void mask_ints(void) { asm volatile ("move.w #0x2700, %%sr" : : : "memory"); }

/* _HwPriv FlushInstructionCache (raw CPUSHA bus-errors on real 68040
 * Macs, finding 16). */
static void flush_caches(void) {
    asm volatile ("moveq #1,%%d0\n .short 0xA198"
                  : : : "d0", "d1", "d2", "a0", "a1", "memory");
}

/* ---- JSONL helpers ---- */
static void kv(JsonlWriter *w, const char *key, u32 v) {
    jw_puts(w, ",\""); jw_puts(w, key); jw_puts(w, "\":"); jw_putul(w, v);
}
static void put_hex(JsonlWriter *w, u32 v, int digits) {
    static const char hx[] = "0123456789abcdef";
    int i;
    for (i = digits - 1; i >= 0; i--) jw_putc(w, hx[(v >> (4 * i)) & 0xF]);
}
static void kstr(JsonlWriter *w, const char *key, const char *s) {
    jw_puts(w, ",\""); jw_puts(w, key); jw_puts(w, "\":\""); jw_puts(w, s);
    jw_putc(w, '"');
}
static void end_row(JsonlWriter *w) { jw_puts(w, "}\n"); }

static void hex8(char *out, u32 v) {
    static const char hx[] = "0123456789ABCDEF";
    int i;
    for (i = 7; i >= 0; i--) { out[i] = hx[v & 0xF]; v >>= 4; }
    out[8] = 0;
}
static void status(const char *what, u32 addr) {
    char buf[9];
    hex8(buf, addr);
    paint_string(16, 4, "                                        ", 40);
    paint_string(16, 4, what, 20);
    paint_string(16, 26, buf, 8);
}

/* ---- probes ---- */
/* DTT0 for a physical access to addr: the OS's tables map $00-$7F, its
 * DTT1 already makes $80-$FF physical. */
static u32 dtt0_for(u32 addr) {
    if (addr < 0x40000000UL) return 0x003FC020UL;   /* $00-$3F copyback */
    if (addr < 0x80000000UL) return 0x403FC040UL;   /* $40-$7F CI serial */
    return g_dtt0_os;
}

static u32 probe(void (*fn)(void), u32 addr, u32 wval) {
    u32 vec;
    g_pa = addr;
    g_pv = wval;
    mask_ints();
    wr_dtt0(dtt0_for(addr));
    vec = (u32)invoke_test_with_recovery((u8 *)fn);
    mask_ints();
    wr_dtt0(g_dtt0_os);
    return vec;
}

/* ---- ID ---- */
static const u32 gestalt_sel[] = {
    0x6D616368, /* mach */ 0x63707574, /* cput */ 0x70726F63, /* proc */
    0x66707520, /* fpu  */ 0x6D6D7520, /* mmu  */ 0x72616D20, /* ram  */
    0x6C72616D, /* lram */ 0x726F6D20, /* rom  */ 0x726F6D76, /* romv */
    0x61646472, /* addr */ 0x68647772, /* hdwr */ 0x71642020, /* qd   */
    0x766D2020, /* vm   */ 0x736E6420, /* snd  */ 0x6B626420, /* kbd  */
    0x73797376, /* sysv */
};
#define N_GESTALT (sizeof(gestalt_sel) / sizeof(gestalt_sel[0]))

static const struct { const char *name; u16 addr; u8 size; } lowmem[] = {
    { "MemTop", 0x0108, 4 }, { "BufPtr", 0x010C, 4 }, { "HeapEnd", 0x0114, 4 },
    { "CPUFlag", 0x012F, 1 }, { "Ticks", 0x016A, 4 }, { "VIA", 0x01D4, 4 },
    { "SCCRd", 0x01D8, 4 }, { "SCCWr", 0x01DC, 4 }, { "IWM", 0x01E0, 4 },
    { "Time", 0x020C, 4 }, { "ROM85", 0x028E, 2 }, { "ROMBase", 0x02AE, 4 },
    { "ScrnBase", 0x0824, 4 }, { "ScreenRow", 0x0106, 2 },
    { "HWCfgFlags", 0x0B22, 2 }, { "SCSIBase", 0x0C00, 4 },
    { "ASCBase", 0x0CC0, 4 }, { "MMUType", 0x0CB1, 1 }, { "BoxFlag", 0x0CB3, 1 },
    { "VIA2", 0x0CEC, 4 }, { "UnivROMFlags", 0x0DD8, 4 },
};
#define N_LOWMEM (sizeof(lowmem) / sizeof(lowmem[0]))

static void row_id(JsonlWriter *w, u16 sr_os) {
    u32 rom = lm32(0x02AE), i, err, resp;
    int fpu;

    jw_puts(w, "{\"name\":\"ID\"");
    kv(w, "sr", sr_os);
    kv(w, "cacr", MOVEC_RD(0x0002)); kv(w, "tc", MOVEC_RD(0x0003));
    kv(w, "itt0", MOVEC_RD(0x0004)); kv(w, "itt1", MOVEC_RD(0x0005));
    kv(w, "dtt0", MOVEC_RD(0x0006)); kv(w, "dtt1", MOVEC_RD(0x0007));
    kv(w, "urp", MOVEC_RD(0x0806));  kv(w, "srp", MOVEC_RD(0x0807));
    for (i = 0; i < N_LOWMEM; i++) {
        u32 v = lowmem[i].size == 4 ? lm32(lowmem[i].addr)
              : lowmem[i].size == 2 ? lm16(lowmem[i].addr) : lm8(lowmem[i].addr);
        kv(w, lowmem[i].name, v);
    }
    /* ROM header: checksum, version, sub-version, ... (first 32 bytes). */
    jw_puts(w, ",\"rom_hdr\":\"");
    for (i = 0; i < 8; i++) put_hex(w, *(volatile u32 *)(rom + 4 * i), 8);
    jw_putc(w, '"');

    fpu = detect_fpu(g_fpu_buf, flush_caches);
    kv(w, "fpu", (u32)fpu);

    /* Gestalt and PRAM through the ROM, in the OS's own state. */
    use_os_vbr();
    set_sr(sr_os);
    jw_puts(w, ",\"gestalt\":{");
    for (i = 0; i < N_GESTALT; i++) {
        u32 s = gestalt_sel[i];
        char k[5];
        resp = 0;
        err = gestalt_call(s, &resp);
        k[0] = (char)(s >> 24); k[1] = (char)(s >> 16);
        k[2] = (char)(s >> 8);  k[3] = (char)s; k[4] = 0;
        if (i) jw_putc(w, ',');
        jw_putc(w, '"'); jw_puts(w, k); jw_puts(w, "\":[");
        jw_putul(w, err & 0xFFFF); jw_putc(w, ','); jw_putul(w, resp);
        jw_putc(w, ']');
    }
    jw_putc(w, '}');
    f_memset(g_pram, 0, sizeof g_pram);
    err = read_xpram(g_pram, (256UL << 16) | 0);
    mask_ints();
    use_recovery_vbr();
    kv(w, "pram_err", err & 0xFFFF);
    jw_puts(w, ",\"pram\":\"");
    for (i = 0; i < 256; i++) put_hex(w, g_pram[i], 2);
    jw_putc(w, '"');
    end_row(w);
}

/* ---- REG ---- */
static void dump(JsonlWriter *w, const char *dev, u32 base, u32 stride,
                 void (*fn)(void), u32 size, const u8 *idx, u32 n) {
    u32 vec[64], val[64], i;
    status(dev, base);
    for (i = 0; i < n; i++) {
        vec[i] = probe(fn, base + idx[i] * stride, 0);
        val[i] = vec[i] ? 0 : g_pv;
    }
    jw_puts(w, "{\"name\":\"REG\"");
    kstr(w, "dev", dev); kv(w, "base", base); kv(w, "stride", stride);
    kv(w, "size", size);
    jw_puts(w, ",\"idx\":[");
    for (i = 0; i < n; i++) { if (i) jw_putc(w, ','); jw_putul(w, idx[i]); }
    jw_puts(w, "],\"vec\":\"");
    for (i = 0; i < n; i++) put_hex(w, vec[i], 2);
    jw_puts(w, "\",\"val\":[");
    for (i = 0; i < n; i++) { if (i) jw_putc(w, ','); jw_putul(w, val[i]); }
    jw_putc(w, ']');
    end_row(w);
}

static void rows_reg(JsonlWriter *w) {
    static const u8 via_idx[]  = { 2, 3, 5, 6, 7, 9, 11, 12, 13, 14, 15 };
    static const u8 scsi_idx[] = { 0, 1, 3, 4, 6, 7, 8, 11, 12, 14 };
    static const u8 swim_idx[] = { 4, 5, 6, 7 };
    static const u8 ramdac_idx[] = { 0, 8 };            /* +$00, +$20 */
    u8 seq[64];
    u8 swatch[63];
    u32 i, j;
    for (i = 0; i < 64; i++) seq[i] = (u8)i;
    for (i = 0, j = 0; i < 64; i++) if (i != 5) swatch[j++] = (u8)i;  /* $114 */

    u32 k = STEP_REG;
#define DUMP(...) do { if (go(w, k)) dump(w, __VA_ARGS__); k++; } while (0)
    DUMP("via1",   IO_BASE + 0x00000, 0x200, probe_rb, 1, via_idx, sizeof via_idx);
    DUMP("via2",   IO_BASE + 0x02000, 0x200, probe_rb, 1, via_idx, sizeof via_idx);
    DUMP("scsi",   IO_BASE + 0x10000, 0x10,  probe_rb, 1, scsi_idx, sizeof scsi_idx);
    DUMP("swim2",  IO_BASE + 0x1E000, 0x200, probe_rb, 1, swim_idx, sizeof swim_idx);
    DUMP("easc",   IO_BASE + 0x14800, 1,     probe_rb, 1, seq, 16);
    DUMP("memcjr", IO_BASE + 0x0E000, 4,     probe_rl, 4, seq, 16);
    DUMP("iocfg",  IO_BASE + 0x18000, 0x100, probe_rw, 2, seq, 32);
    DUMP("id",     0x5FFFFFFCUL,      4,     probe_rl, 4, seq, 1);
    DUMP("dafb",   DAFB_BASE + 0x000, 4,     probe_rl, 4, seq, 64);
    DUMP("swatch", DAFB_BASE + 0x100, 4,     probe_rl, 4, swatch, 63);
    DUMP("ramdac", DAFB_BASE + 0x200, 4,     probe_rl, 4, ramdac_idx, 2);
    DUMP("clkgen", DAFB_BASE + 0x300, 4,     probe_rl, 4, seq, 16);
#undef DUMP
}

/* ---- IOWALK ---- */
/* One row per 8 pages (32 KB), so a page that hangs costs only its
 * group of 8. */
static void row_iowalk(JsonlWriter *w, u32 grp) {
    u32 vec[8], val[8], i, base = IO_BASE + grp * 0x8000;
    status("iowalk", base);
    for (i = 0; i < 8; i++) {
        vec[i] = probe(probe_rb, base + i * 0x1000 + 0xFFC, 0);
        val[i] = vec[i] ? 0 : g_pv;
    }
    jw_puts(w, "{\"name\":\"IOWALK\"");
    kv(w, "base", base); kv(w, "step", 0x1000); kv(w, "off", 0xFFC);
    jw_puts(w, ",\"vec\":\"");
    for (i = 0; i < 8; i++) put_hex(w, vec[i], 2);
    jw_puts(w, "\",\"val\":[");
    for (i = 0; i < 8; i++) { if (i) jw_putc(w, ','); jw_putul(w, val[i]); }
    jw_putc(w, ']');
    end_row(w);
}

/* ---- VRAM ---- */
#define VR_N    32
#define VR_STEP 0x20000UL
#define VR_OFF  0x1F0UL
static void row_vram(JsonlWriter *w) {
    u32 vr[VR_N], orig[VR_N], vw[VR_N], vb[VR_N], rb[VR_N];
    int i;
    status("vram", VRAM_BASE);
    for (i = 0; i < VR_N; i++) {
        vr[i] = probe(probe_rl, VRAM_BASE + i * VR_STEP + VR_OFF, 0);
        orig[i] = g_pv;
    }
    for (i = 0; i < VR_N; i++)
        vw[i] = vr[i] ? 0xFF : probe(probe_wl, VRAM_BASE + i * VR_STEP + VR_OFF,
                                     0x5A000000UL | ((u32)i << 8) | (u32)i);
    for (i = 0; i < VR_N; i++) {
        vb[i] = probe(probe_rl, VRAM_BASE + i * VR_STEP + VR_OFF, 0);
        rb[i] = vb[i] ? 0 : g_pv;
    }
    /* Highest first, so an aliased location ends with the original value
     * of its lowest alias (all aliases held the same original). */
    for (i = VR_N - 1; i >= 0; i--)
        if (!vr[i]) probe(probe_wl, VRAM_BASE + i * VR_STEP + VR_OFF, orig[i]);

    jw_puts(w, "{\"name\":\"VRAM\"");
    kv(w, "base", VRAM_BASE); kv(w, "step", VR_STEP); kv(w, "off", VR_OFF);
    jw_puts(w, ",\"tag\":\"5A00iiii\",\"vec_r\":\"");
    for (i = 0; i < VR_N; i++) put_hex(w, vr[i], 2);
    jw_puts(w, "\",\"vec_w\":\"");
    for (i = 0; i < VR_N; i++) put_hex(w, vw[i], 2);
    jw_puts(w, "\",\"vec_b\":\"");
    for (i = 0; i < VR_N; i++) put_hex(w, vb[i], 2);
    jw_puts(w, "\",\"orig\":[");
    for (i = 0; i < VR_N; i++) { if (i) jw_putc(w, ','); jw_putul(w, vr[i] ? 0 : orig[i]); }
    jw_puts(w, "],\"rb\":[");
    for (i = 0; i < VR_N; i++) { if (i) jw_putc(w, ','); jw_putul(w, rb[i]); }
    jw_putc(w, ']');
    end_row(w);
}

/* ---- TICK ---- */
static volatile u8 *t2cl, *t2ch;
static u16 t2_read(void) {
    u8 h1 = *t2ch, l = *t2cl, h2 = *t2ch;
    if (h1 != h2) { l = *t2cl; h1 = h2; }
    return (u16)((h1 << 8) | l);
}

#define N_TICK 9
static void row_tick(JsonlWriter *w, const char *src, int kind,
                     volatile u8 *via1_ifr, volatile u8 *via2_ifr) {
    volatile u32 *dafb_stat = (volatile u32 *)(DAFB_BASE + 0x108);
    volatile u32 *dafb_clr  = (volatile u32 *)(DAFB_BASE + 0x114);
    u32 t[N_TICK], acc;
    u16 prev, now;
    int n, got = 0;

    status(src, 0);
    for (n = 0; n < N_TICK; n++) t[n] = 0;
    if (kind == 0) *via1_ifr = 0x02;
    else { *dafb_clr = 0; if (kind == 2) *via2_ifr = 0x02; }
    prev = t2_read();
    for (n = 0; n < N_TICK; n++) {
        int hit = 0;
        acc = 0;
        while (acc < TICK_TIMEOUT) {
            now = t2_read();
            acc += (u16)(prev - now);
            prev = now;
            if (kind == 0)      hit = (*via1_ifr & 0x02) != 0;
            else if (kind == 1) hit = (*dafb_stat & 1) != 0;
            else                hit = (*via2_ifr & 0x02) != 0;
            if (hit) break;
        }
        if (!hit) break;
        t[n] = acc;
        got++;
        if (kind == 0) *via1_ifr = 0x02;
        else { *dafb_clr = 0; if (kind == 2) *via2_ifr = 0x02; }
    }
    jw_puts(w, "{\"name\":\"TICK\"");
    kstr(w, "src", src); kv(w, "got", (u32)got); kv(w, "timeout", TICK_TIMEOUT);
    jw_puts(w, ",\"t\":[");
    for (n = 0; n < N_TICK; n++) { if (n) jw_putc(w, ','); jw_putul(w, t[n]); }
    jw_putc(w, ']');
    end_row(w);
}

static void rows_tick(JsonlWriter *w) {
    u32 via = lm32(0x01D4), via2 = lm32(0x0CEC);
    volatile u8 *acr = (volatile u8 *)(via + 0x1600);
    volatile u8 *ier = (volatile u8 *)(via + 0x1C00);
    volatile u8 *ifr = (volatile u8 *)(via + 0x1A00);
    volatile u8 *ifr2 = (volatile u8 *)(via2 + 0x1A00);
    u8 ier0, acr0;
    int dafb_ok;

    t2cl = (volatile u8 *)(via + 0x1000);
    t2ch = (volatile u8 *)(via + 0x1200);
    mask_ints();
    ier0 = *ier;
    acr0 = *acr;
    *ier = 0x20;                        /* T2 interrupt off */
    *acr = (u8)(acr0 & ~0x20);          /* T2 timed mode */
    *t2cl = 0xFF;
    *t2ch = 0xFF;                       /* start: free-runs from here on */

    row_tick(w, "via1_ca1", 0, ifr, ifr2);
    /* The DAFB polls are plain reads: only if its status reads at all. */
    dafb_ok = probe(probe_rl, DAFB_BASE + 0x108, 0) == 0;
    if (dafb_ok) {
        row_tick(w, "dafb_vbl", 1, ifr, ifr2);
        if (via2) row_tick(w, "via2_ca1", 2, ifr, ifr2);
    }

    *ifr = 0x20;
    *ier = (u8)(0x80 | (ier0 & 0x20));
    *acr = acr0;
}

/* ---- MAP ---- */
static void rows_map(JsonlWriter *w) {
    u32 vec[16], val[16];
    u32 run_base = 0, run_n = 0;
    u8  run_vec[16];
    u32 g, i, g0 = 0;
    u8 *sc = progress_scratch();     /* run state, saved with each step */

    if (g_first > STEP_MAP) {
        /* Resumed past a hung group: take back the run as it stood when
         * that group started, and close it there (the hung group breaks
         * it). The group itself has a HUNG row. */
        g0 = g_first - STEP_MAP;
        f_memcpy(&run_base, sc, 4);
        f_memcpy(&run_n, sc + 4, 4);
        f_memcpy(run_vec, sc + 8, 16);
        if (run_n) {
            jw_puts(w, "{\"name\":\"MAP\"");
            kv(w, "base", run_base); kv(w, "n", run_n);
            jw_puts(w, ",\"vec\":\"");
            for (i = 0; i < 16; i++) put_hex(w, run_vec[i], 2);
            jw_putc(w, '"');
            end_row(w);
            run_n = 0;
        }
    }

    for (g = g0; g < 256; g++) {
        u32 base = g << 24;
        int any_data = 0;
        f_memcpy(sc, &run_base, 4);
        f_memcpy(sc + 4, &run_n, 4);
        f_memcpy(sc + 8, run_vec, 16);
        go(w, STEP_MAP + g);
        if ((g & 15) == 0 || g == g0) status("map", base);
        for (i = 0; i < 16; i++) {
            vec[i] = probe(probe_rl, base + (i << 20) + 0xFFFFC, 0);
            val[i] = vec[i] ? 0 : g_pv;
            if (!vec[i]) any_data = 1;
        }
        if (!any_data && run_n) {
            int same = 1;
            for (i = 0; i < 16; i++) if (run_vec[i] != (u8)vec[i]) same = 0;
            if (same) { run_n++; continue; }
        }
        if (run_n) {                    /* close the all-fault run */
            jw_puts(w, "{\"name\":\"MAP\"");
            kv(w, "base", run_base); kv(w, "n", run_n);
            jw_puts(w, ",\"vec\":\"");
            for (i = 0; i < 16; i++) put_hex(w, run_vec[i], 2);
            jw_putc(w, '"');
            end_row(w);
            run_n = 0;
        }
        if (!any_data) {
            run_base = base; run_n = 1;
            for (i = 0; i < 16; i++) run_vec[i] = (u8)vec[i];
            continue;
        }
        jw_puts(w, "{\"name\":\"MAP\"");
        kv(w, "base", base); kv(w, "n", 1);
        jw_puts(w, ",\"vec\":\"");
        for (i = 0; i < 16; i++) put_hex(w, vec[i], 2);
        jw_puts(w, "\",\"val\":[");
        for (i = 0; i < 16; i++) { if (i) jw_putc(w, ','); jw_putul(w, val[i]); }
        jw_putc(w, ']');
        end_row(w);
        if ((g & 15) == 15) jw_commit_line(w);
    }
    if (run_n) {
        jw_puts(w, "{\"name\":\"MAP\"");
        kv(w, "base", run_base); kv(w, "n", run_n);
        jw_puts(w, ",\"vec\":\"");
        for (i = 0; i < 16; i++) put_hex(w, run_vec[i], 2);
        jw_putc(w, '"');
        end_row(w);
    }
}

void bench_main(void) {
    JsonlWriter *w = &g_jw;
    u16 sr_os = get_sr();

    install_vbr();
    if (&install_fline_shim) install_fline_shim();
    use_recovery_vbr();

    g_jw_ctx.refnum      = g_handoff_refnum;
    g_jw_ctx.drive       = g_handoff_drive;
    g_jw_ctx.base_offset = g_results_offset;
    g_jw_ctx.max_bytes   = g_results_max_bytes;
    jw_init(w, &g_jw_ctx);
    progress_begin(w);
    g_first = progress_first_step();

    display_wipe(480);
    paint_string(4, 4, "LC 475 HARDWARE PROBES", 40);
    g_dtt0_os = MOVEC_RD(0x0006);

    if (go(w, STEP_ID)) {
        status("id", 0);
        row_id(w, sr_os);
    }
    rows_reg(w);
    {
        u32 grp;
        for (grp = 0; grp < 8; grp++)
            if (go(w, STEP_IOWALK + grp)) row_iowalk(w, grp);
    }
    if (go(w, STEP_VRAM)) row_vram(w);
    if (go(w, STEP_TICK)) rows_tick(w);
    rows_map(w);

    mask_ints();
    wr_dtt0(g_dtt0_os);
    paint_string(4, 4, "HW BENCH DONE - writing results...      ", 45);
    jw_flush(w);
    {
        char buf[9];
        hex8(buf, (u32)(u16)w->last_err);
        paint_string(40, 4, "ioResult=", 9);
        paint_string(40, 13, buf + 4, 4);
    }
    paint_string(52, 4, "Power off and extract /Results.jsonl", 40);
}
