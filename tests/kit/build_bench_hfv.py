#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Elle Ball
"""Build the System 7.5.5 benchmark volume for the real LC 475 test kit.

Reads a clean System 7.5.5 HFS volume and the four tools from the local
archive, writes one flat HFS volume (.hfv) with the tools in a Benchmarks
folder, aliases to them on the desktop and a SimpleText read-me. Wrap the
result into a bootable APM disk with rb-cli (see tests/kit/README.md).

Needs machfs and macresources (pip). The tool sources are not archives:
unpack them first with unar (-k visible), as tests/kit/README.md shows.

Usage: build_bench_hfv.py SRCDIR OUT.hfv
       build_bench_hfv.py fix-aliases DISK.hda   (after rb-cli expand)
  SRCDIR holds: NEWOS755.hdv, Speedo402.img, Snooper 2.0.image,
  Norton Utilities CD.image, the Norton 3.1.3 floppies Install Me First.image
  and Utilities Disk 2.image (DiskCopy 4.2), and the unar output folders
  "MacBench® 3.0 ƒ", "MacBench™ 2.0 ƒ", "Speedometer 3.23 f" and
  "Snooper 1.0" (with their .rsrc AppleDouble files).
"""

import os
import struct
import sys
import time

import machfs

VOL_NAME = 'LC475 Bench'
VOL_SIZE = 128 * 1024 * 1024
# Fixed volume date (2026-12-07 00:00 local, Mac epoch) so two builds of
# the same sources match byte for byte.
MAC_EPOCH = 2082844800
VOL_DATE = 1796601600 + MAC_EPOCH

F_ALIAS = 0x8000
F_INVISIBLE = 0x4000
F_INITED = 0x0100


def read_vol(path, offset=0, length=None):
    with open(path, 'rb') as f:
        f.seek(offset)
        data = f.read() if length is None else f.read(length)
    v = machfs.Volume()
    v.read(data)
    return v


def reinit(node):
    """Clear 'has been inited' so the Finder registers every bundle in the
    fresh (empty) Desktop DB that machfs writes."""
    if isinstance(node, machfs.File):
        node.flags &= ~F_INITED
    else:
        for child in node.values():
            reinit(child)
    return node


def take(folder, *names):
    out = machfs.Folder()
    for n in names:
        out[n] = reinit(folder[n])
    return out


def appledouble(path):
    """Parse a unar 'visible' .rsrc AppleDouble file: (rsrc, finfo)."""
    with open(path, 'rb') as f:
        ad = f.read()
    magic, _ver = struct.unpack_from('>LL', ad, 0)
    if magic != 0x00051607:
        raise ValueError('not AppleDouble: ' + path)
    (count,) = struct.unpack_from('>H', ad, 24)
    rsrc, finfo = b'', bytes(32)
    for i in range(count):
        eid, off, ln = struct.unpack_from('>LLL', ad, 26 + 12 * i)
        if eid == 2:
            rsrc = ad[off:off + ln]
        elif eid == 9:
            finfo = ad[off:off + ln]
    return rsrc, finfo


def mac_name(host_name):
    # unar maps the Mac '/' to '_' on Windows and 'Icon\r' to 'Icon_'.
    if host_name == 'Icon_':
        return 'Icon\r'
    return host_name.replace('_', '/')


def import_unar_tree(path):
    """Rebuild a machfs Folder from a unar -k visible extraction."""
    folder = machfs.Folder()
    names = sorted(os.listdir(path))
    for n in names:
        full = os.path.join(path, n)
        if os.path.isdir(full):
            folder[mac_name(n)] = import_unar_tree(full)
            continue
        if n.endswith('.rsrc'):
            base = n[:-5]
            if base in names:
                continue  # handled with its data fork
        else:
            base = n
        f = machfs.File()
        data_path = os.path.join(path, base)
        if os.path.exists(data_path):
            with open(data_path, 'rb') as fh:
                f.data = bytearray(fh.read())
        rsrc_path = data_path + '.rsrc'
        if os.path.exists(rsrc_path):
            rsrc, finfo = appledouble(rsrc_path)
            f.rsrc = bytearray(rsrc)
            # machfs keeps fdLocation in on-disk order: .x is v, .y is h.
            f.type, f.creator, f.flags, f.x, f.y = struct.unpack_from(
                '>4s4sHHH', finfo)
            f.flags &= ~F_INITED
        mtime = int(os.path.getmtime(data_path if os.path.exists(data_path)
                                     else rsrc_path)) + MAC_EPOCH
        f.crdate = f.mddate = f.bkdate = mtime
        folder[mac_name(base)] = f
    return folder


