#!/bin/bash
# deploy.sh - copy this folder's host tools (ku5p_exchange: exlog exctl; k7_trader: trlog trctl) to
# ~/hwtools/bin on a lab host, with a sha256 check. scp only: nothing is built on the target.
# Byte-identical copies in ku5p_exchange/host/ and k7_trader/host/.
#   ./deploy.sh [-n] [HOST]        default HOST oldgamer; -n = show what would be copied
#   ./deploy.sh --local DIR        same steps into a local directory (tests)
# Build first (on the build VM): see Makefile. Exit code: 0 ok, 1 a check failed, 2 usage.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
case "$(basename "$(dirname "$HERE")")" in
  ku5p_exchange) TOOLS="exlog exctl" ;;
  k7_trader) TOOLS="trlog trctl" ;;
  *) echo "deploy.sh: run it from ku5p_exchange/host or k7_trader/host" >&2; exit 2 ;;
esac
DRY=0; HOST=oldgamer; LOCAL=""
while [ $# -gt 0 ]; do
  case "$1" in
    -n) DRY=1 ;;
    --local) LOCAL=${2:?--local needs a directory}; shift ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    -*) echo "deploy.sh: unknown option $1" >&2; exit 2 ;;
    *) HOST=$1 ;;
  esac
  shift
done
DEST=hwtools/bin                       # relative to $HOME on the target
if [ -n "$LOCAL" ]; then
  run() { (cd "$LOCAL" && sh -c "$1"); }        # the same remote steps, run locally
  put() {                                       # DEPLOY_TEST_CORRUPT=1: damage the copy (tests)
    cp "$1" "$LOCAL/$2" && { [ "${DEPLOY_TEST_CORRUPT:-0}" = 1 ] && printf x >> "$LOCAL/$2"; true; }
  }
else
  run() { ssh -o BatchMode=yes "$HOST" "$1"; }
  put() { scp -q "$1" "$HOST:$2"; }
fi
where=${LOCAL:-$HOST}

files=""
for t in $TOOLS; do
  f=$HERE/build/$t
  if [ ! -x "$f" ]; then echo "skip  $t: build/$t not built (make)"; continue; fi
  if ! file -b "$f" | grep -q 'statically linked'; then echo "FAIL  $t: not a static binary"; exit 1; fi
  files="$files $t"
done
[ -n "$files" ] || { echo "deploy.sh: nothing to deploy"; exit 1; }
if [ $DRY = 1 ]; then
  for t in $files; do echo "would copy build/$t ($(sha256sum "$HERE/build/$t" | cut -c1-16)) -> $where:~/$DEST/$t"; done
  exit 0
fi
run "mkdir -p $DEST" || { echo "FAIL  cannot create ~/$DEST on $where"; exit 1; }
rc=0
for t in $files; do
  want=$(sha256sum "$HERE/build/$t" | cut -d' ' -f1)
  put "$HERE/build/$t" "$DEST/.$t.new" || { echo "FAIL  $t: copy failed"; rc=1; continue; }
  got=$(run "sha256sum $DEST/.$t.new" | cut -d' ' -f1)
  if [ "$got" != "$want" ]; then
    echo "FAIL  $t: sha256 on $where is ${got:-?}, expected $want; not installed"
    run "rm -f $DEST/.$t.new"; rc=1; continue
  fi
  # Atomic replace: a running copy keeps its inode; the next start gets the new binary.
  run "chmod 755 $DEST/.$t.new && mv -f $DEST/.$t.new $DEST/$t" || { echo "FAIL  $t: install failed"; rc=1; continue; }
  echo "ok    $t -> $where:~/$DEST/$t  sha256 ${want:0:16}"
done
exit $rc
