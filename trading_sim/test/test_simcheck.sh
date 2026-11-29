#!/bin/bash
# test_simcheck.sh SIMCHECK LOG_DIR: simcheck must pass the clean logs and catch each corruption with the right check.
set -u
SC=$1 LOGS=$2 HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d /tmp/simcheck_test.XXXXXX)
fail=0
run() { "$SC" "$1/exsim.log" "$1/trsim.log" "$1/flow.log" "$1/md.log" > "$T/out.txt" 2>&1; }
run "$LOGS"; rc=$?
if [ $rc = 0 ]; then echo "PASS clean logs: exit 0"; else echo "FAIL clean logs: exit $rc"; fail=1; fi
while read -r mut check; do
  [ -z "$mut" ] && continue
  python3 "$HERE/mutate.py" "$LOGS" "$T/$mut" "$mut" || { echo "FAIL $mut: mutation not applied"; fail=1; continue; }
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
LIST
rm -rf "$T"
exit $fail
