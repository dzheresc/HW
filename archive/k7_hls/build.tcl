# Non-project build: vivado -mode batch -source build.tcl   (Vivado 2024.2)
# Needs the HLS Verilog first: hls/run_hls.sh xc7k325tffg676-2 4.0 <cpus> <node>
#   (or, on the VM without make/gcc, csynth only: HLS_PART=xc7k325tffg676-2 HLS_NS=4.0 HLS_SYNTH=1
#    vitis-run --mode hls --tcl hls/run_hls.tcl)
set d [file normalize [file dirname [info script]]]
cd $d
set hv [glob -nocomplain $d/hls/prj/sol/syn/verilog/*.v]
if {[llength $hv] == 0} { error "no HLS Verilog in hls/prj/sol/syn/verilog: run hls/run_hls.sh first" }
file mkdir build
create_project -in_memory -part xc7k325tffg676-2
read_ip [list $d/ip/pcie_x4/pcie_x4.xci]
set_property generate_synth_checkpoint false [get_files *.xci]
generate_target all [get_ips]
read_verilog [concat [glob $d/rtl/*.v] $hv]
read_xdc $d/top.xdc
synth_design -top top
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -file build/timing.rpt
report_utilization -file build/util.rpt
report_drc -file build/drc.rpt
write_bitstream -force build/top.bit
write_cfgmem -force -format bin -interface SPIx4 -size 32 -loadbit "up 0x0 build/top.bit" -file build/top.bin
