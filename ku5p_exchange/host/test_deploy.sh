#!/bin/bash
# test_deploy.sh - deploy.sh in --local mode (no remote host). Byte-identical in both host folders.
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/deploy-test.XXXXXX"); trap 'rm -rf "$W"' EXIT
fails=0; pass() { echo "PASS  $1"; }; fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }
tools=$(ls "$HERE"/build 2>/dev/null | grep -E '^(exlog|exctl|trlog|trctl)$' | tr '\n' ' ')
[ -n "$tools" ] || { echo "build first (make)"; exit 1; }
out=$("$HERE/deploy.sh" -n --local "$W" 2>&1); rc=$?
[ $rc = 0 ] && [ ! -d "$W/hwtools" ] && grep -q 'would copy' <<< "$out" && pass "-n: lists, copies nothing" || fail "dry run" "$out"
out=$("$HERE/deploy.sh" --local "$W" 2>&1); rc=$?
ok=1; for t in $tools; do cmp -s "$HERE/build/$t" "$W/hwtools/bin/$t" && [ -x "$W/hwtools/bin/$t" ] || ok=0; done
[ $rc = 0 ] && [ $ok = 1 ] && [ -z "$(ls -A "$W/hwtools/bin" | grep '^\.')" ] && pass "install: $tools byte-identical, executable, no temp files" || fail "install" "rc $rc: $out"
before=$(sha256sum "$W"/hwtools/bin/* | sort)
out=$(DEPLOY_TEST_CORRUPT=1 "$HERE/deploy.sh" --local "$W" 2>&1); rc=$?
after=$(sha256sum "$W"/hwtools/bin/* | sort)
[ $rc = 1 ] && grep -q 'FAIL .*sha256 on .* not installed' <<< "$out" && [ "$before" = "$after" ] && [ -z "$(ls -A "$W/hwtools/bin" | grep '^\.')" ] \
  && pass "corrupted copy: refused, installed binaries unchanged, temp removed" || fail "corrupt" "rc $rc: $out"
echo "$fails failed"; exit $fails
