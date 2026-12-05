#!/usr/bin/env python3
"""flp.py - the reference side of tb_lc475_floppy.v.

  mkimg gcr|mfm DIR      the test image (img.hex for the bench, img.bin),
                         the sector write (wops.hex) and the image expected
                         on the SD card after it (exp.bin)
  track gcr|mfm DIR FILE CYL SIDE [NEW]
                         decode a track the bench read through the SWIM2's
                         FIFO; every sector must match the image (NEW: the
                         written sector must hold the new data)
  sd DIR                 the bench's SD card after the eject == exp.bin

The image: block n's bytes 0-1 are n, the rest a function of n and the
offset - so a sector in the wrong place cannot pass.  The GCR field coding
is the inverse of the reference decoder in the SE/30 encoder bench (the
800K ERS's steps); the MFM fields are the IBM layout with the CCITT CRC.
"""
import sys, os

GCR = [0x96,0x97,0x9A,0x9B,0x9D,0x9E,0x9F,0xA6,0xA7,0xAB,0xAC,0xAD,0xAE,0xAF,0xB2,0xB3,
       0xB4,0xB5,0xB6,0xB7,0xB9,0xBA,0xBB,0xBC,0xBD,0xBE,0xBF,0xCB,0xCD,0xCE,0xCF,0xD3,
       0xD6,0xD7,0xD9,0xDA,0xDB,0xDC,0xDD,0xDE,0xDF,0xE5,0xE6,0xE7,0xE9,0xEA,0xEB,0xEC,
       0xED,0xEE,0xEF,0xF2,0xF3,0xF4,0xF5,0xF6,0xF7,0xF9,0xFA,0xFB,0xFC,0xFD,0xFE,0xFF]
INV = {v: i for i, v in enumerate(GCR)}

# the written sector (the bench's +W* plusargs come from here)
W = {'gcr': (20, 1, 3), 'mfm': (2, 1, 5)}

def spt(c): return 12 - c // 16
def gcr_block(c, s, n):
    return sum(2 * spt(k) for k in range(c)) + s * spt(c) + n
def mfm_block(c, h, r): return (c * 2 + h) * 18 + (r - 1)

def block(n):
    b = bytearray((n * 7 + i * 13 + (n >> 3)) & 255 for i in range(512))
    b[0], b[1] = n >> 8, n & 255
    return b
def newdata():
    b = bytearray((i * 29 + 0x5A) & 255 for i in range(512))
    b[0], b[1] = 0xC0, 0xDE
    return b

def crc16(data, crc=0xFFFF):
    for x in data:
        crc ^= x << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc

def gcr_data_field(sec, payload524):
    """D5 AA AD, the sector, 699 codes, 4 checksum codes, DE AA."""
    out = [0xD5, 0xAA, 0xAD, GCR[sec]]
    ca = cb = cc = 0
    p = payload524
    i = 0
    for g in range(175):
        cc = ((cc << 1) | (cc >> 7)) & 255
        carry = cc & 1
        A = p[i]; s = ca + A + carry; ca = s & 255; c1 = s >> 8
        ea = A ^ cc
        B = p[i + 1]; s = cb + B + c1; cb = s & 255; c2 = s >> 8
        eb = B ^ ca
        i += 2
        if g < 174:
            C = p[i]; s = cc + C + c2; cc = s & 255
            ec = C ^ cb
            i += 1
            out += [GCR[((ea >> 6) << 4) | ((eb >> 6) << 2) | (ec >> 6)], GCR[ea & 63], GCR[eb & 63], GCR[ec & 63]]
        else:
            out += [GCR[((ea >> 6) << 4) | ((eb >> 6) << 2)], GCR[ea & 63], GCR[eb & 63]]
    out += [GCR[((ca >> 6) << 4) | ((cb >> 6) << 2) | (cc >> 6)], GCR[ca & 63], GCR[cb & 63], GCR[cc & 63]]
    return out + [0xDE, 0xAA]

