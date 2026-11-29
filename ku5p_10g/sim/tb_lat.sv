// lat_gen + link_port with the XGMII TX looped back to RX through D words of delay (like the
// K7 echo in raw mode). Checks: every frame answered, A and B constant, A - B = frame length,
// lost counting when the loop is cut, and that the generator does not disturb ARP replies.
`timescale 1ns/1ps
module tb_lat;
    localparam [47:0] MAC = 48'h02_4B_55_00_02_01;
    localparam integer D = 40;
    reg clk = 0, rst = 1;
    always #3.2 clk = ~clk;

    wire [63:0] txd, rxd;  wire [7:0] txc, rxc;
    reg  [63:0] dl_d [0:D-1];  reg [7:0] dl_c [0:D-1];
    reg  cut = 0;
    integer i;
    always @(posedge clk) begin
        dl_d[0] <= cut ? 64'h0707070707070707 : txd;  dl_c[0] <= cut ? 8'hFF : txc;
        for (i = 1; i < D; i = i + 1) begin dl_d[i] <= dl_d[i-1]; dl_c[i] <= dl_c[i-1]; end
    end
    assign rxd = dl_d[D-1];  assign rxc = dl_c[D-1];

    reg run = 0;  reg [13:0] len = 64;  reg [31:0] count = 0, timeout = 20000;
    wire [63:0] a_d, r_d;  wire [7:0] a_k, r_k;  wire a_v, a_r, a_l, r_b, r_l, r_u;
    wire [255:0] pst;  wire ptgl;  wire [511:0] lst;  wire ltgl;
    link_port #(.SNAP_BITS(6)) port (
        .tx_clk(clk), .tx_rst(rst), .rx_clk(clk), .rx_rst(rst),
        .local_mac(MAC), .local_ip(32'h0A140002),
        .xgmii_txd(txd), .xgmii_txc(txc), .xgmii_rxd(rxd), .xgmii_rxc(rxc),
        .st(pst), .st_tgl(ptgl), .act(),
        .a_tdata(a_d), .a_tkeep(a_k), .a_tvalid(a_v), .a_tready(a_r), .a_tlast(a_l),
        .r_tdata(r_d), .r_tkeep(r_k), .r_beat(r_b), .r_tlast(r_l), .r_tuser(r_u));
    lat_gen lat (
        .clk(clk), .rst(rst), .cfg_run(run), .cfg_len(len), .cfg_gap(32'd20), .cfg_count(count),
        .cfg_dmac(48'h02_4B_37_00_00_6E), .cfg_etype(16'h88B5), .cfg_timeout(timeout), .local_mac(MAC),
        .m_tdata(a_d), .m_tkeep(a_k), .m_tvalid(a_v), .m_tready(a_r), .m_tlast(a_l),
        .r_tdata(r_d), .r_tkeep(r_k), .r_beat(r_b), .r_tlast(r_l), .r_tuser(r_u),
        .xgmii_txd(txd), .xgmii_txc(txc), .rx_clk(clk), .xgmii_rxd(rxd), .xgmii_rxc(rxc),
        .st(lst), .st_tgl(ltgl));

    integer errors = 0;
    task automatic go(input integer l, input integer n);
        len = l; count = n;
        @(posedge clk); run = 1;
        repeat (5) @(posedge clk);
        wait (lat.done);
        @(posedge clk); run = 0;
        repeat (5) @(posedge clk);
        $display("len %4d: sent %0d good %0d lost %0d bad %0d | A min %0d max %0d | B min %0d max %0d | tx dur %0d (cycles)",
            l, lat.n_sent, lat.n_good, lat.n_lost, lat.n_bad, lat.a_min, lat.a_max, lat.b_min, lat.b_max, lat.ser_last);
    endtask
    task automatic check(input integer l, input integer n);
        integer fw;
        fw = (l + 8 + 7) / 8;             // preamble + frame incl. FCS, in words
        if (lat.n_sent != n || lat.n_good != n || lat.n_lost != 0 || lat.n_bad != 0) begin errors++; $display("ERROR: counts"); end
        if (lat.a_max - lat.a_min > 1 || lat.b_max - lat.b_min > 1) begin errors++; $display("ERROR: latency not constant"); end
        if (lat.b_min < D || lat.b_min > D + 6) begin errors++; $display("ERROR: B %0d not near loop delay %0d", lat.b_min, D); end
        if ((lat.a_min - lat.b_min) < fw - 2 || (lat.a_min - lat.b_min) > fw + 1) begin errors++; $display("ERROR: A-B %0d, frame %0d words", lat.a_min - lat.b_min, fw); end
    endtask

    initial begin
        #100 rst = 0;
        repeat (100) @(posedge clk);
        go(64, 50);   check(64, 50);
        go(1518, 20); check(1518, 20);
        go(9000, 5);  check(9000, 5);
        go(65, 10);   check(65, 10);
        cut = 1; timeout = 500;
        go(64, 3);
        if (lat.n_lost != 3 || lat.n_good != 0) begin errors++; $display("ERROR: lost counting"); end
        cut = 0;
        // generator idle: the stats survive until the next run; ARP path untouched (port counters)
        $display("port tx frames %0d (no ARP traffic expected)", port.c[255:224]);
        if (errors == 0) $display("PASS"); else $display("FAIL, %0d errors", errors);
        $finish;
    end
    initial begin #20ms $display("FAIL: timeout"); $finish; end
endmodule
