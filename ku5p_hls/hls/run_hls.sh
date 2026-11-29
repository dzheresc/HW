#!/bin/sh
# Full HLS flow (csim, csynth, cosim) in Docker: the VM has no make/gcc. Usage: hls/run_hls.sh <part> <ns> <cpus> <mem node>
cd "$(dirname "$0")"
docker run --rm --cpuset-cpus=$3 --cpuset-mems=$4 -u $(id -u):$(id -g) -e HOME=/tmp \
  -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro -v /opt/Xilinx:/opt/Xilinx:ro \
  -e HLS_PART=$1 -e HLS_NS=$2 -v "$PWD":/w -w /w node:22-bookworm bash -c \
  "mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && export LD_LIBRARY_PATH=/tmp/lib && \
   source /opt/Xilinx/Vitis/2024.2/settings64.sh >/dev/null 2>&1; vitis-run --mode hls --tcl run_hls.tcl > hls.out 2>&1"
rc=$?
grep -E "^(PASS|FAIL)|CSim done|co-simulation finished|Estimated Fmax|ERROR" hls.out
exit $rc
