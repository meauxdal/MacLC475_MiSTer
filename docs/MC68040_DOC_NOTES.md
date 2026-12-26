# Notes from the Motorola 68040 documents

What the Motorola manuals say that bears on the core's speed work, checked against kit 2 (2026-12-15). Page numbers are PDF pages of `snap/refs/MC68040UM.pdf` (M68040 User's Manual, 1993 revision; the copy in RetroDocs is one page later).

## Sources

All in `C:/Workspace/Git/RetroDocs/apple/Motorola/` unless noted.

- `snap/refs/MC68040UM.pdf`: the M68040 User's Manual (1993 rev, Freescale reprint). The reference. `MC68LC040.PDF` in RetroDocs is the same manual re-wrapped by alldatasheet; `M68040UM.pdf` is a 450-page scan with almost no text layer.
- `MC68040_Users_Manual_1989.pdf`, `MC68040_Users_Manual_1993.pdf`: older scans with a text layer, for checking what changed between revisions.
- `MC68LC040APPA.pdf`: UM Appendix A, rev 2.2 (1999), LC040 specifics and 40 MHz timing. Also in `snap/refs`.
- `MC68LC040_Preliminary_Technical_Summary_Aug1991.pdf`: the LC040 short datasheet (MC68LC040/D).
- `MC68040_Designers_Handbook_1990.pdf`: early; its instruction timing (Sec. 2) is incomplete ("TBD" for MOVE16 and others). Sec. 9 has bus interface and DRAM controller examples.
- `MC68EC040_Users_Manual_1991.pdf`, `M68000PM.pdf` (programmer's reference, no timing).
- `NetBSD Problem Report #13078`: quotes LC040 erratum E4 (below).
- `../developer_notes/macintosh_lc475_quadra605.pdf`: Apple's developer note. Says only that RAM must be 80 ns or faster and that the system enabler's QuickDraw uses MOVE16 for vertical scrolling and solid fills; nothing on memory controller timing.

## Instruction timing (UM Sec. 10, p. 292-329)

- Every figure assumes cache hits and zero-wait memory, in BCLK clocks. A data cache miss adds the bus access (the first beat for a line read) to the execution time (10.1 note 2, p. 295). So Sec. 10 alone can't give a noncachable or VRAM figure; that comes from Sec. 7's bus timing plus the system's wait states.
- Execute times are "lead + base" (e.g. 2L+1): the instruction can stall that many clocks entering the execute stage without losing time (p. 294-295).
- MOVE16 (p. 302): (Ax)+,(Ay)+ is 6 to calculate, 1L+7 to execute; the absolute forms are 4-5 and 7-8. Note d: each MOVE16 that directly follows another adds 8 clocks to both. Note c: it interlocks the calculate and execute stages.
- CINV (p. 299): 9 + idle (CINVL, CINVA), 266 + idle (CINVP). CPUSHL 6 best, 6 + line + idle worst; CPUSHA 267 best, 11 + 256 × line + idle worst.

## Bus timing (UM Sec. 7)

- Zero-wait timing: a single read or write takes 2 clocks (TS in C1, TA sampled at the end of C2); a burst line takes 5 (2-1-1-1). A burst-inhibited line (TBI) takes 8, as four separate longword cycles (p. 158). TIP stays asserted when the next cycle follows at once.
- Byte/word/long reads (not lines) are used for: the cache off, noncachable pages, locked RMW and MOVES, non-allocating reads (table searches, vector fetches, RTE stack), and a line whose first beat came back with TBI (7.4.1).
- MOVE16 does line reads and line writes; CIOUT is asserted on its read when the page is noncachable (7.4.2, 7.4.4).

## MOVE16 and the data cache (UM 4.3.3)

- MOVE16 never allocates a line, on a read miss or a write miss. A read hit (valid or dirty) is read from the cache, with no bus cycle; a write hit invalidates the line and goes to the bus anyway.
- The core does this: the DMU's "MOVE16 source hit" branch (`ap68040_dmu.sv` ~2131) reads the line from the cache.

## What this means for kit 2's MOVE16 rows

- The rows run 16 back-to-back MOVE16 (A0)+,(A1)+ per turn from $20000 (setup LEA). Earlier kit rows read $20000 heavily (the cached read row, the miss rows' 256-line walk), and MOVE16 reads never evict, so on silicon the 16 source lines are almost certainly cache hits: each MOVE16 costs one burst line write and no line read.
- That fits the numbers. Silicon per MOVE16: RAM→VRAM 9.39 (wt) / 10.1 (cb), RAM→RAM 11.18 (wt) / 12.0 (cb). A line read plus a line write needs at least 10 bus clocks even at zero wait, so the 9.39 row can't include a bus read.
- Silicon beats the manual: by Sec. 10, back-to-back MOVE16 is 1L+7 plus 8, about 16 clocks even with all hits. Our core (15.0 / 15.1 per MOVE16 in A80) sits on the manual's figure, not on silicon's. Don't take Sec. 10's MOVE16 numbers as the target; the kit rows are.
- So the core loses about 4-6 clocks per MOVE16 on the CPU side, not in the read. Silicon overlaps the next MOVE16's cache read and setup with the previous line write; the core's line write, from the early store (`m16_pre`) or E_IDLE, doesn't. Next check: trace one back-to-back MOVE16 pair in `profile-vsdram` (source cached first) and count clocks from one line write's last TA to the next one's TS.

## LC040 errata

- E4 (quoted in the NetBSD PR): if a write is pending when an F-line unimplemented-instruction exception is taken, the pending write data may be lost; workaround is a NOP before the F-line instruction. That's a silicon bug the core needn't copy, but it explains why FPU-emulating software on a real LC040 can corrupt data.
- Still wanted: Motorola's full mask-set errata sheets for the MC68LC040.
