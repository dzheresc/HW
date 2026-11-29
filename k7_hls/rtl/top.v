// k7_hls: Vitis HLS bring-up on the xc7k325t board. The HLS kernel hls_test (hls/) sits behind
// BAR0 0xC00..0xFFF through an AXI4-Lite bridge (bus2axil.v). The rest is the PCIe part of
// k7_echo: Gen2 x4 endpoint (10ee:7022), BAR0 flash programmer and REBOOT register (spi_regs.v,
// VERSION 0x00070000). No 10G (both SFP links stay down while this image runs), no JTAG-to-AXI.
//
// LEDs: 0 heartbeat (sys clk)  1 PCIe link up  2 off  3 HLS interrupt seen (sticky; needs
//       GIE and IER set)  4 SPI busy  5 heartbeat (user clk)
`default_nettype none
module top (
  input  wire       sys_clk,        // 100 MHz board oscillator
  output wire [5:0] led,

  input  wire       pcie_perst_n,
  input  wire       pcie_refclk_p,
  input  wire       pcie_refclk_n,
  input  wire [3:0] pci_exp_rxp,
  input  wire [3:0] pci_exp_rxn,
  output wire [3:0] pci_exp_txp,
  output wire [3:0] pci_exp_txn,

  output wire       flash_cs_n,     // FCS_B
  inout  wire [3:0] flash_dq        // D00..D03
);
  // ---------------- clocks / resets ----------------
  wire refclk;
  IBUFDS_GTE2 refclk_ibuf (.O(refclk), .ODIV2(), .CEB(1'b0), .I(pcie_refclk_p), .IB(pcie_refclk_n));
  wire perst_n;
  IBUF perst_ibuf (.I(pcie_perst_n), .O(perst_n));

  wire user_clk, user_reset, user_lnk_up;

  // power-on reset for the register block (independent of the link state)
  reg [7:0] por_cnt = 8'd0;
  wire por = ~por_cnt[7];
  always @(posedge user_clk) if (por) por_cnt <= por_cnt + 8'd1;

  // ---------------- PCIe core ----------------
  wire [63:0] rx_tdata;  wire [7:0] rx_tkeep;  wire rx_tlast, rx_tvalid, rx_tready;  wire [21:0] rx_tuser;
  wire [63:0] tx_tdata;  wire [7:0] tx_tkeep;  wire tx_tlast, tx_tvalid, tx_tready;
  wire [15:0] cfg_command, cfg_dcommand;
  wire [7:0] cfg_bus;  wire [4:0] cfg_dev;  wire [2:0] cfg_fn;
  wire [15:0] cfg_lstatus;
  wire [5:0] ltssm;  wire sel_rate;  wire [1:0] sel_width;  wire cfg_to_turnoff;
  reg turnoff_ok = 1'b0;
  always @(posedge user_clk) turnoff_ok <= cfg_to_turnoff;

  pcie_x4 pcie (
    .pci_exp_txp(pci_exp_txp), .pci_exp_txn(pci_exp_txn),
    .pci_exp_rxp(pci_exp_rxp), .pci_exp_rxn(pci_exp_rxn),
    .int_pclk_out_slave(), .int_pipe_rxusrclk_out(), .int_rxoutclk_out(), .int_dclk_out(),
    .int_mmcm_lock_out(), .int_userclk1_out(), .int_userclk2_out(), .int_oobclk_out(),
    .int_qplllock_out(), .int_qplloutclk_out(), .int_qplloutrefclk_out(), .int_pclk_sel_slave(4'b0),
    .user_clk_out(user_clk), .user_reset_out(user_reset), .user_lnk_up(user_lnk_up), .user_app_rdy(),
    .tx_buf_av(), .tx_cfg_req(), .tx_err_drop(),
    .s_axis_tx_tready(tx_tready), .s_axis_tx_tdata(tx_tdata), .s_axis_tx_tkeep(tx_tkeep),
    .s_axis_tx_tlast(tx_tlast), .s_axis_tx_tvalid(tx_tvalid), .s_axis_tx_tuser(4'b0),
    .tx_cfg_gnt(1'b1),
    .m_axis_rx_tdata(rx_tdata), .m_axis_rx_tkeep(rx_tkeep), .m_axis_rx_tlast(rx_tlast),
    .m_axis_rx_tvalid(rx_tvalid), .m_axis_rx_tready(rx_tready), .m_axis_rx_tuser(rx_tuser),
    .rx_np_ok(1'b1), .rx_np_req(1'b1),
    .fc_cpld(), .fc_cplh(), .fc_npd(), .fc_nph(), .fc_pd(), .fc_ph(), .fc_sel(3'b0),
    .cfg_mgmt_do(), .cfg_mgmt_rd_wr_done(),
    .cfg_status(), .cfg_command(cfg_command), .cfg_dstatus(), .cfg_dcommand(cfg_dcommand), .cfg_lstatus(cfg_lstatus),
    .cfg_lcommand(), .cfg_dcommand2(), .cfg_pcie_link_state(),
    .cfg_pmcsr_pme_en(), .cfg_pmcsr_powerstate(), .cfg_pmcsr_pme_status(), .cfg_received_func_lvl_rst(),
    .cfg_mgmt_di(32'd0), .cfg_mgmt_byte_en(4'd0), .cfg_mgmt_dwaddr(10'd0), .cfg_mgmt_wr_en(1'b0),
    .cfg_mgmt_rd_en(1'b0), .cfg_mgmt_wr_readonly(1'b0),
    .cfg_err_ecrc(1'b0), .cfg_err_ur(1'b0), .cfg_err_cpl_timeout(1'b0), .cfg_err_cpl_unexpect(1'b0),
    .cfg_err_cpl_abort(1'b0), .cfg_err_posted(1'b0), .cfg_err_cor(1'b0), .cfg_err_atomic_egress_blocked(1'b0),
    .cfg_err_internal_cor(1'b0), .cfg_err_malformed(1'b0), .cfg_err_mc_blocked(1'b0), .cfg_err_poisoned(1'b0),
    .cfg_err_norecovery(1'b0), .cfg_err_tlp_cpl_header(48'd0), .cfg_err_cpl_rdy(), .cfg_err_locked(1'b0),
    .cfg_err_acs(1'b0), .cfg_err_internal_uncor(1'b0),
    .cfg_trn_pending(1'b0), .cfg_pm_halt_aspm_l0s(1'b0), .cfg_pm_halt_aspm_l1(1'b0),
    .cfg_pm_force_state_en(1'b0), .cfg_pm_force_state(2'b00), .cfg_dsn(64'h0000_0001_0000_0EE1),
    .cfg_interrupt(1'b0), .cfg_interrupt_rdy(), .cfg_interrupt_assert(1'b0), .cfg_interrupt_di(8'd0),
    .cfg_interrupt_do(), .cfg_interrupt_mmenable(), .cfg_interrupt_msienable(), .cfg_interrupt_msixenable(),
    .cfg_interrupt_msixfm(), .cfg_interrupt_stat(1'b0), .cfg_pciecap_interrupt_msgnum(5'd0),
    .cfg_to_turnoff(cfg_to_turnoff), .cfg_turnoff_ok(turnoff_ok),
    .cfg_bus_number(cfg_bus), .cfg_device_number(cfg_dev), .cfg_function_number(cfg_fn),
    .cfg_pm_wake(1'b0), .cfg_pm_send_pme_to(1'b0),
    .cfg_ds_bus_number(8'd0), .cfg_ds_device_number(5'd0), .cfg_ds_function_number(3'd0),
    .cfg_mgmt_wr_rw1c_as_rw(1'b0),
    .cfg_msg_received(), .cfg_msg_data(), .cfg_bridge_serr_en(), .cfg_slot_control_electromech_il_ctl_pulse(),
    .cfg_root_control_syserr_corr_err_en(), .cfg_root_control_syserr_non_fatal_err_en(),
    .cfg_root_control_syserr_fatal_err_en(), .cfg_root_control_pme_int_en(),
    .cfg_aer_rooterr_corr_err_reporting_en(), .cfg_aer_rooterr_non_fatal_err_reporting_en(),
    .cfg_aer_rooterr_fatal_err_reporting_en(), .cfg_aer_rooterr_corr_err_received(),
    .cfg_aer_rooterr_non_fatal_err_received(), .cfg_aer_rooterr_fatal_err_received(),
    .cfg_msg_received_err_cor(), .cfg_msg_received_err_non_fatal(), .cfg_msg_received_err_fatal(),
    .cfg_msg_received_pm_as_nak(), .cfg_msg_received_pm_pme(), .cfg_msg_received_pme_to_ack(),
    .cfg_msg_received_assert_int_a(), .cfg_msg_received_assert_int_b(), .cfg_msg_received_assert_int_c(),
    .cfg_msg_received_assert_int_d(), .cfg_msg_received_deassert_int_a(), .cfg_msg_received_deassert_int_b(),
    .cfg_msg_received_deassert_int_c(), .cfg_msg_received_deassert_int_d(), .cfg_msg_received_setslotpowerlimit(),
    .pl_directed_link_change(2'b00), .pl_directed_link_width(2'b00), .pl_directed_link_speed(1'b0),
    .pl_directed_link_auton(1'b0), .pl_upstream_prefer_deemph(1'b1),
    .pl_sel_lnk_rate(sel_rate), .pl_sel_lnk_width(sel_width), .pl_ltssm_state(ltssm),
    .pl_lane_reversal_mode(), .pl_phy_lnk_up(), .pl_tx_pm_state(), .pl_rx_pm_state(),
    .pl_link_upcfg_cap(), .pl_link_gen2_cap(), .pl_link_partner_gen2_supported(), .pl_initial_link_width(),
    .pl_directed_change_done(), .pl_received_hot_rst(), .pl_transmit_hot_rst(1'b0),
    .pl_downstream_deemph_source(1'b0),
    .cfg_err_aer_headerlog(128'd0), .cfg_aer_interrupt_msgnum(5'd0), .cfg_err_aer_headerlog_set(),
    .cfg_aer_ecrc_check_en(), .cfg_aer_ecrc_gen_en(), .cfg_vc_tcvc_map(),
    .sys_clk(refclk), .sys_rst_n(perst_n),
    .pcie_drp_clk(1'b1), .pcie_drp_en(1'b0), .pcie_drp_we(1'b0), .pcie_drp_addr(9'd0),
    .pcie_drp_di(16'd0), .pcie_drp_do(), .pcie_drp_rdy()
  );

  // ---------------- PCIe target ----------------
  wire p_req, p_we;  wire [12:2] p_addr;  wire [31:0] p_wdata;
  wire        bus_ack;  wire [31:0] bus_rdata;

  pcie_pio pio (
    .clk(user_clk), .rst(user_reset),
    .rx_tdata(rx_tdata), .rx_tkeep(rx_tkeep), .rx_tlast(rx_tlast), .rx_tvalid(rx_tvalid),
    .rx_tready(rx_tready), .rx_tuser(rx_tuser),
    .tx_tdata(tx_tdata), .tx_tkeep(tx_tkeep), .tx_tlast(tx_tlast), .tx_tvalid(tx_tvalid), .tx_tready(tx_tready),
    .completer_id({cfg_bus, cfg_dev, cfg_fn}),
    .bus_req(p_req), .bus_we(p_we), .bus_addr(p_addr), .bus_wdata(p_wdata),
    .bus_ack(bus_ack), .bus_rdata(bus_rdata)
  );

  // ---------------- register bus: 0xC00..0xFFF HLS kernel, the rest spi_regs ----------------
  wire        r_req = p_req, r_we = p_we;
  wire [12:2] r_addr = p_addr;
  wire [31:0] r_wdata = p_wdata;
  wire        is_hls = (r_addr[11:10] == 2'b11);
  reg         sel_hls = 1'b0;
  always @(posedge user_clk) if (r_req) sel_hls <= is_hls;

  wire        spi_ack, hls_ack;
  wire [31:0] spi_rdata, hls_rdata;
  assign bus_ack   = spi_ack | hls_ack;
  assign bus_rdata = sel_hls ? hls_rdata : spi_rdata;

  // ---------------- HLS kernel (s_axilite: control, n, key, buf[64]) ----------------
  wire [9:0]  awaddr, araddr;  wire awvalid, awready, wvalid, wready, bvalid, bready;
  wire [31:0] wdata, rdata;    wire [3:0] wstrb;  wire [1:0] bresp, rresp;
  wire        arvalid, arready, rvalid, rready, hls_irq;
  bus2axil #(.AW(10)) axil (
    .clk(user_clk), .rst(por),
    .req(r_req & is_hls), .we(r_we), .addr({r_addr[9:2], 2'b00}), .wdata(r_wdata),
    .ack(hls_ack), .rdata(hls_rdata),
    .awaddr(awaddr), .awvalid(awvalid), .awready(awready),
    .wdata_o(wdata), .wvalid(wvalid), .wready(wready), .wstrb(wstrb),
    .bresp(bresp), .bvalid(bvalid), .bready(bready),
    .araddr(araddr), .arvalid(arvalid), .arready(arready),
    .rdata_i(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));

  hls_test kernel (
    .ap_clk(user_clk), .ap_rst_n(~por),
    .s_axi_control_AWADDR(awaddr[8:0]), .s_axi_control_AWVALID(awvalid), .s_axi_control_AWREADY(awready),
    .s_axi_control_WDATA(wdata), .s_axi_control_WSTRB(wstrb), .s_axi_control_WVALID(wvalid),
    .s_axi_control_WREADY(wready), .s_axi_control_BRESP(bresp), .s_axi_control_BVALID(bvalid),
    .s_axi_control_BREADY(bready),
    .s_axi_control_ARADDR(araddr[8:0]), .s_axi_control_ARVALID(arvalid), .s_axi_control_ARREADY(arready),
    .s_axi_control_RDATA(rdata), .s_axi_control_RRESP(rresp), .s_axi_control_RVALID(rvalid),
    .s_axi_control_RREADY(rready), .interrupt(hls_irq));

  // ---------------- SPI registers + flash pins ----------------
  wire spi_sck, spi_cs_n, spi_mosi, spi_miso, spi_busy;
  wire [31:0] link_status = {16'd0, user_lnk_up, 1'b0, sel_width, 3'd0, sel_rate, 2'b00, ltssm};

  wire reboot_go;
  spi_regs regs (
    .clk(user_clk), .rst(por),
    .req(r_req & ~is_hls), .we(r_we), .addr(r_addr[11:2]), .wdata(r_wdata), .ack(spi_ack), .rdata(spi_rdata),
    .link_status(link_status),
    .eth_stat(32'd0), .eth_rates(256'd0),
    .spi_sck(spi_sck), .spi_cs_n(spi_cs_n), .spi_mosi(spi_mosi), .spi_miso(spi_miso), .busy_o(spi_busy),
    .reboot_go(reboot_go)
  );

  // reboot from flash: IPROG through ICAPE2, clocked by CFGMCLK (~65 MHz)
  wire cfgmclk, icap_clk;
  BUFG cfgmclk_bufg (.I(cfgmclk), .O(icap_clk));
  fpga_reboot #(.FAMILY("7S")) reboot (.clk(user_clk), .go(reboot_go), .icap_clk(icap_clk), .busy());

  STARTUPE2 #(.PROG_USR("FALSE"), .SIM_CCLK_FREQ(0.0)) startup (
    .CFGCLK(), .CFGMCLK(cfgmclk), .EOS(), .PREQ(),
    .CLK(1'b0), .GSR(1'b0), .GTS(1'b0), .KEYCLEARB(1'b1), .PACK(1'b0),
    .USRCCLKO(spi_sck), .USRCCLKTS(1'b0), .USRDONEO(1'b1), .USRDONETS(1'b1)
  );

  (* IOB = "TRUE" *) reg cs_q = 1'b1, mosi_q = 1'b1;
  (* IOB = "TRUE" *) reg miso_q;
  always @(posedge user_clk) begin
    cs_q <= spi_cs_n;
    mosi_q <= spi_mosi;
    miso_q <= flash_dq[1];
  end
  assign flash_cs_n  = cs_q;
  assign flash_dq[0] = mosi_q;
  assign flash_dq[1] = 1'bz;
  assign flash_dq[2] = 1'b1;   // WP#
  assign flash_dq[3] = 1'b1;   // HOLD# / RESET#
  assign spi_miso = miso_q;

  // ---------------- LEDs ----------------
  reg [26:0] hb_sys = 27'd0;
  always @(posedge sys_clk) hb_sys <= hb_sys + 27'd1;
  reg [26:0] hb_usr = 27'd0;
  always @(posedge user_clk) hb_usr <= hb_usr + 27'd1;
  reg done_seen = 1'b0;
  always @(posedge user_clk) if (hls_irq) done_seen <= 1'b1;
  assign led = {hb_usr[26], spi_busy, done_seen, 1'b0, user_lnk_up, hb_sys[26]};
endmodule
`default_nettype wire
