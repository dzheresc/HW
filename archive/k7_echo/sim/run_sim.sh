#!/bin/sh
# Behavioural sim of lat_echo with Vivado 2024.2 xsim. Prints PASS or FAIL and the
# timestamp bias (true minus measured) that k7echo uses.
# The build VM has no gcc: run it in Docker, from the project folder:
# Pinned to NUMA node 1 below (node 0: --cpuset-cpus=0-13 --cpuset-mems=0).
#   docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -e HOME=/tmp -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro \
#     -v /opt/Xilinx:/opt/Xilinx:ro -v $PWD:/w -w /w/sim node:22-bookworm sh -c \
#     'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_sim.sh'
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
FILT="^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$"
# PASS needs: xsim exit 0, the TB's own pass line, no TB fail line and no simulator ERROR/FATAL line
judge() {  # judge <xsim log> <xsim exit code> <pass regex> <fail regex>
  grep -v "$FILT" "$1" || true
  if [ "$2" -eq 0 ] && grep -q "$3" "$1" && ! grep -q "$4" "$1" && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" "$1"; then
    echo "run_sim: PASS $5"; return 0; fi
  echo "run_sim: FAIL $5 (xsim exit $2)"; return 1
}
$V/xvlog -sv tb_echo.sv ../rtl/lat_echo.v ../rtl/verilog-ethernet/lfsr.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off tb_echo -s tb_echo > xelab.out 2>&1 || { cat xelab.out; exit 1; }
rc=0; $V/xsim tb_echo -R > xsim.out 2>&1 || rc=$?
judge xsim.out $rc "^PASS" "^FAIL" tb_echo || exit 1
