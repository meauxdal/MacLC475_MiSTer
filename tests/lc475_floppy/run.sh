#!/usr/bin/env bash
# Run tb_lc475_floppy under Icarus Verilog: the 800K GCR run and the
# 1.44 MB MFM run, each in out/<kind>, then flp.py's checks of what the
# bench read and of the SD card it left.  See the header of
# tb_lc475_floppy.v.  IVERILOG: the iverilog bin directory.  Arguments:
# gcr, mfm or both (the default).  Each run is a few minutes.
set -u
cd "$(dirname "$0")"
IVERILOG=${IVERILOG:-/c/iverilog/bin}
PY=${PY:-python}
R=../../rtl
mkdir -p out
"$IVERILOG/iverilog.exe" -g2012 -o out/tb.vvp tb_lc475_floppy.v \
  $R/lc475_floppy.v $R/lc475_swim2.v $R/lc475_flp_sdram.v $R/rate_enable.sv \
  $R/se30_fdhd.v $R/se30_flp_loader.v $R/se30_flp_encoder.v $R/se30_flp_decoder.v \
  $R/se30_flp_sdwriter.v $R/se30_flp_dkmux.v || exit 1
ok=0
for kind in ${1:-gcr mfm}; do
  d=out/$kind
  mkdir -p $d
  $PY flp.py mkimg $kind $d || exit 1
  args=$(cat $d/wtarget.txt)
  [ $kind = mfm ] && args="$args +MFM"
  (cd $d && "$IVERILOG/vvp.exe" -n ../tb.vvp $args > run.log)
  grep -E "^(pass|FAIL|----|====)" $d/run.log
  grep -q '^==== PASS' $d/run.log || ok=1
  set -- $(sed 's/+W[A-Z]*=//g' $d/wtarget.txt)
  wc=$1; ws=$2
  $PY flp.py track $kind $d c0s0.txt 0 0  || ok=1
  $PY flp.py track $kind $d c0s1.txt 0 1  || ok=1
  $PY flp.py track $kind $d cws0.txt $wc 0 || ok=1
  $PY flp.py track $kind $d cws1.txt $wc 1 || ok=1
  $PY flp.py track $kind $d after.txt $wc $ws new || ok=1
  $PY flp.py track $kind $d reenc.txt $wc $ws new || ok=1
  $PY flp.py sd $d || ok=1
done
[ $ok = 0 ] && echo "==== ALL PASS" || echo "==== FAILURES"
exit $ok
