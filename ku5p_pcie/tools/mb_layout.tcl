# Combined 16 MB MultiBoot flash image, for checking the layout offline (Vivado checks overlap and
# size; the .prm lists the address ranges). fpgaflash writes the slots one at a time from the single
# slot .bin files instead (fpgaflash -s golden|update write ...), so this image is not written as is.
#   vivado -mode batch -source tools/mb_layout.tcl -tclargs build_golden/top.bit build_update/top.bit out/mb16
# Writes out/mb16.bin and out/mb16.prm. Check with: python3 -I tools/mbparse.py out/mb16.bin --scan
# The update address comes from rtl/mb_layout.vh.
lassign $argv golden update out
if {$out eq ""} { error "usage: mb_layout.tcl GOLDEN.bit UPDATE.bit OUT_BASENAME" }
set fh [open [file dirname [file normalize [info script]]]/../rtl/mb_layout.vh]; set lay [read $fh]; close $fh
if {![regexp {MB_UPDATE_ADDR\s+32'h([0-9A-Fa-f_]+)} $lay -> ua]} { error "MB_UPDATE_ADDR not found" }
set ua [format 0x%08x [expr {"0x[string map {_ {}} $ua]"}]]
file mkdir [file dirname $out]
write_cfgmem -force -format bin -size 16 -interface SPIx4 \
  -loadbit "up 0x00000000 $golden up $ua $update" $out.bin
puts "LAYOUT DONE $out.bin"
