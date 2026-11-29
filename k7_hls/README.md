# k7_hls: Vitis HLS bring-up (xc7k325t board (K7), PCIe Gen2 x4, 10ee:7022, ID K7PC, VERSION 0x00070000)

A small Vitis HLS kernel behind PCIe BAR0, checked against its C model from the host.
Built on the PCIe part of `k7_echo` (flash programmer, REBOOT); no 10G, no JTAG-to-AXI.

- `hls/hls_test.cpp`: `buf[i] = buf[i] * key + i` for `i < n` over a 64-word buffer, returns a
  rotate-xor checksum. One `s_axilite` slave for control, arguments and the buffer
  (0x00 control, 0x10 return, 0x18 n, 0x20 key, 0x100..0x1FF buf). Loop II=2 (the buffer's RAM
  port does the read and the write), 139 cycles per call, estimated Fmax 349 MHz at the 250 MHz target.
- `hls/tb.cpp`: C testbench for csim and C/RTL cosim. `hls_test.h` holds the model shared with the host tool.
- `rtl/bus2axil.v`: register bus to AXI4-Lite master; BAR0 0xC00..0xFFF goes to the kernel, the rest
  to `spi_regs` as before.
- `host/hlstest.cpp`: `sudo ./hlstest -b k7 [iterations]` writes a random buffer, `n` and `key`, starts the
  kernel, polls ap_done, compares checksum and buffer with the model.

## Build

    hls/run_hls.sh xc7k325tffg676-2 4.0 14-27 1     # Docker; or natively: HLS_PART=xc7k325tffg676-2 HLS_NS=4.0 vitis-run --mode hls --tcl hls/run_hls.tcl
    vivado -mode batch -source build.tcl
    g++ -O2 -std=c++23 -static -Ihls -o host/hlstest host/hlstest.cpp

`vitis-run` takes no Tcl arguments, so `run_hls.tcl` reads the part and clock from the environment.
csim/cosim need make and gcc (installed on the VM since 2026-11-29; before that, Docker).


## Load

Volatile over JTAG: `vivado -mode batch -source program.tcl -tclargs 192.168.0.215:3121` (remove 02:00.0 first, rescan after). Both SFP links are down while it runs.

## Results (2026-11-29, Vivado/Vitis 2024.2)

HLS: csim PASS, cosim PASS. Vivado: WNS +0.621 ns, 0 critical warnings, 2.5k LUTs, build 3 min 42 s.
Hardware: JTAG load and boot from flash: 10,000 calls, 0 failed, 2.70 us per call (start to done seen, PCIe polling).
