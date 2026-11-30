// ex_tx datagram order (R3, e8c3925: an MD datagram overtaken by the next one on both lanes). Random OE
// and MD word streams with the tap's boundary rules (OE: new datagram on a session change or after
// `last` / 40; MD: after `last` / 40 or on a snapshot flag change), random lane TX backpressure, two MD
// destinations. From the output header records (one per frame, in TX order) it checks:
//   MD, per destination lane: sequenced datagrams in MD seq order without gaps (seq = previous seq +
//   count), snapshots carrying the next number;
//   OE, per session: seq = previous seq + count (datagrams of a session never reordered).
`timescale 1ns/1ps
module tb_txorder;
    `include "ex_defs.vh"
    reg clk = 0;  always #3.2 clk = ~clk;
    reg rst = 1;
    reg [63:0] now = 0;  always @(posedge clk) now <= now + 1;
    reg         bo_valid = 0;  reg [277:0] bo_data = 0;  reg [16:0] bo_dg = 0;  wire bo_ready;
    reg         bm_valid = 0;  reg [258:0] bm_data = 0;  reg [16:0] bm_dg = 0;  wire bm_ready;
    wire [3:0]  s_idx;  wire [7:0] t_idx;
    wire [97:0] s_addr = {s_idx[1:0], 32'h0A000000 | s_idx, 16'd5000 + s_idx, 48'h020000000000 | s_idx};
    reg  [3:0]  tx_ready = 4'hF;
    wire [3:0]  tx_valid;  wire [63:0] tx_data;  wire [7:0] tx_keep;  wire tx_last;
    wire        lg_push;  wire [511:0] lg_rec;
    localparam [96:0] D1 = {1'b1, 48'h024B3700006E, 32'h0A140001, 16'd9100};
    localparam [96:0] D2 = {1'b1, 48'h248A076E19B0, 32'h0A1E0002, 16'd9100};
    ex_tx dut (.clk(clk), .rst(rst), .now_cyc(now), .now_ns(now * 6),
        .bo_valid(bo_valid), .bo_data(bo_data), .bo_dg(bo_dg), .bo_ready(bo_ready),
        .bm_valid(bm_valid), .bm_data(bm_data), .bm_dg(bm_dg), .bm_ready(bm_ready),
        .s_idx(s_idx), .s_addr(s_addr), .clr_done(), .t_idx(t_idx), .t_cyc(64'd0),
        .lane_addr({4{80'h024B55000001_0A000001}}), .md_dst({97'd0, D2, D1, 97'd0}),
        .tx_valid(tx_valid), .tx_data(tx_data), .tx_keep(tx_keep), .tx_last(tx_last), .tx_ready(tx_ready),
        .lg_push(lg_push), .lg_rec(lg_rec), .oe_epoch(), .md_epoch(), .md_seq(), .ev_lane_tx(), .ev_dgram_out());

    integer seed = 1, rs = 1, err = 0, nmd = 0, nsnap = 0, noe = 0, cycles = 0;
    function integer rnd(input integer n); begin rnd = $unsigned($random(rs)) % n; end endfunction
    always @(posedge clk) tx_ready <= {rnd(100) < 70, rnd(100) < 70, rnd(100) < 70, rnd(100) < 70};

    // ---------------- stimulus with the tap's boundary rules ----------------
    reg        oe_open = 0;  reg [3:0] oe_sess = 0;  reg [5:0] oe_n = 0;
    reg        md_open = 0;  reg md_snap = 0;  reg [5:0] md_n = 0;
    reg [15:0] id = 0;
    integer    k;
    always @(posedge clk) if (!rst) begin
        cycles = cycles + 1;
        if (bo_valid && bo_ready) begin
            oe_open = !(bo_data[260] || (bo_dg[16] ? 1 : oe_n + 1) == 40);
            oe_n = bo_dg[16] ? 1 : oe_n + 1;  oe_sess = bo_data[259:256];
            bo_valid <= 0;
        end
        if (bm_valid && bm_ready) begin
            md_open = !(bm_data[256] || (bm_dg[16] ? 1 : md_n + 1) == 40);
            md_n = bm_dg[16] ? 1 : md_n + 1;  md_snap = bm_data[257];
            bm_valid <= 0;
        end
        if ((!bo_valid || bo_ready) && rnd(100) < 35) begin : oe
            reg [3:0] s;  reg nw;
            s = (rnd(100) < 70 && oe_open) ? oe_sess : rnd(4);
            nw = !oe_open || s != oe_sess;
            bo_valid <= 1;  bo_data <= {16'd1, 1'b0, rnd(100) < 40, s, 224'd0, 32'h0000_0041};
            if (nw) id = id + 1;
            bo_dg <= {nw, id};
        end
        if ((!bm_valid || bm_ready) && rnd(100) < 45) begin : md
            reg sn;  reg nw;
            sn = rnd(100) < 6;
            nw = !md_open || sn != md_snap;
            bm_valid <= 1;  bm_data <= {1'b0, sn, rnd(100) < 45, 248'd0, 8'h51};
            if (nw) id = id + 1;
            bm_dg <= {nw, id};
        end
    end

    // ---------------- checks on the header records (TX order) ----------------
    reg [31:0] md_nx [0:3];  reg [31:0] oe_nx [0:15];
    initial begin for (k = 0; k < 4; k = k + 1) md_nx[k] = 1; for (k = 0; k < 16; k = k + 1) oe_nx[k] = 1; end
    always @(posedge clk) if (lg_push) begin : chk
        reg [127:0] h;  reg [1:0] ln;  reg [31:0] sq, ip;  reg [5:0] cnt;  reg sn;
        h = lg_rec[383:256];  ln = lg_rec[81:80];  sq = h[63:32];  cnt = h[21:16];  sn = h[72];  ip = lg_rec[191:160];
        if (h[15:0] == 16'h444D) begin
            if (sq != md_nx[ln]) begin
                if (err < 400) $display("FAIL MD lane %0d: seq %0d count %0d%s, expected %0d (t=%0t)", ln, sq, cnt, sn ? " snapshot" : "", md_nx[ln], $time);
                err = err + 1;
            end
            if (!sn) md_nx[ln] = sq + cnt;
            if (sn) nsnap = nsnap + 1; else nmd = nmd + 1;
        end else if (h[15:0] == 16'h454F) begin
            if (sq != oe_nx[ip[3:0]]) begin
                if (err < 400) $display("FAIL OE session %0d: seq %0d, expected %0d (t=%0t)", ip[3:0], sq, oe_nx[ip[3:0]], $time);
                err = err + 1;
            end
            oe_nx[ip[3:0]] = sq + cnt;  noe = noe + 1;
        end
    end

    initial begin
        if ($value$plusargs("seed=%d", seed)) ;
        rs = seed;
        repeat (20) @(posedge clk); rst = 0;
        #2ms;
        $display("%0d MD frames (%0d snapshot), %0d OE frames, %0d order errors", nmd, nsnap, noe, err);
        if (nmd < 1000 || noe < 1000) begin $display("FAIL too little traffic"); err = err + 1; end
        if (!err) $display("PASS txorder");
        $finish;
    end
endmodule
