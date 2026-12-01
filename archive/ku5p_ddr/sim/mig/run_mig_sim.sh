#!/bin/sh
# ddr_memtest on the real MIG RTL + Micron DDR4 model (MIG example design), Vivado 2024.2. Prints PASS or FAIL.
# Run natively on the build VM: ./run_mig_sim.sh [numa node, default 0] [DDR_PERIOD_PS]
# 1. Vivado (pinned with numactl) generates ddr4_0 and its example project in work/ (gitignored)
#    and writes the xsim scripts. 2. xsim runs in Docker (the VM has no gcc), pinned to the same node.
set -e
cd "$(dirname "$0")"
N=${1:-0}; TCK=${2:-833}
case "$N" in
  0) CPUS=0-13 ;;
  1) CPUS=14-27 ;;
  *) echo "usage: $0 [numa node 0|1] [DDR_PERIOD_PS]  (got node '$N')" >&2; exit 2 ;;
esac
V=/opt/Xilinx/Vivado/2024.2
numactl --cpunodebind=$N --membind=$N $V/bin/vivado -mode batch -nojournal -nolog -source run_mig_sim.tcl \
  -tclargs $TCK > setup.out 2>&1 || { tail -30 setup.out; echo FAIL; exit 1; }
P=$(cd ../.. && pwd)   # project folder: the sim reads ../../rtl
S=$(sed -n 's/^SIMDIR //p' setup.out)
[ -d "$S" ] || { tail -30 setup.out; echo FAIL; exit 1; }
# wall-clock backstop for the xsim step (MIG_SIM_TIMEOUT s, default 1800; a normal run takes ~50 s, the 200 us
# sim-time watchdog in example_tb.sv ~10 min). On expiry the container is stopped and the run fails.
C=ku5p_ddr_mig_sim_$$
rc=0; timeout -k 10 ${MIG_SIM_TIMEOUT:-1800} docker run --rm --init -e TINI_KILL_PROCESS_GROUP=1 --name $C --cpuset-cpus=$CPUS --cpuset-mems=$N -u $(id -u):$(id -g) -e HOME=/tmp \
  -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro -v /opt/Xilinx:/opt/Xilinx:ro \
  -v "$P":"$P" -w "$S" node:22-bookworm bash -c \
  "mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 &&
   export LD_LIBRARY_PATH=/tmp/lib PATH=$V/bin:\$PATH && ./compile.sh && ./elaborate.sh && ./simulate.sh" \
  > sim.out 2>&1 || rc=$?
# --init: tini is PID 1 and passes the TERM that docker forwards from timeout to the whole process group
# (TINI_KILL_PROCESS_GROUP; bash as PID 1 would ignore it, and bash alone defers it until xsim exits).
# timeout -k 10 KILLs the docker client if it still waits; docker kill by name then stops the container.
if [ $rc -ge 124 ]; then docker kill $C > /dev/null 2>&1 || true; echo "wall-clock timeout (${MIG_SIM_TIMEOUT:-1800} s, rc $rc)" >> sim.out; fi
grep "MT \|TEST \|ERROR\|timeout" sim.out || tail -30 sim.out
# PASS needs: exit 0, the TB's TEST PASSED line, no TEST FAILED and no simulator/model error line
if [ $rc -eq 0 ] && grep -q "TEST PASSED" sim.out && ! grep -q "TEST FAILED" sim.out \
   && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" sim.out; then
  echo PASS
else
  echo "FAIL (rc $rc)"; exit 1
fi
