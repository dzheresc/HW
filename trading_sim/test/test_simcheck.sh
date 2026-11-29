#!/bin/bash
# test_simcheck.sh SIMCHECK LOG_DIR [TRADER_PORT]: simcheck must pass the clean logs and catch each corruption with the
# right check (one planted corruption per check, all 22 checks). TRADER_PORT is the trader's source port in the logs (29200 for run.sh logs). Also runs test_layout.py.
set -u
SC=$1 LOGS=$2 TP=${3:-29200} HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d /tmp/simcheck_test.XXXXXX)
fail=0
run() { "$SC" --trader-port "$TP" "$1/exsim.log" "$1/trsim.log" "$1/flow.log" "$1/md.log" > "$T/out.txt" 2>&1; }
run "$LOGS"; rc=$?
if [ $rc = 0 ]; then echo "PASS clean logs: exit 0"; else echo "FAIL clean logs: exit $rc"; fail=1; fi
while read -r mut check; do
  [ -z "$mut" ] && continue
  python3 "$HERE/mutate.py" "$LOGS" "$T/$mut" "$mut" "$TP" || { echo "FAIL $mut: mutation not applied"; fail=1; continue; }
  run "$T/$mut"; rc=$?
  if [ $rc = 1 ] && grep -q "^  $check .*VIOLATION" "$T/out.txt"; then echo "PASS $mut: exit 1, '$check' flagged"
  else echo "FAIL $mut: exit $rc, '$check' $(grep -c "^  $check .*VIOLATION" "$T/out.txt") flagged"; fail=1; fi
done <<'LIST'
dup_fill duplicate-counted fill
missing_fill trader fills = exchange fills
lost_md_add exchange MD vs L3 replay
crossed crossed book
md_seq exchange MD seq
pos_limit |pos| <= max_pos
lost_record log records lost
socket_drop socket drops
pos_final position = exchange fills
drop_resting_e fill consistency
clear_resting exchange CLEAR
oe_gap OE responses complete
md_gap MD gaps = 0
client_l3 client L3 check
client_timeout client timeouts
client_cleanup client cleanup
ex_drop exchange transport drop
tr_drop trader transport drop
tif_day trader order
mixed mixed components
rate_burst trader rate
fault_record test faults injected
LIST
python3 "$HERE/test_layout.py" "$SC" || fail=1
rm -rf "$T"
exit $fail
