# Random memory-operand programs for cpu040, with the memory image they must
# leave behind.  The program is checked by its result, not by its timing:
#
#   python3 gen.py <seed> <wt|cb|mm> <ops> [m16] [irq] [rmw] [fill] -> prog.hex, exp.hex
#
# wt: translation off, write-through.  cb: DTT0 makes $00xxxxxx copyback.
# mm: the MMU on with 4 KB pages (an identity map; the test region's pages
# alternate copyback and write-through), as the Mac OS runs the 68040.
#
# Operands sit on and around cache line boundaries, in lines that share a
# cache set (so lines are evicted and dirty ones pushed), in a second region
# the data cache may not hold (DTT1: noncachable), and are read back soon
# after they are written.  Sizes are byte, word and long at any address.
# Branches on memory data that no predictor can learn discard uops in flight.
# Multiplies, divides, shifts, SWAP, EXT and calls and returns through the
# stack are mixed in: the instructions the core paces to the MC68040's
# documented clocks.
# m16: MOVE16 (A4)+,(A5)+ line copies are mixed in, one to three in a row,
# their source and destination lines from the same hot lines (so a source
# was often just written, or is the line the last copy wrote), the
# destination noncachable at times.  irq: the program runs at interrupt
# mask 0 and has a level 2 handler (the bench raises it at random, +IRQ=n)
# that saves A4/A5 on the stack, copies one line to another with MOVE16 (both
# lines in the stack's cache set, the copy the same however often it runs)
# and returns with RTE; the bench then leaves the stack's last 256 bytes
# out of the comparison.  Without either the programs are as before.
# The model below is the 68040's: big-endian bytes, nothing else.
import random, sys

seed = int(sys.argv[1]); mode = sys.argv[2]; nops = int(sys.argv[3])
m16 = "m16" in sys.argv[4:]
irq = "irq" in sys.argv[4:]
rmw = "rmw" in sys.argv[4:]
fill = "fill" in sys.argv[4:]
rnd = random.Random(seed * 4 + ["wt", "cb", "mm"].index(mode))
MEMLONGS = 1 << 17
MARK = 0x50000000
mem = bytearray(MEMLONGS * 4)          # the program image, then left alone
mod = None                             # the model's memory
pc = [0x1000]

def put16(a, w): mem[a] = (w >> 8) & 255; mem[a + 1] = w & 255
def put32(a, l): put16(a, l >> 16); put16(a + 2, l & 0xFFFF)
def emit(*ws):
    for w in ws:
        put16(pc[0], w & 0xFFFF); pc[0] += 2

BASE = [0x00024000, 0x00025003, 0x01034000]      # A0, A1 (cached), A2 (noncachable)
D = [0] * 6
SZ = {1: 1, 2: 3, 4: 2}                # MOVE's size field
SZQ = {1: 0, 2: 1, 4: 2}               # ADDQ / TST / ADD's

# hot addresses: around line boundaries of lines that collide in the cache
# (sets repeat every 1 KB in the 68040, every 2 KB in this core's larger
# cache), and a few at random
def hot(lo):
    out = []
    for k in range(12):
        if k < 8:
            line = lo + 0x800 * rnd.randrange(8) + 16 * rnd.randrange(4)
        else:
            # the last line of a 2 KB block (the tag changes with the next
            # line) or of a page (so does the translation)
            line = (lo & ~0x7FF) + 0x800 * rnd.randrange(1, 8) - 32
        for _ in range(4):
            out.append(line + 16 + rnd.randrange(-4, 4))
    for _ in range(8):
        out.append(lo + rnd.randrange(0x3F00))
    return out
HOT = [hot(0x20100), hot(0x30100)]     # cached, noncachable (physical)

def pick():
    """an operand: (address register, d16, physical address)"""
    if rnd.random() < 0.2:
        phys = rnd.choice(HOT[1]); a = 2
        return a, phys - (BASE[2] & 0x7FFFF), phys
    phys = rnd.choice(HOT[0]); a = rnd.randrange(2)
    return a, phys - BASE[a], phys

def rd(p, n): return int.from_bytes(mod[p:p + n], "big")
def wr(p, n, v): mod[p:p + n] = (v & ((1 << (8 * n)) - 1)).to_bytes(n, "big")
def setreg(r, n, v):
    m = (1 << (8 * n)) - 1
    D[r] = (D[r] & ~m & 0xFFFFFFFF) | (v & m)

def s32(v): return v - (1 << 32) if v & 0x80000000 else v
def s16(v): return v - (1 << 16) if v & 0x8000 else v

