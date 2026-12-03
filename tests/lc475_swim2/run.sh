#!/usr/bin/env bash
# Run tb_lc475_swim2 under Icarus Verilog.  See the header of
# tb_lc475_swim2.v for what it proves.  IVERILOG: the iverilog bin directory.
# Exit status is the bench's verdict: 0 on "==== PASS".
set -u
cd "$(dirname "$0")"
IVERILOG=${IVERILOG:-/c/iverilog/bin}
mkdir -p out
"$IVERILOG/iverilog.exe" -g2005-sv -o out/tb_lc475_swim2.vvp tb_lc475_swim2.v ../../rtl/lc475_swim2.v || exit 1
"$IVERILOG/vvp.exe" -n out/tb_lc475_swim2.vvp > run.log
grep -E "^(FAIL|====)" run.log
grep -q '^==== PASS' run.log
