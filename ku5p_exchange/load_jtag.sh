#!/bin/sh
# Volatile JTAG load of the KU5P from the build VM: remove the card from oldgamer's PCI bus, program
# $KU_BUILD/top.bit (default build/) through oldgamer's hw_server (program.tcl, cable serial
# KU5P_JTAG_SERIAL), rescan. The flash is not touched. Tell R3 / lab first: the KU5P's lanes go down.
# Usage: ./load_jtag.sh [build dir]     (hw_server must run on oldgamer: hw_server -d -s TCP::3121)
set -e
cd "$(dirname "$0")"
[ -n "$1" ] && export KU_BUILD="$1"
BDF=${KU5P_BDF:-0000:01:00.0}
[ -f "${KU_BUILD:-build}/top.bit" ] || { echo "no ${KU_BUILD:-build}/top.bit"; exit 1; }
ssh oldgamer "echo 1 | sudo tee /sys/bus/pci/devices/$BDF/remove >/dev/null || true"
rc=0
/opt/Xilinx/Vivado/2024.2/bin/vivado -mode batch -nojournal -nolog -source program.tcl -tclargs 192.168.0.215:3121 || rc=$?
sleep 1
ssh oldgamer "echo 1 | sudo tee /sys/bus/pci/rescan >/dev/null; lspci -d 10ee: -nn"
exit $rc
