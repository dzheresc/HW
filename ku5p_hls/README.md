# ku5p_hls: Vitis HLS bring-up (KU5P x8 card, PCIe Gen3 x8, 10ee:9021, ID KUPC, VERSION 0x000B0000)

A small Vitis HLS kernel behind PCIe BAR0, checked against its C model from the host.
Built on `ku5p_pcie`: `pcie_cq_pio.v`, `spi_regs.v`, `fpga_reboot.v`, the PCIe IP settings and the PCIe/flash pins are identical to `ku5p_10g`; no QSFP, no JTAG-to-AXI.

- `hls/hls_test.cpp`: `buf[i] = buf[i] * key + i` for `i < n` over a 64-word buffer, returns a
  rotate-xor checksum. One `s_axilite` slave for control, arguments and the buffer
  (0x00 control, 0x10 return, 0x18 n, 0x20 key, 0x100..0x1FF buf). Loop II=2 (the buffer's RAM
  port does the read and the write), 139 cycles per call, estimated Fmax 373 MHz at the 250 MHz target.
- `hls/tb.cpp`: C testbench for csim and C/RTL cosim. `hls_test.h` holds the model shared with the host tool.
- `rtl/bus2axil.v`: register bus to AXI4-Lite master; BAR0 0xC00..0xFFF goes to the kernel, the rest
  to `spi_regs` as before.
- `host/hlstest.cpp`: `sudo ./hlstest -b ku5p [iterations]` writes a random buffer, `n` and `key`, starts the
  kernel, polls ap_done, compares checksum and buffer with the model.

## Build

    hls/run_hls.sh xcku5p-ffvb676-1-e 4.0 14-27 1     # Docker; or natively: HLS_PART=xcku5p-ffvb676-1-e HLS_NS=4.0 vitis-run --mode hls --tcl hls/run_hls.tcl
    vivado -mode batch -source build.tcl
    g++ -O2 -std=c++23 -static -Ihls -o host/hlstest host/hlstest.cpp

`vitis-run` takes no Tcl arguments, so `run_hls.tcl` reads the part and clock from the environment.
csim/cosim need make and gcc (installed on the VM since 2026-11-29; before that, Docker).
Run `gen_ip.tcl` once before `build.tcl`. `build.tcl` sets `generate_synth_checkpoint` on `pcie_ku.xci` only: its sub-core `ip_0/pcie_ku_gt.xci` is read-only, so `[get_files *.xci]` fails in 2024.2.

## Load

Originally the card had no JTAG cable and this design went into flash (`fpgaflash -b ku5p write`, `verify`, `reboot`), with `ku5p_10g` put back afterwards. Since 2026-11-30 the KU5P has a JTAG cable, so load this design over JTAG instead. The flash has held ku5p_exchange since 2026-12-01; don't overwrite it. All four QSFP links are down while it runs.

## Results (2026-11-29, Vivado/Vitis 2024.2)

HLS: csim PASS, cosim PASS. Vivado: WNS +0.754 ns, 0 critical warnings, build 8 min 50 s.
Hardware: booted from flash: 10,000 calls, 0 failed, 1.53 us per call.
