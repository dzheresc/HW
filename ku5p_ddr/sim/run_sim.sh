#!/bin/sh
# Behavioural sim of the DDR datapath (ddr_ctrl + ddr_dma + ddr_bridge + ddr_memtest against a behavioral
# MIG and a PCIe host model) with Vivado 2024.2 xsim. Prints PASS or FAIL. Needs no generated IP.
# The build VM has no gcc: run it in Docker, from the ku5p_ddr folder:
#   docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -e HOME=/tmp \
#     -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro \
#     -v /opt/Xilinx:/opt/Xilinx:ro -v $PWD:/w -w /w/sim node:22-bookworm sh -c \
#     'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_sim.sh'
set -e
cd "$(dirname "$0")"
V=/opt/Xilinx/Vivado/2024.2
rm -rf xsim.dir
$V/bin/xvlog -sv tb_ddr.sv ../rtl/ddr_ctrl.v ../rtl/ddr_dma.v ../rtl/ddr_bridge.v ../rtl/ddr_memtest.v \
  $V/data/verilog/src/glbl.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/bin/xelab -debug off -L xpm tb_ddr glbl -s tb_ddr > xelab.out 2>&1 || { cat xelab.out; exit 1; }
rc=0; $V/bin/xsim tb_ddr -R > xsim.out 2>&1 || rc=$?
grep -v "^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$\|^  \*\*" xsim.out || true
# PASS needs: xsim exit 0, the TB's own TEST PASSED line, and no failure or simulator error line
if [ $rc -eq 0 ] && grep -q "TEST PASSED" xsim.out && ! grep -q "TEST FAILED" xsim.out \
   && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" xsim.out; then
  echo PASS
else
  echo "FAIL (xsim exit $rc)"; exit 1
fi
