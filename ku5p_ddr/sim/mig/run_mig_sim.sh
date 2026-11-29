#!/bin/sh
# ddr_memtest on the real MIG RTL + Micron DDR4 model (MIG example design), Vivado 2024.2. Prints PASS or FAIL.
# Run natively on the build VM: ./run_mig_sim.sh [numa node, default 0] [DDR_PERIOD_PS]
# 1. Vivado (pinned with numactl) generates ddr4_0 and its example project in work/ (gitignored)
#    and writes the xsim scripts. 2. xsim runs in Docker (the VM has no gcc), pinned to the same node.
set -e
cd "$(dirname "$0")"
N=${1:-0}; TCK=${2:-833}
CPUS=$([ "$N" = 1 ] && echo 14-27 || echo 0-13)
V=/opt/Xilinx/Vivado/2024.2
numactl --cpunodebind=$N --membind=$N $V/bin/vivado -mode batch -nojournal -nolog -source run_mig_sim.tcl \
  -tclargs $TCK > setup.out 2>&1 || { tail -30 setup.out; echo FAIL; exit 1; }
P=$(cd ../.. && pwd)   # project folder: the sim reads ../../rtl
S=$(sed -n 's/^SIMDIR //p' setup.out)
[ -d "$S" ] || { tail -30 setup.out; echo FAIL; exit 1; }
docker run --rm --cpuset-cpus=$CPUS --cpuset-mems=$N -u $(id -u):$(id -g) -e HOME=/tmp \
  -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro -v /opt/Xilinx:/opt/Xilinx:ro \
  -v "$P":"$P" -w "$S" node:22-bookworm bash -c \
  "mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 &&
   export LD_LIBRARY_PATH=/tmp/lib PATH=$V/bin:\$PATH && ./compile.sh && ./elaborate.sh && ./simulate.sh" \
  > sim.out 2>&1 || true
grep "MT \|TEST \|ERROR" sim.out || tail -30 sim.out
if grep -q "TEST PASSED" sim.out; then echo PASS; else echo FAIL; exit 1; fi