def arith():
    """a register operation the core paces, or a call / return"""
    k = rnd.randrange(12); r = rnd.randrange(6); s = rnd.randrange(6)
    if k == 0:                                      # MULU.W Ds,Dr
        emit(0xC0C0 | (r << 9) | s)
        D[r] = ((D[r] & 0xFFFF) * (D[s] & 0xFFFF)) & 0xFFFFFFFF
    elif k == 1:                                    # MULS.W Ds,Dr
        emit(0xC1C0 | (r << 9) | s)
        D[r] = (s16(D[r] & 0xFFFF) * s16(D[s] & 0xFFFF)) & 0xFFFFFFFF
    elif k == 2:                                    # MULU.L / MULS.L Ds,Dr (32-bit product)
        sg = rnd.randrange(2)
        emit(0x4C00 | s, (r << 12) | (sg << 11))
        D[r] = (D[r] * D[s]) & 0xFFFFFFFF
    elif k == 3 and (D[s] & 0xFFFF):                # DIVU.W Ds,Dr
        emit(0x80C0 | (r << 9) | s)
        d = D[s] & 0xFFFF; q = D[r] // d
        if q <= 0xFFFF: D[r] = ((D[r] % d) << 16) | q
    elif k == 4 and (D[s] & 0xFFFF):                # DIVS.W Ds,Dr
        emit(0x81C0 | (r << 9) | s)
        d = s16(D[s] & 0xFFFF); a = s32(D[r])
        q = abs(a) // abs(d); q = -q if (a < 0) != (d < 0) else q
        rem = a - q * d
        if -32768 <= q <= 32767: D[r] = ((rem & 0xFFFF) << 16) | (q & 0xFFFF)
    elif k == 5 and D[s]:                           # DIVU.L / DIVS.L Ds,Dr (32 / 32)
        sg = rnd.randrange(2)
        if sg:
            d = s32(D[s]); a = s32(D[r])
            q = abs(a) // abs(d); q = -q if (a < 0) != (d < 0) else q
            if not (-(1 << 31) <= q < (1 << 31)): return arith()
        else:
            q = D[r] // D[s]
        emit(0x4C40 | s, (r << 12) | (sg << 11) | r)
        D[r] = q & 0xFFFFFFFF
    elif k == 6:                                    # ASd / LSd #n,Dr (long)
        n = rnd.randrange(1, 9); left = rnd.randrange(2); ls = rnd.randrange(2)
        emit(0xE080 | ((n & 7) << 9) | (left << 8) | (ls << 3) | r)
        if left:  D[r] = (D[r] << n) & 0xFFFFFFFF
        elif ls:  D[r] = D[r] >> n
        else:     D[r] = (s32(D[r]) >> n) & 0xFFFFFFFF
    elif k == 7:                                    # LSd Ds,Dr (count modulo 64)
        left = rnd.randrange(2)
        emit(0xE0A8 | (s << 9) | (left << 8) | r)
        n = D[s] & 63
        D[r] = ((D[r] << n) & 0xFFFFFFFF) if left else (D[r] >> n)
    elif k == 8:                                    # SWAP Dr / EXT.W Dr
        if rnd.randrange(2):
            emit(0x4840 | r); D[r] = ((D[r] << 16) | (D[r] >> 16)) & 0xFFFFFFFF
        else:
            emit(0x4880 | r); setreg(r, 2, (D[r] & 0xFF) - (0x100 if D[r] & 0x80 else 0))
    elif k == 9:                                    # BSR.W to the next instruction, the frame dropped
        emit(0x6100, 0x0002)
        wr(SP - 4, 4, pc[0]); emit(0x588F)          # ADDQ.L #4,A7
    elif k == 10:                                   # PEA next(PC) / RTS
        emit(0x487A, 0x0004, 0x4E75)
        wr(SP - 4, 4, pc[0])
    elif k == 11:                                   # LEA next(PC),A3 / JSR (A3), the frame dropped
        emit(0x47FA, 0x0004, 0x4E93)
        wr(SP - 4, 4, pc[0]); emit(0x588F)
    else:
        return arith()

def move16():
    """MOVEA.L #src,A4 / MOVEA.L #dst,A5 / MOVE16 (A4)+,(A5)+ x1-3"""
    # (a line in the stack's cache set at times: the stack's lines are
    # dirty, PEA / RTS and BSR use them)
    stk = lambda: 0x20000 + 0x800 * rnd.randrange(16) + ((SP - 16) & 0x7F0)
    src = stk() if rnd.random() < 0.2 else rnd.choice(HOT[0]) & ~15
    if rnd.random() < 0.2:
        # noncachable (DTT1), or through the frame buffer window (PA_NS,
        # $F9000000-$F91FFFFF: the early MOVE16 store's other case).  The
        # bench aliases that window onto its RAM, so its lines are kept
        # apart ($38000-$3FFFF), read by nothing else: the processor cannot
        # know of the alias, and need not order the window against an
        # access to the same RAM by another address
        if rnd.random() < 0.5:
            dst = 0x01000000 | (rnd.choice(HOT[1]) & ~15)
        else:
            dst = 0xF9000000 | (0x38000 + 16 * rnd.randrange(0x7F0))
        dva = dst; dst &= 0x7FFFF
    else:
        dst = stk() if rnd.random() < 0.2 else rnd.choice(HOT[0]) & ~15; dva = dst
    emit(0x287C, src >> 16, src & 0xFFFF, 0x2A7C, dva >> 16, dva & 0xFFFF)
    for _ in range(rnd.randrange(1, 4)):
        emit(0xF624, 0xD000)
        mod[dst:dst + 16] = mod[src:src + 16]
        src += 16; dst += 16

