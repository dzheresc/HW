#!/bin/bash
# remote.sh HOST [-c CONFIG] [-o LOCAL_OUT]: run trading_sim natively on a build-pool host (zlab: g++, no Xilinx).
# Copies only what the run needs to a fresh ~/build/tsim-XXXX, refuses to start if the host is busy (load > 2),
# runs under nice, fetches the output back and removes the remote directory. OEC_DIR as for run.sh.
set -u
HOST=$1; shift
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/.." && pwd)
CONFIG=$HERE/configs/default.conf; OUT=""
while [ $# -gt 0 ]; do
  case $1 in -c) CONFIG=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;; -o) OUT=$2; shift 2 ;;
             *) echo "usage: $0 HOST [-c CONFIG] [-o OUT]" >&2; exit 2 ;; esac
done
OEC_DIR=$(cd "${OEC_DIR:-$ROOT/order_client}" && pwd)
[ -n "$OUT" ] || OUT=$(mktemp -d /tmp/trading_sim.XXXXXX)
mkdir -p "$OUT"
load=$(ssh -o BatchMode=yes "$HOST" 'cut -d" " -f1 /proc/loadavg') || exit 2
awk -v l="$load" 'BEGIN { exit !(l > 2) }' && { echo "remote.sh: $HOST is busy (load $load), not starting" >&2; exit 2; }
R=$(ssh -o BatchMode=yes "$HOST" 'mkdir -p ~/build && mktemp -d ~/build/tsim-XXXX') || exit 2
echo "remote.sh: $HOST:$R (load $load)"
tar -C "$ROOT" -c ku5p_exchange/model ku5p_exchange/include k7_trader/model k7_trader/include trading_sim \
  --exclude='*/build' | ssh -o BatchMode=yes "$HOST" "tar -C $R -x"
tar -C "$(dirname "$OEC_DIR")" -c --exclude=build "$(basename "$OEC_DIR")" | ssh -o BatchMode=yes "$HOST" "mkdir -p $R/oec && tar -C $R/oec -x"
scp -q "$CONFIG" "$HOST:$R/run.conf"
ssh -o BatchMode=yes "$HOST" "cd $R && OEC_DIR=$R/oec/$(basename "$OEC_DIR") ./trading_sim/run.sh --native -c $R/run.conf -o $R/out"
RC=$?
ssh -o BatchMode=yes "$HOST" "tar -C $R/out -c --exclude=build ." | tar -C "$OUT" -x
ssh -o BatchMode=yes "$HOST" "rm -rf $R"
echo "remote.sh: output in $OUT, exit $RC"
exit $RC
