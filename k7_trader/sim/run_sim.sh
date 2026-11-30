#!/bin/sh
# Behavioural sim of the k7_trader shell (trader_port + tr_shell with the strategy stub) against
# a peer 10G MAC, with Vivado 2024.2 xsim. Prints PASS or FAIL; exit code 0 only on PASS.
# Run from anywhere on the build VM (gcc/make are installed), pinned to one NUMA node, e.g.
#   numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_sim.sh
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../rtl
E=$R/verilog-ethernet
rm -rf xsim.dir
$V/xvlog -sv -i $R tb_trader.sv $R/trader_port.v $R/tr_shell.v $R/tr_rx.v $R/tr_tx.v $R/tr_log.v \
  $R/tr_lfifo.v $R/tr_t2t.v $R/tr_strat_stub.v $R/echo_core.v $E/eth_mac_10g.v $E/axis_xgmii_rx_64.v \
  $E/axis_xgmii_tx_64.v $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v \
  /opt/Xilinx/Vivado/2024.2/data/verilog/src/glbl.v > xvlog.out 2>&1 || { cat xvlog.out; echo "FAIL (xvlog)"; exit 1; }
$V/xelab -debug off -L xpm tb_trader glbl -s tb_trader > xelab.out 2>&1 || { cat xelab.out; echo "FAIL (xelab)"; exit 1; }
rc=0; $V/xsim tb_trader -R > xsim.out 2>&1 || rc=$?
grep -v "^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$\|^  \*\*" xsim.out || true
# PASS needs: xsim exit 0, the TB's own TEST PASSED line, and no failure or simulator error line
if [ $rc -eq 0 ] && grep -q "TEST PASSED" xsim.out && ! grep -q "TEST FAILED" xsim.out \
   && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" xsim.out; then
  echo PASS
else
  echo "FAIL (xsim exit $rc)"; exit 1
fi
