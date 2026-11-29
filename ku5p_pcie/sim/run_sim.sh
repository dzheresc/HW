#!/bin/sh
# Behavioural sims with Vivado 2024.2 xsim: tb.v (pcie_cq_pio + spi_regs + flash model) at DATA_W 64, 128
# and 256, then tb_reboot.v (fpga_reboot with an ICAPE3 stub) and tb_icap_unisim.v (fpga_reboot on Xilinx's
# ICAPE3/SIM_CONFIGE3 model). Each prints PASS or FAIL.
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
f=0
for dw in 64 128 256; do
  echo "== tb DATA_W=$dw"
  $V/xvlog -d DW=$dw tb.v ../rtl/pcie_cq_pio.v ../rtl/spi_regs.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
  $V/xelab -debug off tb -s tb > xelab.out 2>&1 || { cat xelab.out; exit 1; }
  rc=0; $V/xsim tb -R > xsim.out 2>&1 || rc=$?
  judge xsim.out $rc "^PASS DATA_W=$dw" "^FAIL" "tb DATA_W=$dw" || f=1
done
echo "== tb_reboot"
$V/xvlog tb_reboot.v ../rtl/fpga_reboot.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off tb_reboot -s tb_reboot > xelab.out 2>&1 || { cat xelab.out; exit 1; }
rc=0; $V/xsim tb_reboot -R > xsim.out 2>&1 || rc=$?
judge xsim.out $rc "^PASS reboot" "^FAIL" tb_reboot || f=1
echo "== tb_icap_unisim"
$V/xvlog tb_icap_unisim.v ../rtl/fpga_reboot.v $V/../data/verilog/src/glbl.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off -L unisims_ver tb_icap_unisim glbl -s tb_icap_unisim > xelab.out 2>&1 || { cat xelab.out; exit 1; }
rc=0; $V/xsim tb_icap_unisim -R > xsim.out 2>&1 || rc=$?
judge xsim.out $rc "^PASS icap_unisim" "^FAIL" tb_icap_unisim || f=1
exit $f