def gcr_decode_data(bb, k):
    """bb[k] is the first code after the sector number: (524 bytes, ok)."""
    ca = cb = cc = 0
    out = []
    for g in range(175):
        try:
            n1, ap, bp = INV[bb[k]], INV[bb[k + 1]], INV[bb[k + 2]]
            cp = INV[bb[k + 3]] if g < 174 else 0
        except (KeyError, IndexError):
            return None, False
        carry = cc >> 7; cc = ((cc << 1) | carry) & 255
        A = (((n1 >> 4) & 3) << 6 | ap) ^ cc; s = ca + A + carry; ca = s & 255; c1 = s >> 8
        B = (((n1 >> 2) & 3) << 6 | bp) ^ ca; s = cb + B + c1; cb = s & 255; c2 = s >> 8
        out += [A, B]
        if g < 174:
            C = ((n1 & 3) << 6 | cp) ^ cb; s = cc + C + c2; cc = s & 255
            out.append(C); k += 4
        else:
            k += 3
    try:
        n1, ap, bp, cp = (INV[bb[k + j]] for j in range(4))
    except (KeyError, IndexError):
        return out, False
    ok = ((n1 >> 4) & 3) << 6 | ap == ca and ((n1 >> 2) & 3) << 6 | bp == cb and (n1 & 3) << 6 | cp == cc
    ok = ok and bb[k + 4:k + 6] == [0xDE, 0xAA]
    return out, ok

def bits_to_bytes(bits):
    while len(bits) % 8: bits.append(1)
    return [int(''.join(map(str, bits[i:i + 8])), 2) for i in range(0, len(bits), 8)]

def mkimg(kind, d):
    os.makedirs(d, exist_ok=True)
    nblk = 1600 if kind == 'gcr' else 2880
    img = bytearray()
    for n in range(nblk): img += block(n)
    c, s, r = W[kind]
    nb = gcr_block(c, s, r) if kind == 'gcr' else mfm_block(c, s, r)
    exp = bytearray(img); exp[nb * 512:(nb + 1) * 512] = newdata()
    open(os.path.join(d, 'img.bin'), 'wb').write(img)
    open(os.path.join(d, 'exp.bin'), 'wb').write(exp)
    with open(os.path.join(d, 'img.hex'), 'w') as f:
        f.write('\n'.join('%02x' % x for x in img) + '\n')
    ops = []                                   # (register, byte)
    if kind == 'gcr':
        # the ROM's write: self-sync groups (10 bits, 1111111100) packed
        # into bytes, the data field, a slip byte or two
        bits = [1, 1, 1, 1, 1, 1, 1, 1, 0, 0] * 8
        for x in gcr_data_field(r, bytes(12) + newdata()):
            bits += [(x >> (7 - i)) & 1 for i in range(8)]
        ops = [(0, x) for x in bits_to_bytes(bits) + [0xFF] * 4]
        target = GCR[r]
    else:
        dat = newdata()
        crc = crc16([0xA1, 0xA1, 0xA1, 0xFB] + list(dat))
        ops = [(0, 0x4E)] * 22 + [(0, 0x00)] * 12 + [(1, 0xA1)] * 3 + [(0, 0xFB)]
        ops += [(0, x) for x in dat] + [(2, 0x00)] + [(0, 0x4E)] * 4
        assert crc  # the SWIM2 makes it; checked by the track decode
        target = r
    with open(os.path.join(d, 'wops.hex'), 'w') as f:
        f.write('%04x\n' % len(ops))
        f.write(''.join('%x%02x\n' % o for o in ops))
    with open(os.path.join(d, 'wtarget.txt'), 'w') as f:
        f.write('+WCYL=%d +WSIDE=%d +WSEC=%d +WCODE=%d\n' % (c, s, r, target))