SP = 0x7F800
def op():
    """emit one operation, apply it to the model; returns its words (already emitted)"""
    if m16 and rnd.random() < 0.12: return move16()
    if fill and rnd.random() < 0.5:
        # Load a colliding line, store within it, consume the updated long.
        line = 0x21100 + 0x800 * rnd.randrange(8)
        p = line + rnd.choice((4, 8, 12))
        n = rnd.choice((1, 2, 4))
        q = p + rnd.randrange(5 - n)
        emit(0x2028, line - BASE[0])               # MOVE.L (d16,A0),D0
        setreg(0, 4, rd(line, 4))
        emit((SZ[n] << 12) | 0x141, q - BASE[0])  # MOVE.s D1,(d16,A0)
        wr(q, n, D[1])
        emit(0xD4A8, p - BASE[0])                  # ADD.L (d16,A0),D2
        setreg(2, 4, D[2] + rd(p, 4))
        return
    if rmw and rnd.random() < 0.5:
        # Eight colliding lines. Consume the result before eviction, then
        # check every dirty byte again after CPUSHA.
        p = 0x21100 + 0x800 * rnd.randrange(8) + 4 * rnd.randrange(4)
        d = p - BASE[0]
        r = rnd.randrange(6)
        if rnd.randrange(2):
            emit(0x52A8, d)                         # ADDQ.L #1,(d16,A0)
            wr(p, 4, rd(p, 4) + 1)
        else:
            emit(0x91A8 | (r << 9), d)             # SUB.L Dr,(d16,A0)
            wr(p, 4, rd(p, 4) - D[r])
        emit(0xD0A8 | (r << 9), d)                 # ADD.L (d16,A0),Dr
        setreg(r, 4, D[r] + rd(p, 4))
        return
    if rnd.random() < 0.15: return arith()
    k = rnd.random(); n = rnd.choice([1, 2, 4, 4]); r = rnd.randrange(6)
    if k < 0.30:                                    # MOVE.s Dr,(d16,Aa)
        a, d, p = pick()
        emit((SZ[n] << 12) | (a << 9) | (5 << 6) | r, d)
        wr(p, n, D[r])
    elif k < 0.60:                                  # MOVE.s (d16,Aa),Dr
        a, d, p = pick()
        emit((SZ[n] << 12) | (r << 9) | (5 << 3) | a, d)
        setreg(r, n, rd(p, n))
    elif k < 0.72:                                  # MOVE.s (d16,Aa),(d16,Ab)
        a, d, p = pick(); b, e, q = pick()
        emit((SZ[n] << 12) | (b << 9) | (5 << 6) | (5 << 3) | a, d, e)
        wr(q, n, rd(p, n))
    elif k < 0.82:                                  # ADD.s Dr,(d16,Aa)
        a, d, p = pick()
        emit(0xD100 | (r << 9) | (SZQ[n] << 6) | (5 << 3) | a, d)
        wr(p, n, rd(p, n) + D[r])
    elif k < 0.90:                                  # ADDQ.s #q,(d16,Aa)
        a, d, p = pick(); q = rnd.randrange(1, 9)
        emit(0x5000 | ((q & 7) << 9) | (SZQ[n] << 6) | (5 << 3) | a, d)
        wr(p, n, rd(p, n) + q)
    else:                                           # ADD.L Ds,Dr
        s = rnd.randrange(6)
        emit(0xD080 | (r << 9) | s)
        D[r] = (D[r] + D[s]) & 0xFFFFFFFF

# vectors, then the program
put32(0, 0x0007F800); put32(4, 0x00001000)   # SSP (its own page), PC
if mode == "cb":
    emit(0x203C, 0x0000, 0xC020, 0x4E7B, 0x0006)    # DTT0: $00xxxxxx copyback
