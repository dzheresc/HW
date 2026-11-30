# Open the hw_server target that holds the KU5P (the oldgamer hw_server also serves the K7's cable).
# The target is picked by its cable serial, KU5P_JTAG_SERIAL (env; default 13620207920da2, the KU5P's
# Platform Cable since 2026-11-30), and must hold an xcku5p; without a match on the serial, every
# target is scanned for an xcku5p (never the first target blindly).
proc open_ku5p {url} {
  set serial [expr {[info exists ::env(KU5P_JTAG_SERIAL)] ? $::env(KU5P_JTAG_SERIAL) : "13620207920da2"}]
  open_hw_manager
  connect_hw_server -url $url
  set targets [get_hw_targets]
  set pref [lsearch -all -inline $targets *$serial*]
  foreach t [concat $pref [lsearch -all -inline -not $targets *$serial*]] {
    open_hw_target $t
    set dev [lindex [get_hw_devices -quiet xcku5p*] 0]
    if {$dev ne ""} {
      current_hw_device $dev
      puts "KU5P ([get_property PART $dev]) on target $t[expr {[string match *$serial* $t] ? {} : { (serial not matched!)}}]"
      return $dev
    }
    close_hw_target $t
  }
  error "No xcku5p on any JTAG target of $url (wanted serial $serial)"
}