def track(kind, d, fn, cyl, side, new):
    img = open(os.path.join(d, 'img.bin'), 'rb').read()
    lines = [l.split() for l in open(os.path.join(d, fn)) if l.strip()]
    bb = [int(l[0], 16) for l in lines]
    mk = [int(l[1]) if len(l) > 1 else 0 for l in lines]
    wc, ws, wr = W[kind]
    good, bad, seen = 0, [], set()
    if kind == 'gcr':
        n = spt(cyl)
        p = 0
        while p + 10 < len(bb):
            if bb[p:p + 3] != [0xD5, 0xAA, 0x96]: p += 1; continue
            try: t, sc, sd, f, ck = (INV[bb[p + 3 + j]] for j in range(5))
            except KeyError: bad.append('hdr@%d' % p); p += 3; continue
            if ck != t ^ sc ^ sd ^ f or t != cyl & 63 or sd != (side << 5 | cyl >> 6) or bb[p + 8:p + 10] != [0xDE, 0xAA]:
                bad.append('hdr@%d' % p); p += 3; continue
            q = p + 10
            while q < p + 40 and bb[q:q + 3] != [0xD5, 0xAA, 0xAD]: q += 1
            if q + 710 > len(bb): break              # the revolution ran out
            if q >= p + 40 or INV.get(bb[q + 3]) != sc:
                bad.append('nodata s%d' % sc); p += 10; continue
            out, ok = gcr_decode_data(bb, q + 4)
            nb = gcr_block(cyl, side, sc)
            want = newdata() if (new and (cyl, side, sc) == (wc, ws, wr)) else img[nb * 512:(nb + 1) * 512]
            if ok and out[:12] == [0] * 12 and bytes(out[12:]) == want:
                good += 1; seen.add(sc)
            else:
                bad.append('s%d %s' % (sc, 'cksum' if not ok else 'data'))
            p = q + 700
    else:
        n = 18
        p = 0
        while p + 10 < len(bb):
            if not (bb[p:p + 4] == [0xA1, 0xA1, 0xA1, 0xFE]): p += 1; continue
            c, h, r, sz = bb[p + 4:p + 8]
            if crc16(bb[p:p + 10]) != 0 or c != cyl or h != side or sz != 2:
                bad.append('id@%d' % p); p += 4; continue
            q = p + 10
            while q < p + 80 and bb[q:q + 4] != [0xA1, 0xA1, 0xA1, 0xFB]: q += 1
            if q + 518 > len(bb): break
            if q >= p + 80: bad.append('nodam r%d' % r); p += 10; continue
            ok = crc16(bb[q:q + 518]) == 0
            nb = mfm_block(cyl, side, r)
            want = newdata() if (new and (cyl, side, r) == (wc, ws, wr)) else img[nb * 512:(nb + 1) * 512]
            if ok and bytes(bb[q + 4:q + 516]) == want and mk[p] and mk[q]:
                good += 1; seen.add(r)
            else:
                bad.append('r%d %s' % (r, 'crc' if not ok else 'data' if bytes(bb[q + 4:q + 516]) != want else 'nomark'))
            p = q + 518
    full = len(seen) == n
    print('%s %s cyl %d side %d: %d sectors good, %d of %d distinct, bad %s -> %s'
          % (kind, fn, cyl, side, good, len(seen), n, bad or 'none', 'PASS' if full and not bad else 'FAIL'))
    return full and not bad

def sd(d):
    exp = open(os.path.join(d, 'exp.bin'), 'rb').read()
    got = [l.strip() for l in open(os.path.join(d, 'sd.hex')) if l.strip() and not l.startswith('//')]
    got = bytes(int(x, 16) for x in got[:len(exp)])
    diff = [i for i in range(len(exp)) if got[i] != exp[i]]
    ok = len(got) == len(exp) and not diff
    print('SD card after the eject: %d bytes differ from the expected image%s -> %s'
          % (len(diff), (' (first at %d, block %d)' % (diff[0], diff[0] // 512)) if diff else '', 'PASS' if ok else 'FAIL'))
    return ok

if __name__ == '__main__':
    a = sys.argv[1:]
    if a[0] == 'mkimg': mkimg(a[1], a[2])
    elif a[0] == 'track': sys.exit(0 if track(a[1], a[2], a[3], int(a[4]), int(a[5]), len(a) > 6) else 1)
    elif a[0] == 'sd': sys.exit(0 if sd(a[1]) else 1)