if mode == "mm":
    # root $60000 (index A31-25), pointer tables $60200 / $60400 (A24-18),
    # page tables $60600, $60700 (RAM, 2 x 256 KB) and $60800 (the marker's
    # page).  U and M are set already: the table search writes nothing back.
    ROOT, PA, PB, P0, P1, PM = 0x60000, 0x60200, 0x60400, 0x60600, 0x60700, 0x60800
    put32(ROOT + 4 * 0, PA | 0xA); put32(ROOT + 4 * (MARK >> 25), PB | 0xA)
    put32(PA + 0, P0 | 0xA); put32(PA + 4, P1 | 0xA)
    put32(PB + 4 * ((MARK >> 18) & 127), PM | 0xA)
    put32(PM + 4 * ((MARK >> 12) & 63), MARK | (3 << 5) | 0x19)
    for pg in range(128):
        cm = 0
        if 0x20 <= pg < 0x28: cm = 1 if (pg & 1) else 0     # the cached region: copyback / write-through
        put32((P0 if pg < 64 else P1) + 4 * (pg & 63), (pg << 12) | (cm << 5) | 0x19)
    emit(0x203C, ROOT >> 16, ROOT & 0xFFFF, 0x4E7B, 0x0806, 0x4E7B, 0x0807)   # URP, SRP
    emit(0x203C, 0x0000, 0x8000, 0x4E7B, 0x0003)                             # TC: enable, 4 KB
# DTT1: $01xxxxxx noncachable (and $09, $11, ... $F9: the frame buffer window)
emit(0x203C, 0x01F8, 0xC060, 0x4E7B, 0x0007)
IRQ_SRC, IRQ_DST = 0x28FF0, 0x297F0                 # the handler's lines (set of SP - 16)
if irq:
    put32(0x68, 0x800)                              # level 2 autovector
    h = [0x2F0C, 0x2F0D,                            # MOVE.L A4,-(A7) / MOVE.L A5,-(A7)
         0x287C, IRQ_SRC >> 16, IRQ_SRC & 0xFFFF,   # MOVEA.L #src,A4
         0x2A7C, IRQ_DST >> 16, IRQ_DST & 0xFFFF,   # MOVEA.L #dst,A5
         0xF624, 0xD000,                            # MOVE16 (A4)+,(A5)+
         0x2A5F, 0x285F, 0x4E73]                    # MOVEA.L (A7)+,A5 / (A7)+,A4 / RTE
    for j, w in enumerate(h): put16(0x800 + 2 * j, w)
emit(0x203C, 0x8000, 0x8000, 0x4E7B, 0x0002)        # CACR: both caches on
for i, b in enumerate(BASE): emit(0x41F9 | (i << 9), b >> 16, b & 0xFFFF)
for r in range(6):
    D[r] = rnd.getrandbits(32)
    emit(0x203C | (r << 9), D[r] >> 16, D[r] & 0xFFFF)
# the regions start with random contents (part of the image)
for lo in (0x20000, 0x30000):
    for a in range(lo, lo + 0x8000): mem[a] = rnd.getrandbits(8)
if irq:
    for j in range(16): mem[IRQ_SRC + j] = mem[IRQ_DST + j] = rnd.getrandbits(8)
    emit(0x46FC, 0x2000)                            # MOVE #$2000,SR: interrupts on
mod = bytearray(mem)

i = 0
while i < nops:
    if rnd.random() < 0.12:
        # TST.s (d16,Aa) / Bcc.S over the next operation
        a, d, p = pick(); n = rnd.choice([1, 2, 4])
        emit(0x4A00 | (SZQ[n] << 6) | (5 << 3) | a, d)
        z = rd(p, n) == 0
        if rnd.random() < 0.5:
            # make the outcome vary: the operand was written by earlier ops
            pass
        bne = rnd.random() < 0.5
        at = pc[0]; emit(0x6600 if bne else 0x6700)
        taken = (not z) if bne else z
        save_mod, save_D, save_state = bytes(mod), list(D), rnd.getstate()
        op()
        put16(at, (0x6600 if bne else 0x6700) | (pc[0] - at - 2))
        if taken:                                   # the skipped operation did not happen
            mod[:] = save_mod; D[:] = save_D
        i += 2
    else:
        op(); i += 1

for r in range(6):                                  # the registers, to memory
    emit(0x23C0 | r, 0x0007, 0xF000 + 4 * r)
    wr(0x7F000 + 4 * r, 4, D[r])
emit(0xF478)                                        # CPUSHA DC: dirty lines to memory
emit(0x7E7E, 0x23C7, MARK >> 16, MARK & 0xFFFF)     # done
emit(0x4E72, 0x2700)
# the model's image is the program's image (code included) plus the data
mod[0:0x20000] = mem[0:0x20000]
for name, img in (("prog.hex", mem), ("exp.hex", mod)):
    with open(name, "w", newline="\n") as f:
        for a in range(0, len(img), 4):
            f.write("%08x\n" % int.from_bytes(img[a:a + 4], "big"))
print("seed %d %s: %d ops, ends at %x" % (seed, mode, nops, pc[0]))
