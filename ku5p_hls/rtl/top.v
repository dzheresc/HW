// KU5P board: PCIe endpoint (pcie4_uscale_plus, default Gen3 x8, 256-bit @ 250 MHz,
// 10ee:9021, BAR0 4 KB) with a BAR0-mapped SPI master for the configuration
// flash. Same register map as k7_pcie (see spi_regs.v), ID "KUPC".
// ku5p_hls: the Vitis HLS kernel hls_test (hls/) sits behind BAR0 0xC00..0xFFF through an
// AXI4-Lite bridge (bus2axil.v). VERSION 0x000B0000. No JTAG-to-AXI (no cable on this card).
//
// UltraScale+ difference from the K7 design: the primary QSPI pins (D00-D03,
// FCS_B, CCLK) are dedicated bank-0 pins, so they have no top-level ports and
// are driven only through STARTUPE3 (DO/DTS/DI/FCSBO/USRCCLKO).
// Define DUAL_QSPI for boards with a second flash (x8 dual QSPI): that one
// sits on the multi-function pins D04-D07 / FCS2_B, which are user I/O.
// Define BOARD_LEDS to drive the six user LEDs.
`default_nettype none
module top #(
  parameter LANES  = 8,
  parameter DATA_W = 256        // must match axisten_if_width in gen_ip.tcl
) (
  input  wire              pcie_perst_n,
  input  wire              pcie_refclk_p,
  input  wire              pcie_refclk_n,
  input  wire [LANES-1:0]  pci_exp_rxp,
  input  wire [LANES-1:0]  pci_exp_rxn,
  output wire [LANES-1:0]  pci_exp_txp,
  output wire [LANES-1:0]  pci_exp_txn
`ifdef DUAL_QSPI
  ,
  output wire              flash2_cs_n,   // FCS2_B
  inout  wire [3:0]        flash2_dq      // D04..D07
`endif
`ifdef BOARD_LEDS
  ,
  output wire [5:0]        led
`endif
);
  localparam NDW = DATA_W / 32;
`ifdef DUAL_QSPI
  localparam [31:0] FEAT = 32'h3;   // [0] second flash, [1] reboot
