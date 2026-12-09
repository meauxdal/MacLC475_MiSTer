# Real LC 475 test kit: packaging

What we send the tester (plan in [docs/REAL_HW_TEST_KIT.md](../../docs/REAL_HW_TEST_KIT.md)). The tester has an AztecMonster CF adapter, so both disks ship as raw APM `.hda` images they `dd` to the card.

| Kit file | Made from |
|---|---|
| `0_READ_ME_FIRST.txt` | [TESTER_PROCEDURE.txt](TESTER_PROCEDURE.txt) |
| `1_LC475_Benchmarks_755.hda` | [build_bench_hfv.py](build_bench_hfv.py), below |
| `2_LC475_PreBoot_Tests.hda` | the clean `build_allinone_hda.sh` output (`~/sst-work/lc475-allinone.hda` in WSL), never a copy that has already run: those carry results |
| `_for_us/2_LC475_PreBoot_Tests.manifest.json` | its manifest, for splitting the returned results (not for the tester) |

The assembled kit lives in `D:\MiSTer\Macintosh\97 Hardfiles\LC475 Test Kit`. Update the SHA-256 lines in TESTER_PROCEDURE.txt after any rebuild.

## Benchmark disk

System 7.5.5 (the clean Universal install `NEWOS755.hdv`) plus Speedometer 4.02 and 3.23, MacBench 3.0 and 2.0, Norton Utilities 3.5.3 with Norton System Info 3.1.3, and Snooper 2.0 and 1.0 in a `Benchmarks` folder, aliases to each on the desktop, and a SimpleText "Read Me First" (its text is in the script). Sources, all from `D:\MiSTer\Macintosh`:

- `04 SSW & Mac OS\Clean OS Hardfiles and Folders\NEWOS755.hdv`
- `02 Applications\Speedometer\Speedo402.sit` (holds the raw HFS `Speedo402.img`)
- `02 Applications\Snooper_2.0.image_.sit` (holds a DiskCopy 4.2 `Snooper 2.0.image`)
- `88 Collections\...\Norton Utilities 3.5 CD\Norton Utilities CD.img.sit.hqx`: the CD carries the 3.5.3 apps as loose files under `Install Files`, so no installer run is needed. The `Norton Utilities 3.5.3.sea` floppy set is ShrinkWrap-compressed installer disks and is not used.
- `02 Applications\norton_3.1.3.sit`: four DiskCopy 4.2 floppies. Only System Info is taken (loose and uncompressed on `Utilities Disk 2.image`), plus the `Benchmark Results` comparison files from `Install Me First.image`. Both versions ship so scores compare with figures published for either. It uses the 3.5.3 `NUM Shared Libraries` in Preferences, since both versions use the same file name there.
- `02 Applications\Speedometer\Speedometer3.23.sit`: folder `Speedometer 3.23 f`. unar writes the `>` in `Speedo 3.21—>3.23 Doc` as `_`; the script restores the name and gives the file TEXT/ttxt.
- `02 Applications\MacBench\MacBench_2_0.sit`: holds `MACBEN.SEA`, which unar opens directly; it gives the `MacBench™ 2.0 ƒ` folder, which includes Ziff-Davis's own `LC 475` reference result. `MBDOCS.SEA` (manuals) is not used.
- `02 Applications\Snooper.sit_.hqx`: the single Snooper application (its `MAXA` resource says Version 1.0, 1992); put its `.rsrc` in a `Snooper 1.0` folder.
- `02 Applications\MacBench\MacBench-30.sit__0.bin`: the standalone 3.0 release (application, sample results and suites). It runs from the hard disk; only its CD-ROM tests need the MacBench CD. MacBench 4.0 is not used: it is too late for this machine and needs its CD. The disk keeps about 71 MB free, above the 60 MB MacBench's disk mixes need.

Steps (Windows Python with `machfs`; `unar` from `%LOCALAPPDATA%\Programs\unar`; `rb-cli` in WSL):

1. Unpack each archive with `unar -k visible -o <dir> <archive>` and gather `NEWOS755.hdv`, `Speedo402.img`, `Snooper 2.0.image`, `Norton Utilities CD.image`, `Install Me First.image`, `Utilities Disk 2.image` and the folders `MacBench® 3.0 ƒ`, `MacBench™ 2.0 ƒ`, `Speedometer 3.23 f` and `Snooper 1.0` (with their `.rsrc` files) in one SRCDIR.
2. `python build_bench_hfv.py SRCDIR LC475_Bench.hfv` writes a 128 MB flat HFS volume.
3. `rb-cli expand --size 128M --output LC475_Bench.hda LC475_Bench.hfv` clones it into an APM disk. machfs's B-trees fail `rb-cli fsck` (record lengths, index sibling links); the clone is clean.
4. `rb-cli make-bootable LC475_Bench.hda` adds the bundled Apple SCSI driver and DDR.
5. `python build_bench_hfv.py fix-aliases LC475_Bench.hda`: the clone renumbers every CNID, so this re-points each alias (ours and the system's own) at its target's new CNID, parent and dates, found by the absolute path inside the alias. It is idempotent.
6. `rb-cli fsck LC475_Bench.hda@1` should report no errors.

machfs writes folder Finder info as zeros, so the script sets the invisible flag on `Desktop Folder` and `Trash` itself. It also clears every file's "inited" flag so the Finder registers each bundle in the fresh Desktop DB.

## Reading results back

`decode_bench_results.py` reads the Norton System Info result files and Speedometer machine records the tools save on the disk (pull them off with `rb-cli get --resource-forks separate-rsrc`). MacBench 2.0 and Snooper save plain text. Split the pre-boot disk with `tests/singlestep/gen/split_allinone_results.py` and the kit manifest.
