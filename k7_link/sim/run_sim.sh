#!/bin/sh
# Behavioural sim of link_port (MAC + responder) with Vivado 2024.2 xsim, run twice: plain
# (reply-only) and with the ARP heartbeat (+define+HB). Prints PASS or FAIL for each.
# The build VM has no gcc: run it in Docker, e.g.
# Pinned to NUMA node 1 below (node 0: --cpuset-cpus=0-13 --cpuset-mems=0).
#   docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -e HOME=/tmp -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro \
#     -v /opt/Xilinx:/opt/Xilinx:ro -v $PWD/..:/w -w /w/sim node:22-bookworm sh -c \
#     'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_sim.sh'
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
E=../rtl/verilog-ethernet
for mode in plain HB; do
  D=""; [ $mode = HB ] && D="-d HB"
  echo "== $mode"
  $V/xvlog -sv $D tb_link.sv ../rtl/link_port.v ../rtl/echo_core.v $E/eth_mac_10g_fifo.v $E/eth_mac_10g.v \
    $E/axis_xgmii_rx_64.v $E/axis_xgmii_tx_64.v $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v \
    $E/axis_async_fifo_adapter.v $E/axis_adapter.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
  $V/xelab -debug off tb_link -s tb_link > xelab.out 2>&1 || { cat xelab.out; exit 1; }
  $V/xsim tb_link -R | grep -v "^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$"
done
