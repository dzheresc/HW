#!/bin/sh
# Behavioural sim of pcie_pio + spi_regs + SPI flash model with Vivado 2024.2 xsim. tb.v only prints
# values, so this script checks them against the "expect" values and prints PASS or FAIL.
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
$V/xvlog tb.v ../rtl/pcie_pio.v ../rtl/spi_regs.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off tb -s tb > xelab.out 2>&1 || { cat xelab.out; exit 1; }
rc=0; $V/xsim tb -R > xsim.out 2>&1 || rc=$?
# tb.v prints values, not a verdict: add PASS/FAIL lines from the expected values, then judge as usual
for want in "SCRATCH cafef00d" "JEDEC rx 1940ef" "READ a 13121110" "STATUS 00000002" "READ b 17161514" "STATUS 00000000" "LINK 00001234"; do
  grep -qi "^$want" xsim.out || echo "FAIL: no '$want'" >> xsim.out
done
grep -q "^FAIL" xsim.out || echo "PASS expected values" >> xsim.out
judge xsim.out $rc "^PASS" "^FAIL" tb || exit 1
