// KU5P MultiBoot flash layout (README, MultiBoot): the one place the slot boundary is set.
// Golden-first: power-on and REBOOT "BOOT" load the golden at 0; REBOOT "UPDT" starts the update slot.
// WBSTAR for SPI is the flash byte address (RS bits 0), as Vivado writes NEXT_CONFIG_ADDR.
// fpgaflash (ku5p_pcie/host/fpgaflash.cpp, kUpdate) must hold the same value: build.tcl checks it,
// and fpgaflash compares it with the running design's MBADDR register (BAR0 0x038).
`define MB_GOLDEN_ADDR 32'h0000_0000
`define MB_UPDATE_ADDR 32'h0052_0000
