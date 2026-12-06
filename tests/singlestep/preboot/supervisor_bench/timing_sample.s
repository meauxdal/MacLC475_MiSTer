| timing_sample.s -- the timing bench's marker routine (LC 475 addition).
|
| The generated test fragments (tests/timing/gen.py, HW=1) mark each
| timed interval with MOVE.W #i,D7 / JSR (A5), A5 = timing_sample. It
| reads VIA1 timer 2, which free-runs at the E clock (783.36 kHz),
| counting down and wrapping at 16 bits, and stores the 16-bit sample in
| log slot D7 (g_tlog + 2 * D7). The bench subtracts samples modulo 2^16.
|
| The high byte is read before and after the low byte; if it changed, the
| low byte wrapped in between and the read is repeated. Preserves every
| register (D7 included); the CCR is not preserved, as the simulator's
| marker (a MOVEQ) does not preserve it either.

    .text
    .global timing_sample
    .global g_t2ch
    .global g_tlog

timing_sample:
    movem.l %d0-%d1/%a0, -(%sp)
    move.l  g_t2ch, %a0             | VIA1 + $1200 (T2C-H; T2C-L at -$200)
1:  move.b  (%a0), %d1              | high
    move.b  -0x200(%a0), %d0        | low
    cmp.b   (%a0), %d1              | high again
    bne.s   1b
    lsl.w   #8, %d1
    move.b  %d0, %d1
    move.l  g_tlog, %a0
    move.w  %d1, (%a0,%d7.w*2)
    movem.l (%sp)+, %d0-%d1/%a0
    rts

    .data
    .align 4
g_t2ch: .long 0
g_tlog: .long 0
