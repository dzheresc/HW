#!/bin/sh
# Deployed-RTL check: the ap_ctrl_none csynth output (../work/hls/syn/verilog) against the model's vectors.
# Run from the strategy folder via ./run.sh rtl (it makes the vectors and calls this in Docker, xsim needs gcc).
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
$V/xvlog -sv tb_rtl.sv ../work/hls/syn/verilog/*.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off tb_rtl -s tb_rtl > xelab.out 2>&1 || { cat xelab.out; exit 1; }
rc=0; $V/xsim tb_rtl -R ${XSIM_ARGS:+-testplusarg $XSIM_ARGS} > xsim.out 2>&1 || rc=$?
grep -E "MISMATCH|PASS|FAIL|input:" xsim.out | head -20 || true
if [ $rc -eq 0 ] && grep -q "^PASS" xsim.out && ! grep -q "MISMATCH\|^FAIL" xsim.out; then echo "rtl: PASS"; else echo "rtl: FAIL"; exit 1; fi
