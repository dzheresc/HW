#!/bin/bash
# Run the behavioural sims and print a PASS/FAIL table (default: the root projects; pass archive/<p> for archived ones):
#   - each <project>/sim/run_sim.sh with Vivado 2024.2 xsim, in the node:22-bookworm container (the VM has no gcc)
#     (ku5p_10g runs twice: tb_link and tb_lat)
#   - archive/k7_host_ram/sim/run.sh (Verilator, only when named) in hw-verilator:1 (~/work/lab-import/docker/hw-verilator)
# Usage: ./run_all_sims.sh <numa node 0|1> [project ...]     (default: all root projects)
# Every job runs on a copy of its project's tracked and untracked, non-ignored files, so sim outputs never land in the
# tree. The jobs run in parallel inside the node's CPU set. Logs: $OUT (default: a fresh mktemp dir), one per job.
# A job passes when it exits 0 (the run_sim.sh scripts exit 1 on a TB or simulator failure). As a backstop, a job that
# prints no PASS line, or any line containing FAIL, fails too.
set -u
case "${1:-}" in
  0) CPUS=0-13 ;;
  1) CPUS=14-27 ;;
  *) echo "usage: $0 <numa node 0|1> [project ...]" >&2; exit 2 ;;
esac
NODE=$1; shift
R=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$(mktemp -d /tmp/run_all_sims.XXXXXX)}
VIVADO=${VIVADO:-/opt/Xilinx/Vivado/2024.2}
PIN="--cpuset-cpus=$CPUS --cpuset-mems=$NODE"
mkdir -p "$OUT"

# jobs: "name project command"
JOBS=()
if [ $# -gt 0 ]; then PROJS="$*"; else PROJS=$(cd "$R" && ls -d */sim/run_sim.sh */sim/run.sh 2>/dev/null | cut -d/ -f1 | sort -u); fi
for p in $PROJS; do
  if [ -f "$R/$p/sim/run_sim.sh" ]; then
    if [ "${p##*/}" = ku5p_10g ]; then JOBS+=("$p:tb_link $p sh ./run_sim.sh tb_link" "$p:tb_lat $p sh ./run_sim.sh tb_lat")
    else JOBS+=("$p $p sh ./run_sim.sh"); fi
  elif [ -f "$R/$p/sim/run.sh" ] && [ "${p##*/}" = k7_host_ram ]; then JOBS+=("$p $p bash ./run.sh")
  else echo "skip $p: no sim/run_sim.sh" >&2; fi
done

run_job() {   # name project cmd...
  local name=$1 p=$2; shift 2
  local log="$OUT/${name//[:\/]/_}.log" w="$OUT/work/${name//[:\/]/_}" t0=$(date +%s) rc
  mkdir -p "$w"
  (cd "$R" && git ls-files -co --exclude-standard -z -- "$p" | tar -c --null -T - -f -) | tar -x -C "$w"
  if [ "${p##*/}" = k7_host_ram ]; then
    docker run --rm $PIN -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$w/$p:/w:ro" -w /w/sim hw-verilator:1 \
      bash -c "$*" > "$log" 2>&1
  else
    docker run --rm $PIN -u "$(id -u):$(id -g)" -e HOME=/tmp \
      -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro -v /opt/Xilinx:/opt/Xilinx:ro \
      -v "$w/$p:/w" -w /w/sim node:22-bookworm bash -c \
      "mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 &&
       export LD_LIBRARY_PATH=/tmp/lib PATH=$VIVADO/bin:\$PATH VIVADO_BIN=$VIVADO/bin && $*" > "$log" 2>&1
  fi
  rc=$?
  local res=FAIL
  if [ $rc = 0 ] && ! grep -q 'FAIL' "$log" && grep -qE '(^|run_sim: )(TB )?PASS' "$log"; then res=PASS; fi
  printf '%s %s %s %s\n' "$name" "$res" "$rc" "$(( $(date +%s) - t0 ))" > "$OUT/${name//[:\/]/_}.res"
}

echo "node $NODE (cpus $CPUS), ${#JOBS[@]} jobs, logs in $OUT"
T0=$(date +%s)
for j in "${JOBS[@]}"; do set -- $j; run_job "$@" & done
wait

printf '\n%-22s %-5s %3s %6s\n' JOB RESULT RC SECS
fail=0
for j in "${JOBS[@]}"; do
  set -- $j; f="$OUT/${1//[:\/]/_}.res"
  if [ -f "$f" ]; then read -r n res rc s < "$f"; else n=$1 res=FAIL rc=? s=?; fi
  printf '%-22s %-5s %3s %6s\n' "$n" "$res" "$rc" "$s"
  [ "$res" = PASS ] || fail=1
done
echo "total $(( $(date +%s) - T0 ))s; $([ $fail = 0 ] && echo 'ALL PASS' || echo 'SOME FAILED, see logs')"
rm -rf "$OUT/work"
exit $fail
