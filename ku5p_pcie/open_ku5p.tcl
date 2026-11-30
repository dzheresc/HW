# Open the KU5P's JTAG target on a (remote) hw_server; the oldgamer hw_server also serves the K7's cable.
# The target is the one whose name ends in the KU5P cable serial, KU5P_JTAG_SERIAL (env; default
# 13620207920da2, the KU5P's Platform Cable since 2026-11-30), matched as the last path component in any
# case. Exactly one must match, and it must hold an xcku5p; otherwise this fails and opens nothing else:
# there is no fallback to other targets, so a wrong serial or a missing cable never touches the K7's chain.
proc open_ku5p {url} {
  set serial [expr {[info exists ::env(KU5P_JTAG_SERIAL)] ? $::env(KU5P_JTAG_SERIAL) : "13620207920da2"}]
  open_hw_manager
  connect_hw_server -url $url
  set ts [lsearch -all -inline -nocase -glob [get_hw_targets] "*/$serial"]   ;# last path component, any case
  if {[llength $ts] != 1} {
    error "JTAG target with serial $serial: found [llength $ts] on $url (targets: [get_hw_targets])"
  }
  open_hw_target [lindex $ts 0]
  set dev [lindex [get_hw_devices -quiet xcku5p*] 0]
  if {$dev eq ""} { close_hw_target; error "no xcku5p on the target with serial $serial" }
  current_hw_device $dev
  puts "KU5P ([get_property PART $dev]) on target [lindex $ts 0]"
  return $dev
}
