#!/usr/bin/env python3
"""Split an all-in-one bench disk's /Results.jsonl into per-suite files.

Usage:
  split_allinone_results.py <image.hda.manifest.json> <results-or-image> [outdir]

<results-or-image> is either the extracted /Results.jsonl (the hardware
workflow: pull the file off the disk) or the whole .hda (the manifest
carries the absolute offset). Each suite's region is carved out, NULs
stripped, and written to <outdir>/<suite>.jsonl with a line count report.

Given the whole .hda of a crash-resume disk (manifest has
progress_abs_offset), the /Progress record is decoded too: each suite's
final state, the step it last started and how many boots found it hung,
written to <outdir>/progress.json. A suite resumed after a hang has a
{"name":"HUNG","step":N} row in its results for each step that hung.
"""
import json
import os
import struct
import sys

STATES = {0: "not-run", 1: "running", 2: "done", 3: "hung-skipped"}


def read_progress(f, m):
    """Decode /Progress (progress.c ProgRec), or None if it was never written."""
    f.seek(m["progress_abs_offset"])
    rec = f.read(512)
    if rec[:8] != b"LC475PRG":
        return None
    _, _, version, boots = struct.unpack(">IIII", rec[:16])
    suites = []
    for i, s in enumerate(m["suites"]):
        state, step, nbytes, hangs = struct.unpack(">IIII", rec[16 + 16 * i:32 + 16 * i])
        suites.append({"suite": s["suite"], "state": STATES.get(state, state),
                       "last_step": step, "bytes": nbytes, "hangs": hangs})
    return {"version": version, "boots": boots, "suites": suites}


def main() -> int:
    if len(sys.argv) not in (3, 4):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    manifest_path, blob_path = sys.argv[1], sys.argv[2]
    outdir = sys.argv[3] if len(sys.argv) == 4 else "."
    with open(manifest_path) as f:
        m = json.load(f)
    size = os.path.getsize(blob_path)
    base = 0 if size == m["results_size"] else m["results_abs_offset"]
    os.makedirs(outdir, exist_ok=True)
    with open(blob_path, "rb") as f:
        for s in m["suites"]:
            f.seek(base + s["region_offset"])
            raw = f.read(s["region_size"]).replace(b"\x00", b"")
            lines = [ln for ln in raw.split(b"\n") if ln.strip()]
            out = os.path.join(outdir, f"{s['suite']}.jsonl")
            with open(out, "wb") as o:
                o.write(b"\n".join(lines) + (b"\n" if lines else b""))
            bad = sum(1 for ln in lines if not _is_json(ln))
            hung = sum(1 for ln in lines if ln.startswith(b'{"name":"HUNG"'))
            print(f"{s['suite']:12s} {len(lines):5d} rows, {len(raw):6d} bytes"
                  f"{'' if bad == 0 else f', {bad} UNPARSEABLE'}"
                  f"{'' if hung == 0 else f', {hung} HUNG steps'} -> {out}")
        if base and "progress_abs_offset" in m:
            prog = read_progress(f, m)
            if prog is None:
                print("progress: never written (disk not run)")
            else:
                with open(os.path.join(outdir, "progress.json"), "w") as o:
                    json.dump(prog, o, indent=2)
                    o.write("\n")
                print(f"progress: {prog['boots']} boot(s)")
                for s in prog["suites"]:
                    extra = (f", last step {s['last_step']}, {s['hangs']} hang(s)"
                             if s["hangs"] or s["state"] != "done" else "")
                    print(f"  {s['suite']:12s} {s['state']}{extra}")
    return 0


def _is_json(line: bytes) -> bool:
    try:
        json.loads(line)
        return True
    except ValueError:
        return False


if __name__ == "__main__":
    sys.exit(main())
