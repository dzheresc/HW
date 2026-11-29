#!/bin/sh
# Behavioural sim of udp_counter (two instances back to back) with Vivado 2024.2 xsim.
# The build VM has no gcc: run it in Docker, from the project folder:
#   docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -e HOME=/tmp \
#     -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro \
#     -v /opt/Xilinx:/opt/Xilinx:ro -v $PWD:/w -w /w/sim node:22-bookworm sh -c \
#     'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_sim.sh'
# (pick the --cpuset node you are pinned to). Override the tool path with VIVADO_BIN.
set -e
cd "$(dirname "$0")"
rm -rf xsim.dir
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
E=../rtl/verilog-ethernet
$V/xvlog tb_udp.v ../rtl/udp_counter.v $E/eth_mac_10g_fifo.v $E/eth_mac_10g.v $E/axis_xgmii_rx_64.v \
  $E/axis_xgmii_tx_64.v $E/lfsr.v $E/eth_axis_rx.v $E/eth_axis_tx.v $E/udp_complete_64.v $E/udp_checksum_gen_64.v \
  $E/udp_64.v $E/udp_ip_rx_64.v $E/udp_ip_tx_64.v $E/ip_complete_64.v $E/ip_64.v $E/ip_eth_rx_64.v \
  $E/ip_eth_tx_64.v $E/ip_arb_mux.v $E/arp.v $E/arp_cache.v $E/arp_eth_rx.v $E/arp_eth_tx.v $E/eth_arb_mux.v \
  $E/arbiter.v $E/priority_encoder.v $E/axis_fifo.v $E/axis_async_fifo.v $E/axis_async_fifo_adapter.v $E/axis_adapter.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off tb_udp -s tb_udp > xelab.out 2>&1 || { cat xelab.out; exit 1; }
rc=0; $V/xsim tb_udp -R > xsim.out 2>&1 || rc=$?
grep -v "^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$" xsim.out || true
# PASS needs: xsim exit 0, the TB's own PASS line, no FAIL line and no error line
if [ $rc -eq 0 ] && grep -qx "PASS" xsim.out && ! grep -q "^FAIL" xsim.out \
   && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" xsim.out; then
  echo "run_sim: PASS"
else
  echo "run_sim: FAIL (xsim exit $rc)"; exit 1
fi
