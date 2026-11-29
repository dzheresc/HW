#!/bin/sh
# Behavioural sim of link_port (MAC + responder, MAC/IP as inputs) with Vivado 2024.2 xsim. Prints PASS or FAIL.
# The build VM has no gcc: run it in Docker (see the repo README / lab notes), e.g.
# Pinned to NUMA node 1 below (node 0: --cpuset-cpus=0-13 --cpuset-mems=0).
#   docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -e HOME=/tmp -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro \
#     -v /opt/Xilinx:/opt/Xilinx:ro -v $PWD/..:/w -w /w/sim node:22-bookworm sh -c \
#     'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_sim.sh'
set -e
TB=${1:-tb_link}   # tb_link (responder) or tb_lat (latency generator)
cd "$(dirname "$0")"
V=/opt/Xilinx/Vivado/2024.2/bin
FILT="^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$"
# PASS needs: xsim exit 0, the TB's own pass line, no TB fail line and no simulator ERROR/FATAL line
judge() {  # judge <xsim log> <xsim exit code> <pass regex> <fail regex>
  grep -v "$FILT" "$1" || true
  if [ "$2" -eq 0 ] && grep -q "$3" "$1" && ! grep -q "$4" "$1" && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" "$1"; then
    echo "run_sim: PASS $5"; return 0; fi
  echo "run_sim: FAIL $5 (xsim exit $2)"; return 1
}
E=../rtl/verilog-ethernet
$V/xvlog -sv $TB.sv ../rtl/link_port.v ../rtl/lat_gen.v ../rtl/echo_core.v $E/eth_mac_10g_fifo.v $E/eth_mac_10g.v \
  $E/axis_xgmii_rx_64.v $E/axis_xgmii_tx_64.v $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v \
  $E/axis_async_fifo_adapter.v $E/axis_adapter.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off $TB -s $TB > xelab.out 2>&1 || { cat xelab.out; exit 1; }
rc=0; $V/xsim $TB -R > xsim.out 2>&1 || rc=$?
judge xsim.out $rc "^PASS" "^FAIL" $TB || exit 1