README = """LC 475 BENCHMARK DISK

Thank you for testing! This disk is a plain System 7.5.5 install plus four benchmark and diagnostic tools, each in two versions (old scores and new scores compare with different published figures). The very same disk image runs on our FPGA LC 475 core, so please change as little as possible.

BEFORE THE FIRST RUN
1. Open Control Panels > Memory and set: Disk Cache 128K, Virtual Memory Off, 32-Bit Addressing On and RAM Disk Off (where shown). Restart.
2. Monitors control panel: 256 colors. Note the resolution your monitor runs at.
3. Leave everything else as it is. No extra extensions or control panels, please.

THE TOOLS (aliases on the desktop, originals in the Benchmarks folder)
- Speedometer 4.02 and 3.23: run the Performance Rating tests (CPU, Graphics, Disk, Math).
- MacBench 3.0 and 2.0: run the main test suite. In 3.0 the CD-ROM tests are switched off (no MacBench CD), and on a 68LC040 (no FPU) the floating point tests may refuse to run or crawl; both are expected.
- Norton System Info 3.5.3 and 3.1.3: run the benchmark and capture EVERY page of the results (overall, CPU, disk, video, ...).
- Snooper 2.0 and 1.0: run the hardware tests and the benchmarks; save or capture the report.

Run each benchmark three times, with a restart in between.

CAPTURING RESULTS
Press Command-Shift-3 to save a screenshot. Each one lands on this disk as "Picture 1", "Picture 2", ... in the top level of the disk. Save reports from the tools onto this disk too.

WHEN YOU ARE DONE
Choose Shut Down, then copy this whole disk (the CF card image) back to a file and send it to us. Everything you saved comes back with it.

If anything crashes or freezes, a photo of the screen helps a lot.
"""


def text_file(body):
    f = machfs.File()
    f.type, f.creator = b'TEXT', b'ttxt'
    f.data = bytearray(body.replace('\n', '\r').encode('mac_roman'))
    f.crdate = f.mddate = f.bkdate = VOL_DATE
    return f


def alias_to(target, h, v):
    a = machfs.File()
    a.aliastarget = target
    a.flags = F_ALIAS
    a.x, a.y = v, h  # machfs order: v first
    a.crdate = a.mddate = a.bkdate = VOL_DATE
    return a


