| hw_probe.s -- single-access probes for hw_bench_main.c (LC 475 addition).
|
| Each probe is a leaf the bench calls through invoke_test_with_recovery():
| it reads or writes ONE location at g_pa, so a bus error comes back as
| vector 2 with the access-error frame in g_exc_frame instead of a crash.
| Reads store the value in g_pv; writes store g_pv. The NOP after a write
| waits for the write to complete, so its bus error (if any) arrives
| inside the probe and not after the bench has moved on.
|
| gestalt_call / read_xpram wrap two ROM traps the bench calls in the
| OS's own state (OS VBR, OS translation, interrupts as the OS had them).

    .text
    .global g_pa
    .global g_pv
    .global probe_rl
    .global probe_rw
    .global probe_rb
    .global probe_wl
    .global gestalt_call
    .global read_xpram

probe_rl:
    move.l  g_pa, %a0
    move.l  (%a0), %d0
    move.l  %d0, g_pv
    rts

probe_rw:
    move.l  g_pa, %a0
    moveq   #0, %d0
    move.w  (%a0), %d0
    move.l  %d0, g_pv
    rts

probe_rb:
    move.l  g_pa, %a0
    moveq   #0, %d0
    move.b  (%a0), %d0
    move.l  %d0, g_pv
    rts

probe_wl:
    move.l  g_pa, %a0
    move.l  g_pv, (%a0)
    nop
    rts

| u32 gestalt_call(u32 selector, u32 *response)
| _Gestalt ($A1AD): D0 = selector in, D0 = OSErr and A0 = response out.
gestalt_call:
    movem.l %d2/%a2, -(%sp)
    move.l  12(%sp), %d0
    .short  0xA1AD
    move.l  16(%sp), %a1
    move.l  %a0, (%a1)
    ext.l   %d0
    movem.l (%sp)+, %d2/%a2
    rts

| u32 read_xpram(u8 *buf, u32 count_start)
| _ReadXPRam ($A051): A0 = buffer, D0 = count << 16 | first byte.
read_xpram:
    movem.l %d2/%a2, -(%sp)
    move.l  12(%sp), %a0
    move.l  16(%sp), %d0
    .short  0xA051
    ext.l   %d0
    movem.l (%sp)+, %d2/%a2
    rts

    .bss
    .align 4
g_pa:   .space 4
g_pv:   .space 4
