# Shows how Vivado 2024.2 encodes the MultiBoot settings for xcku5p (decode the outputs with mbparse.py).
# The bitstreams are a one-gate design on arbitrary pins: NEVER load or flash them. Run in a scratch dir:
#   vivado -mode batch -source <this> (with mb_encoding_t.v copied next to it as t.v)
# Result 2026-11-29: NEXT_CONFIG_ADDR 0x800000 + NEXT_CONFIG_REBOOT -> WBSTAR 00800000 + CMD IPROG right after
# the sync word (byte address, no shift); CONFIGFALLBACK ENABLE -> no change in the packet stream;
# TIMER_CFG 0x10000 -> TIMER 40010000; IDCODE 04a62093.
read_verilog t.v
synth_design -top t -part xcku5p-ffvb676-1-e
set_property PACKAGE_PIN J12 [get_ports c]; set_property PACKAGE_PIN J11 [get_ports q]
set_property IOSTANDARD LVCMOS18 [get_ports {c q}]
set_property CONFIG_VOLTAGE 1.8 [current_design]; set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 51.0 [current_design]; set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
place_design; route_design
# A: golden header style (jump to 0x800000)
set_property BITSTREAM.CONFIG.NEXT_CONFIG_ADDR 0x00800000 [current_design]
set_property BITSTREAM.CONFIG.NEXT_CONFIG_REBOOT ENABLE [current_design]
write_bitstream -force a_jump.bit
# B: update image (fallback on, no jump)
set_property BITSTREAM.CONFIG.NEXT_CONFIG_REBOOT DISABLE [current_design]
reset_property BITSTREAM.CONFIG.NEXT_CONFIG_ADDR [current_design]
set_property BITSTREAM.CONFIG.CONFIGFALLBACK ENABLE [current_design]
write_bitstream -force b_update.bit
# C: B plus a watchdog
set_property BITSTREAM.CONFIG.TIMER_CFG 0x00010000 [current_design]
write_bitstream -force c_timer.bit
# D: plain (as today)
reset_property BITSTREAM.CONFIG.TIMER_CFG [current_design]
reset_property BITSTREAM.CONFIG.CONFIGFALLBACK [current_design]
write_bitstream -force d_plain.bit