def set_folder_flags(img, vol_off, parent_id, name, flags):
    """machfs writes folder Finder info as zeros. Patch frFlags of one
    folder record in the catalog leaf nodes (HFS, single-extent catalog
    as machfs writes it)."""
    mdb = vol_off + 1024
    al_blk_siz, = struct.unpack_from('>L', img, mdb + 0x14)
    al_bl_st, = struct.unpack_from('>H', img, mdb + 0x1C)
    ct_start, ct_count = struct.unpack_from('>HH', img, mdb + 0x96)
    ct_off = vol_off + al_bl_st * 512 + ct_start * al_blk_siz
    ct_len = ct_count * al_blk_siz
    # Header record after the 14-byte node descriptor: depth(2) root(4)
    # nrecs(4) fnode(4) lnode(4) nodesize(2).
    node_size, = struct.unpack_from('>H', img, ct_off + 14 + 18)
    want = name.encode('mac_roman')
    for node in range(ct_len // node_size):
        base = ct_off + node * node_size
        kind = struct.unpack_from('>b', img, base + 8)[0]
        nrec, = struct.unpack_from('>H', img, base + 10)
        if kind != -1:  # leaf nodes only
            continue
        for r in range(nrec):
            roff, = struct.unpack_from('>H', img, base + node_size - 2 * (r + 1))
            rec = base + roff
            klen = img[rec]
            par, = struct.unpack_from('>L', img, rec + 2)
            nlen = img[rec + 6]
            if par != parent_id or bytes(img[rec + 7:rec + 7 + nlen]) != want:
                continue
            data = rec + 1 + klen
            data += data & 1
            if img[data] != 1:  # folder record
                continue
            struct.pack_into('>H', img, data + 22 + 8, flags)
            return
    raise KeyError(name)


def hfs_partition(img):
    """Byte offset of the first Apple_HFS partition, or 0 for a flat HFS."""
    if img[1024:1026] == b'BD':
        return 0
    for i in range(1, 64):
        pm = i * 512
        if img[pm:pm + 2] != b'PM':
            break
        start, = struct.unpack_from('>L', img, pm + 8)
        if img[pm + 48:pm + 80].rstrip(b'\0') == b'Apple_HFS':
            return start * 512
    raise ValueError('no Apple_HFS partition')


def catalog(img, vol):
    """Walk the catalog leaf records: yield (parID, name, kind, rec_off)."""
    mdb = vol + 1024
    al_blk_siz, = struct.unpack_from('>L', img, mdb + 0x14)
    al_bl_st, = struct.unpack_from('>H', img, mdb + 0x1C)
    exts = struct.unpack_from('>6H', img, mdb + 0x96)
    blocks = []
    for s, n in zip(exts[0::2], exts[1::2]):
        blocks += range(s, s + n)
    cat = b''.join(img[vol + al_bl_st * 512 + b * al_blk_siz:][:al_blk_siz]
                   for b in blocks)
    base_of = lambda off: (vol + al_bl_st * 512
                           + blocks[off // al_blk_siz] * al_blk_siz
                           + off % al_blk_siz)
    node_size, = struct.unpack_from('>H', cat, 14 + 18)
    for node in range(len(cat) // node_size):
        nb = node * node_size
        if struct.unpack_from('>b', cat, nb + 8)[0] != -1:
            continue
        nrec, = struct.unpack_from('>H', cat, nb + 10)
        for r in range(nrec):
            roff, = struct.unpack_from('>H', cat, nb + node_size - 2 * (r + 1))
            rec = nb + roff
            klen = cat[rec]
            par, = struct.unpack_from('>L', cat, rec + 2)
            name = bytes(cat[rec + 7:rec + 7 + cat[rec + 6]])
            data = rec + 1 + klen
            data += data & 1
            yield par, name, cat[data], base_of(data)


def fix_aliases(path):
    """rb-cli expand renumbers every CNID and may change the volume date,
    so point each alias's record back at its target. Each target is found
    by the absolute path stored in the alias (extra data type 2); only
    fixed-size fields change, so the resource is patched in place."""
    with open(path, 'rb') as f:
        img = bytearray(f.read())
    vol = hfs_partition(img)
    al_blk_siz, = struct.unpack_from('>L', img, vol + 1024 + 0x14)
    al_bl_st, = struct.unpack_from('>H', img, vol + 1024 + 0x1C)
    vol_crdate, = struct.unpack_from('>L', img, vol + 1024 + 2)
    vname = bytes(img[vol + 1024 + 0x25:][:img[vol + 1024 + 0x24]])

    by_key, by_id = {}, {}
    for par, name, kind, d in catalog(img, vol):
        if kind == 1:
            cnid, crdate = struct.unpack_from('>LL', img, d + 6)
            by_key[par, name.lower()] = (cnid, crdate, d, 'dir')
            by_id[cnid] = (par, name)
        elif kind == 2:
            cnid, = struct.unpack_from('>L', img, d + 20)
            crdate, = struct.unpack_from('>L', img, d + 44)
            by_key[par, name.lower()] = (cnid, crdate, d, 'file')
            by_id[cnid] = (par, name)

    fixed = 0
    for (par, lname), (cnid, _, d, kind) in list(by_key.items()):
        if kind != 'file':
            continue
        flags, = struct.unpack_from('>H', img, d + 4 + 8)
        if not flags & F_ALIAS:
            continue
        rlen, = struct.unpack_from('>L', img, d + 36)
        rstart, = struct.unpack_from('>H', img, d + 86)
        rfork = vol + al_bl_st * 512 + rstart * al_blk_siz
        doff, = struct.unpack_from('>L', img, rfork)
        alis = rfork + doff + 4  # the fork's only resource
        # Abs path is extra-data entry type 2, after the 150-byte record.
        p, apath = alis + 150, None
        while True:
            kind_x, ln = struct.unpack_from('>hH', img, p)
            if kind_x == -1:
                break
            if kind_x == 2:
                apath = bytes(img[p + 4:p + 4 + ln])
            p += 4 + ln + (ln & 1)
        parts = apath.split(b':')
        assert parts[0] == vname, (parts[0], vname)
        node_par, node = 1, None
        for comp in parts:
            node = by_key[node_par, comp.lower()]
            node_par = node[0]
        tcnid, tcrdate = node[0], node[1]
        tpar = by_id[tcnid][0]
        struct.pack_into('>L', img, alis + 38, vol_crdate)
        struct.pack_into('>L', img, alis + 46, tpar)
        struct.pack_into('>LL', img, alis + 114, tcnid, tcrdate)
        fixed += 1
        print('alias', by_id[cnid][1].decode('mac_roman'), '->',
              apath.decode('mac_roman'), 'cnid', tcnid)
    with open(path, 'r+b') as f:
        f.write(img)
    print('fixed', fixed, 'aliases in', path)


def main():
    if sys.argv[1] == 'fix-aliases':
        return fix_aliases(sys.argv[2])
    src, out = sys.argv[1], sys.argv[2]
    p = lambda n: os.path.join(src, n)

    vol = read_vol(p('NEWOS755.hdv'))
    vol.name = VOL_NAME
    vol.crdate = vol.mddate = vol.bkdate = VOL_DATE

    speedo = read_vol(p('Speedo402.img'))
    snoop = read_vol(p('Snooper 2.0.image'), 84, 819200)  # DiskCopy 4.2
    nucd = read_vol(p('Norton Utilities CD.image'), 9 * 512)
    macbench = import_unar_tree(p('MacBench® 3.0 ƒ'))
    macbench2 = import_unar_tree(p('MacBench™ 2.0 ƒ'))
    speedo3 = import_unar_tree(p('Speedometer 3.23 f'))
    snoop1 = import_unar_tree(p('Snooper 1.0'))

    # unar wrote the '>' of "Speedo 3.21—>3.23 Doc" as '_', which mac_name
    # turns into '/'. Restore the name; the file is plain text with no
    # Finder info.
    doc = speedo3.pop('Speedo 3.21—/3.23 Doc')
    doc.type, doc.creator = b'TEXT', b'ttxt'
    speedo3['Speedo 3.21—>3.23 Doc'] = doc

    bench = machfs.Folder()
    bench['Speedometer 4.02'] = take(speedo, 'Speedometer 4.02',
                                     'Machine Records')
    bench['Speedometer 3.23'] = speedo3
    bench['Snooper 2.0'] = take(snoop, 'Snooper 2.0', 'ReadMe!')
    bench['Snooper 1.0'] = snoop1

    inst = nucd['Install Files']
    tools = take(inst, 'System Info', 'Norton Disk Doctor',
                 'Norton Disk Editor', 'Speed Disk', 'Fast Find',
                 'Open UnErase', 'Open Volume Recover', 'Wipe Info',
                 'Norton Utilities Help', 'Benchmark Results',
                 'Other Results', 'Guide Files')
    norton = machfs.Folder()
    norton['Norton Utilities'] = reinit(nucd['Norton Utilities'])
    norton['Norton Tools'] = tools
    bench['Norton Utilities 3.5.3'] = norton
    # 3.1.3 System Info only, from its floppy set (DiskCopy 4.2 images).
    # It shares the 3.5.3 NUM Shared Libraries in Preferences; Symantec
    # kept older 3.x apps working beside a newer install.
    nu313_disk2 = read_vol(p('Utilities Disk 2.image'), 84, 1474560)
    nu313_first = read_vol(p('Install Me First.image'), 84, 1474560)
    nu313 = take(nu313_disk2, 'System Info')
    nu313['Benchmark Results'] = reinit(
        nu313_first['Install Files']['Benchmark Results'])
    bench['Norton System Info 3.1.3'] = nu313
    prefs = vol['System Folder']['Preferences']
    nprefs = machfs.Folder()
    nprefs['NUM Shared Libraries'] = reinit(inst['NUM Shared Libraries'])
    prefs['Norton Utilities Preferences'] = nprefs

    mb_name = 'MacBench® 3.0 ƒ'
    bench[mb_name] = macbench
    bench['MacBench™ 2.0 ƒ'] = macbench2
    vol['Benchmarks'] = bench

    desk = vol['Desktop Folder']
    desk['Read Me First'] = text_file(README)
    desk['Read Me First'].x, desk['Read Me First'].y = 40, 20  # v, h
    # One row per tool, newer version on the left; fits 512x384.
    targets = [
        ('Speedometer 4.02', bench['Speedometer 4.02']['Speedometer 4.02'],
         0, 0),
        ('Speedometer 3.23', speedo3['Speedometer 3.23'], 1, 0),
        ('MacBench 3.0', macbench['MacBench® 3.0'], 0, 1),
        ('MacBench 2.0', macbench2['MacBench™ 2.0'], 1, 1),
        ('Norton System Info 3.5.3', tools['System Info'], 0, 2),
        ('Norton System Info 3.1.3', nu313['System Info'], 1, 2),
        ('Norton Utilities', norton['Norton Utilities'], 2, 2),
        ('Snooper 2.0', bench['Snooper 2.0']['Snooper 2.0'], 0, 3),
        ('Snooper 1.0', snoop1['Snooper'], 1, 3),
    ]
    for name, target, col, row in targets:
        desk[name] = alias_to(target, 20 + 110 * col, 100 + 64 * row)

    img = bytearray(vol.write(size=VOL_SIZE, desktopdb=True, bootable=True))
    # Root is CNID 2. The Finder expects these two hidden.
    set_folder_flags(img, 0, 2, 'Desktop Folder', F_INVISIBLE)
    set_folder_flags(img, 0, 2, 'Trash', F_INVISIBLE)
    with open(out, 'wb') as f:
        f.write(img)
    print('wrote', out, len(img), 'bytes at', time.strftime('%H:%M:%S'))


if __name__ == '__main__':
    main()