`else
  localparam [31:0] FEAT = 32'h2;   // [1] reboot
`endif

  // ---------------- clocks / resets ----------------
  wire refclk_gt, refclk_div2;
  IBUFDS_GTE4 #(.REFCLK_HROW_CK_SEL(2'b00)) refclk_ibuf (
    .O(refclk_gt), .ODIV2(refclk_div2), .CEB(1'b0), .I(pcie_refclk_p), .IB(pcie_refclk_n));
  wire perst_n;
  IBUF perst_ibuf (.I(pcie_perst_n), .O(perst_n));

  wire user_clk, user_reset, user_lnk_up;

  // power-on reset for the register block (independent of the link state)
  reg [7:0] por_cnt = 8'd0;
  wire por = ~por_cnt[7];
  always @(posedge user_clk) if (por) por_cnt <= por_cnt + 8'd1;

  // ---------------- PCIe core ----------------
  wire [DATA_W-1:0] cq_tdata;  wire [NDW-1:0] cq_tkeep;  wire cq_tlast, cq_tvalid, cq_tready;
  wire [87:0]       cq_tuser;
  wire [DATA_W-1:0] cc_tdata;  wire [NDW-1:0] cc_tkeep;  wire cc_tlast, cc_tvalid;  wire [3:0] cc_tready;
  wire [5:0] ltssm;  wire [1:0] cur_speed;  wire [2:0] neg_width;
  wire       pwr_chg;
  wire       phy_rdy;

  // Unlisted inputs (RQ, MSI, cfg_mgmt, ...) are tied low by synthesis.
  pcie_ku pcie (
    .pci_exp_txp(pci_exp_txp), .pci_exp_txn(pci_exp_txn),
    .pci_exp_rxp(pci_exp_rxp), .pci_exp_rxn(pci_exp_rxn),
    .user_clk(user_clk), .user_reset(user_reset), .user_lnk_up(user_lnk_up),

    .s_axis_rq_tdata({DATA_W{1'b0}}), .s_axis_rq_tkeep({NDW{1'b0}}), .s_axis_rq_tlast(1'b0),
    .s_axis_rq_tuser(62'd0), .s_axis_rq_tvalid(1'b0), .s_axis_rq_tready(),
    .m_axis_rc_tdata(), .m_axis_rc_tkeep(), .m_axis_rc_tlast(), .m_axis_rc_tuser(),
    .m_axis_rc_tvalid(), .m_axis_rc_tready(1'b1),

    .m_axis_cq_tdata(cq_tdata), .m_axis_cq_tkeep(cq_tkeep), .m_axis_cq_tlast(cq_tlast),
    .m_axis_cq_tuser(cq_tuser), .m_axis_cq_tvalid(cq_tvalid), .m_axis_cq_tready(cq_tready),
    .s_axis_cc_tdata(cc_tdata), .s_axis_cc_tkeep(cc_tkeep), .s_axis_cc_tlast(cc_tlast),
    .s_axis_cc_tuser(33'd0), .s_axis_cc_tvalid(cc_tvalid), .s_axis_cc_tready(cc_tready),

    .pcie_cq_np_req(2'b11),          // no NP flow control from the user side
    .pcie_cq_np_req_count(),

    .cfg_ltssm_state(ltssm), .cfg_current_speed(cur_speed), .cfg_negotiated_width(neg_width),
    .cfg_dsn(64'h0000_0002_0000_0EE1),
    .cfg_link_training_enable(1'b1),
    .cfg_config_space_enable(1'b1),
    .cfg_power_state_change_interrupt(pwr_chg), .cfg_power_state_change_ack(pwr_chg),
    .cfg_err_cor_in(1'b0), .cfg_err_uncor_in(1'b0), .cfg_flr_done(4'd0),
    .cfg_interrupt_int(4'd0), .cfg_interrupt_pending(4'd0), .cfg_interrupt_sent(),
    .cfg_hot_reset_in(1'b0), .cfg_req_pm_transition_l23_ready(1'b0),

    .sys_clk(refclk_div2), .sys_clk_gt(refclk_gt), .sys_reset(perst_n),   // sys_reset is PERST#, active low
    .phy_rdy_out(phy_rdy)
  );

  // ---------------- PCIe target ----------------
  wire [2:0] pio_state;  wire [31:0] pio_dw0, pio_dw2;
  wire p_req;
  // debug counters (0x024): CQ beats, CC beats, PCIe register accesses
  reg [7:0] cq_cnt = 8'd0, cc_cnt = 8'd0, pb_cnt = 8'd0;
  always @(posedge user_clk) begin
    if (cq_tvalid && cq_tready) cq_cnt <= cq_cnt + 8'd1;
    if (cc_tvalid && cc_tready[0]) cc_cnt <= cc_cnt + 8'd1;
    if (p_req) pb_cnt <= pb_cnt + 8'd1;
  end
  wire [31:0] dbg0;
  wire p_we;  wire [11:2] p_addr;  wire [31:0] p_wdata;
  assign dbg0 = {cq_cnt, cc_cnt, pb_cnt, cq_tvalid, cq_tready, cc_tvalid, cc_tready[0], 1'b0, pio_state};
  wire        bus_ack;  wire [31:0] bus_rdata;

  pcie_cq_pio #(.DATA_W(DATA_W)) pio (
    .clk(user_clk), .rst(user_reset),
    .cq_tdata(cq_tdata), .cq_tlast(cq_tlast), .cq_tvalid(cq_tvalid), .cq_tready(cq_tready),
    .cq_tuser(cq_tuser),
    .cc_tdata(cc_tdata), .cc_tkeep(cc_tkeep), .cc_tlast(cc_tlast), .cc_tvalid(cc_tvalid),
    .cc_tready(cc_tready[0]),
    .bus_req(p_req), .bus_we(p_we), .bus_addr(p_addr), .bus_wdata(p_wdata),
    .bus_ack(bus_ack), .bus_rdata(bus_rdata),
    .dbg_state(pio_state), .dbg_dw0(pio_dw0), .dbg_dw2(pio_dw2)
  );

  // ---------------- register bus: 0xC00..0xFFF HLS kernel, the rest spi_regs ----------------
  wire        r_req = p_req, r_we = p_we;
  wire [11:2] r_addr = p_addr;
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
  reg hls_done_seen = 1'b0;
  always @(posedge user_clk) if (hls_irq) hls_done_seen <= 1'b1;


  // ---------------- SPI registers ----------------
  wire spi_sck, spi_cs_n, spi_mosi, spi_miso, spi_busy, spi_sel;
  wire reboot_go, cfgmclk;
  // LINK: [15] link up, [14:12] negotiated width (0=x1 1=x2 2=x4 3=x8),
  //       [9:8] speed (0=2.5 1=5 2=8 GT/s), [5:0] LTSSM
  // debug: [16] phy_rdy, [17] PERST# (high = released), [18] user_reset,
  //        [29:24] highest LTSSM state seen since configuration
  reg [1:0] perst_s = 2'b00, phy_s = 2'b00;
  reg [5:0] ltssm_max = 6'd0;
  always @(posedge user_clk) begin
    perst_s <= {perst_s[0], perst_n};
    phy_s   <= {phy_s[0], phy_rdy};
    if (ltssm > ltssm_max) ltssm_max <= ltssm;
  end
  wire [31:0] link_status = {2'b00, ltssm_max, 5'd0, user_reset, perst_s[1], phy_s[1],
                             user_lnk_up, neg_width, 2'b00, cur_speed, 2'b00, ltssm};

  // user_clk is 250 MHz here: reset SCK half period 8 -> 15.6 MHz (as on the K7)
  spi_regs #(.ID(32'h4B555043), .VERSION(32'h000B0000), .FEAT(FEAT), .HALF_RESET(8'd8)) regs (
    .clk(user_clk), .rst(por),
    .req(r_req & ~is_hls), .we(r_we), .addr(r_addr), .wdata(r_wdata), .ack(spi_ack), .rdata(spi_rdata),
    .link_status(link_status),
    .dbg0(dbg0), .dbg1(pio_dw0), .dbg2(pio_dw2),
    .spi_sck(spi_sck), .spi_cs_n(spi_cs_n), .spi_mosi(spi_mosi), .spi_miso(spi_miso),
    .spi_sel(spi_sel), .busy_o(spi_busy), .reboot_go(reboot_go)
  );

  // ---------------- primary flash via STARTUPE3 ----------------
  reg  cs0_q = 1'b1, mosi_q = 1'b1;
  wire [3:0] sdi;
  always @(posedge user_clk) begin
    cs0_q  <= spi_cs_n | spi_sel;
    mosi_q <= spi_mosi;
  end

  STARTUPE3 #(.PROG_USR("FALSE"), .SIM_CCLK_FREQ(0.0)) startup (
    .CFGCLK(), .CFGMCLK(cfgmclk), .EOS(), .PREQ(),
    .DI(sdi),                          // D00..D03 inputs
    .DO({2'b11, 1'b1, mosi_q}),        // D00 = MOSI, D02 = WP#, D03 = HOLD#/RESET#
    .DTS(4'b0010),                     // D01 (MISO) tristated, others driven
    .FCSBO(cs0_q), .FCSBTS(1'b0),
    .GSR(1'b0), .GTS(1'b0), .KEYCLEARB(1'b1), .PACK(1'b0),
    .USRCCLKO(spi_sck), .USRCCLKTS(1'b0),
    .USRDONEO(1'b1), .USRDONETS(1'b1)
  );

  // ---------------- reboot from flash (IPROG via ICAPE3, clocked by CFGMCLK ~50 MHz) ----------------
  wire icap_clk;
  BUFG cfgmclk_bufg (.I(cfgmclk), .O(icap_clk));
  fpga_reboot #(.FAMILY("USP")) reboot (.clk(user_clk), .go(reboot_go), .icap_clk(icap_clk), .busy());

  reg miso0_q;
  always @(posedge user_clk) miso0_q <= sdi[1];

`ifdef DUAL_QSPI
  // ---------------- second flash on D04..D07 / FCS2_B (shares CCLK) ----------------
  (* IOB = "TRUE" *) reg cs1_q = 1'b1, mosi1_q = 1'b1;
  (* IOB = "TRUE" *) reg miso1_q;
  always @(posedge user_clk) begin
    cs1_q   <= spi_cs_n | ~spi_sel;
    mosi1_q <= spi_mosi;
    miso1_q <= flash2_dq[1];
  end
  assign flash2_cs_n  = cs1_q;
  assign flash2_dq[0] = mosi1_q;
  assign flash2_dq[1] = 1'bz;
  assign flash2_dq[2] = 1'b1;
  assign flash2_dq[3] = 1'b1;
  assign spi_miso = spi_sel ? miso1_q : miso0_q;
`else
  assign spi_miso = miso0_q;
`endif

`ifdef BOARD_LEDS
  reg [27:0] hb = 28'd0;
  always @(posedge user_clk) hb <= hb + 28'd1;
  // LED2..LED7 on the silkscreen = led[0..5]
  assign led = {1'b0, hls_done_seen, spi_busy, user_lnk_up, perst_n, hb[27]};
`endif
endmodule
`default_nettype wire
