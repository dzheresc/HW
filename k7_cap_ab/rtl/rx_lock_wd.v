`timescale 1ns / 1ps
// Per-channel GT RX lock recovery for eth10g.v (one instance per SFP cage). K7 port of
// ku5p_exchange/rtl/rx_lock_wd.v (PR #65): the same two triggers, but the reset goes through the
// 7-series GT wizard's own RX startup FSM instead of a GT reset input.
//   - reset_req: eth_phy_10g's serdes_rx_reset_req (its RX watchdog: no block lock or control sync
//     header, or 1023 bad blocks, in each of 16 consecutive 125 us windows), a 1-cycle pulse in
//     rxclk; ignored while rx_rst. This is what Corundum wires to the GT RX reset (a retry about every 2 ms).
//   - backstop in the free-running clock, in case rxclk itself stops: no block-lock heartbeat for
//     BACKSTOP_MS. The heartbeat is a toggle in rxclk, flipped every 256 rxclk cycles while block lock
//     is 1, so a lock level frozen at 1 by a stopped rxclk does not hold the backstop off.
// Either one forces data_valid (-> the wizard's gtN_data_valid_in; otherwise block lock synchronised
// into freerun) low for PULSE freerun cycles. The wizard RX FSM (gtx10g_rx_startup_fsm.v, clocked by
// the same freerun clock) does a full RX restart once data_valid has been low for 100 us: GTRXRESET
// (RX PMA, CDR, DFE, PCS), RX MMCM reset, RXUSERRDY, then waits for reset done and data_valid again.
// PULSE (150 us) covers the 100 us plus margin and ends before the restarted FSM, which takes over
// 30 us to come back to its data_valid check, can see another 100 us of low.
// This is the only per-channel, vendor-sequenced RX reset: the wrapper ignores gtN_gtrxreset_in
// (EXAMPLE_USE_CHIPSCOPE = 0) and soft_reset_rx_in restarts both channels. The RX FSM never resets
// the QPLL (TX_QPLL_USED = RX_QPLL_USED = "TRUE"), which is shared by both cages and their TX.
// The wizard already restarts on its own when data_valid is low for 100 us at a stretch. The
// watchdog adds the cases it misses: a block lock toggling faster than 100 us (each high clears the
// FSM's timer), lock held with saturated bad blocks, and a stopped RX PCS clock with lock frozen at 1
// (the FSM's FSM_DONE state watches nothing but data_valid).
// retries: watchdog firings (saturating at 255). restarts: full RX restarts by the wizard FSM for
// any reason, counted on the rising edge of its RX MMCM reset (gt_restart, freerun domain), including
// bring-up (saturating at 255). Both Gray coded for a 2-flop crossing into the register clock.
`default_nettype none
module rx_lock_wd #(
    parameter integer FR_HZ       = 100_000_000,   // freerun (eth10g clk, the wizard's sysclk_in)
    parameter integer BACKSTOP_MS = 100,
    parameter integer PULSE       = 15_000         // 150 us at 100 MHz (the wizard waits 100 us)
) (
    input  wire       freerun,
    input  wire       rxclk,            // RX PCS clock (gated: stops while the RX gearbox is in reset)
    input  wire       rx_rst,           // rxclk domain: the PCS is held in reset
    input  wire       reset_req,        // rxclk domain, from eth_phy_10g
    input  wire       block_lock,       // rxclk domain
    input  wire       gt_restart,       // freerun domain: the wizard RX FSM's RX MMCM reset
    output reg        data_valid = 1'b0,       // freerun domain, to the wizard's gtN_data_valid_in
    output reg  [7:0] retries_gray = 8'd0,
    output reg  [7:0] restarts_gray = 8'd0
);
    localparam integer LIM = FR_HZ / 1000 * BACKSTOP_MS;
    localparam integer CW  = $clog2(LIM + 1);
    localparam integer PW  = $clog2(PULSE + 1);

    reg req_t = 1'b0;
    reg hb_t = 1'b0;
    reg [7:0] hb_div = 8'd0;
    always @(posedge rxclk) begin
        if (reset_req && !rx_rst) req_t <= ~req_t;
        if (block_lock && !rx_rst) begin
            hb_div <= hb_div + 1'b1;
            if (hb_div == 8'd255) hb_t <= ~hb_t;
        end
    end

    (* ASYNC_REG = "TRUE" *) reg [2:0] req_s = 3'd0;
    (* ASYNC_REG = "TRUE" *) reg [2:0] hb_s = 3'd0;
    (* ASYNC_REG = "TRUE" *) reg [1:0] lock_s = 2'd0;
    reg  [CW-1:0] nolock = 0;
    reg  [PW-1:0] pulse = 0;
    reg  [7:0]    retries = 8'd0;
    reg  [7:0]    restarts = 8'd0;
    reg           gt_restart_d = 1'b1;   // the FSM's MMCM reset starts high at configuration: not a restart
    wire          fire = (req_s[2] ^ req_s[1]) | (nolock == LIM[CW-1:0]);
    always @(posedge freerun) begin
        req_s  <= {req_s[1:0], req_t};
        hb_s   <= {hb_s[1:0], hb_t};
        lock_s <= {lock_s[0], block_lock};
        if (fire) begin
            nolock <= 0;
            pulse  <= PULSE[PW-1:0];
            if (retries != 8'hFF) retries <= retries + 1'b1;
        end else begin
            if (hb_s[2] ^ hb_s[1]) nolock <= 0;                 // lock heartbeat seen
            else if (nolock != LIM[CW-1:0]) nolock <= nolock + 1'b1;
            if (pulse != 0) pulse <= pulse - 1'b1;
        end
        gt_restart_d <= gt_restart;
        if (gt_restart && !gt_restart_d && restarts != 8'hFF) restarts <= restarts + 1'b1;
        data_valid    <= lock_s[1] && pulse == 0;
        retries_gray  <= retries ^ (retries >> 1);
        restarts_gray <= restarts ^ (restarts >> 1);
    end
endmodule
`default_nettype wire
