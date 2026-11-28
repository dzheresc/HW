# k7_link: test both 10G links (xc7k325t board)

Both SFP+ cages run 10GBASE-R (license-free PCS from `k7_cap`) with a verilog-ethernet 10G MAC
and a small line-rate responder. The card only ever **replies**; it never starts traffic.

| port | cage | connected to | IP | MAC |
|---|---|---|---|---|
| A | SFP A (GTX X0Y7) | KU5P x8 card, QSFP breakout lane 1 (`ku5p_10g`, 10.20.0.2 planned) | 10.20.0.1 | 02:4B:37:00:00:6E |
| B | SFP B (GTX X0Y6) | zlab ConnectX-3 Pro port B (`ens6d1`), direct DAC | 10.10.0.1 | 02:4B:37:00:01:01 |

Answered: ARP requests for the port's IP, ping (unicast, up to a 9000-byte MTU), UDP to port 7
(datagram comes back, ports swapped). Everything else is dropped. Not checked: IP header and
ICMP/UDP checksums (the FCS is). No gateway, no ARP requests: replies go to the MAC that asked.

Kept from k7_cap: PCIe Gen2 x4 (10ee:7022), BAR0 flash programmer and REBOOT, JTAG-to-AXI.
Dropped: packet capture / DMA. VERSION is 0x00050000; `k7cap` does not work on this bitstream.

LEDs: 0 heartbeat, 1 PCIe link, 2 A link, 3 A activity, 4 B link, 5 B activity. "Link" = block
lock, low BER, and no local/remote faults in the last second.

BAR0 (read-only): port A at 0x200, port B at 0x240: +00 rx good, +04 bad FCS, +08 bad frames,
+0C RX FIFO drops, +10 ARP replies, +14 ping replies, +18 UDP replies, +1C TX frames, +20 IP,
+24/+28 MAC, +2C link.

## Build and simulate (Vivado 2024.2)

    sh sim/run_sim.sh                                                       # prints PASS
    C:\Xilinx\Vivado\2024.2\bin\vivado.bat -mode batch -source build.tcl    # build/top.bit, build/top.bin

`ip/*.xci` came from k7_cap (2017.4) and were upgraded once with `upgrade_ip.tcl`. Rerun it if Vivado reports a read-only `generate_synth_checkpoint`
(the IP revision differs between 2024.2 installs: rev 22 on Windows, rev 23 on Linux).

## Test

Host on port B, once (any free address in 10.10.0.0/24; replace `<iface>`):

    sudo ip addr add 10.10.0.2/24 dev <iface> && sudo ip link set <iface> up

Then `ping 10.10.0.1` from the port B host. Port A is a point-to-point link to the KU5P (10.20.0.0/24);
until 2026-11-28 it was 192.168.0.110 on a switch.
On zlab, port B is permanent: `/etc/netplan/61-10g-fpga.yaml` puts 10.10.0.2/24 on `ens6d1`.
Load: `sudo ping -f -s 1472 10.10.0.1`. Counters on the shed PC: `sudo ~/k7_link/k7link 1`.

Built 2026-11-25 (2024.2): WNS +0.418 ns, WHS +0.040 ns, 12.6k LUTs, 24.5 BRAM. Simulation PASS.

Run on hardware 2026-11-27 (the 2024.2 rebuild loaded by JTAG on oldgamer; SFP B only, from zlab
ens6; counters from `k7link`):
- 20 pings to 10.10.0.1: 20 replies, plus 1 ARP reply (21 frames sent).
- 20 pings to another MAC: counted as received, not answered.
- 1 625 404 frames of 1514 B at 9.84 Gb/s (zlab `echo10g`, 2 s): "rx good" rose by exactly
  1 625 404, with 0 bad FCS and 0 FIFO drops.

SFP A was not tested.

## Load

Volatile (JTAG, flash untouched; a `fpgaflash -b k7 reboot` or power cycle returns to the flash image):

    ssh shed 'echo 1 | sudo tee /sys/bus/pci/devices/0000:02:00.0/remove'
    C:\Xilinx\Vivado\2024.2\bin\vivado.bat -mode batch -source C:\develop\k7_link\program.tcl
    ssh shed 'echo 1 | sudo tee /sys/bus/pci/rescan'

To flash instead: `sudo ~/ku5p_pcie/bin/fpgaflash -b k7 write ~/k7_link/top.bin`, then `... -b k7 reboot`.
Back to capture: write `~/k7_cap/top_reboot.bin` the same way.


Vivado 2024.2 rebuild, 2026-11-27 (agentic VM, `timed_build.sh`, one NUMA node, nothing loaded or flashed): upgrade_ip 32 s (IP rev 22 -> 23), build 23 min 40 s. WNS +0.371 ns, WHS +0.032 ns, 12.6k LUTs, 0 critical warnings.

Port A moved to 10.20.0.1 (KU5P link), 2026-11-28: rebuilt with Vivado 2024.2 on the VM (node 1), upgrade_ip 19 s,
build 22 min 12 s, WNS +0.389 ns, WHS +0.030 ns, 12.6k LUTs, 0 critical warnings. Loaded by JTAG (flash still holds k7_cap).
- SFP B, from zlab CX3 port B: ARP and ping answered, 1472-byte pings too, RTT ~0.07 ms.
- SFP A, KU5P on `ku5p_10g` (VER 0x000A0001, idles only, no MAC yet): block lock, no faults, RX PCS clock
  156 250 349 Hz, 156.25 M idles/s. No frames to answer yet.
- Before the KU5P had a 10G image, SFP A showed block lock with 0 idles/s and RX clock -730 ppm: a false
  lock on an unconfigured GTY TX. `k7link` still printed LINK UP, so check idles/s and clock, not only "LINK UP".
