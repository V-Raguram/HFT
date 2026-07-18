`timescale 1ns/1ps
//=============================================================================
// tb_hft_top — end-to-end integration test of the tick-to-trade engine
//
// The TB plays exchange and wire: it builds COMPLETE Ethernet frames
// (IPv4 checksum, UDP, EOBI packets with running ApplSeqNum) into the rx
// port, and byte-checks COMPLETE session frames (logon + framed
// NewOrderSingles with running MsgSeqNum/ClOrdID) at the tx port.
// Tick-to-trade latency is cross-checked against an independent TB cycle
// mirror, cycle-exact. Scenario: docs/blocks/10_latency_monitor.md §3.
//=============================================================================

module tb_hft_top;
    import hft_pkg::*;

    localparam logic [47:0] MCAST_MAC = 48'h01_00_5E_01_02_03;
    localparam logic [47:0] SRC_MAC   = 48'h02_11_22_33_44_55;
    localparam logic [31:0] FEED_IP   = 32'hEF01_0203;   // 239.1.2.3
    localparam logic [31:0] SRC_IP    = 32'h0A14_1E28;
    localparam logic [15:0] FEED_PORT = 16'd59500;
    localparam logic [31:0] SECID     = 32'd500325;
    localparam logic [15:0] SESSID    = 16'd7;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic [7:0]  rx_tdata;
    logic        rx_tvalid, rx_tlast;
    wire         rx_tready;
    wire  [7:0]  tx_tdata;
    wire         tx_tvalid, tx_tlast;
    logic        tx_tready;
    logic        gap_clear, connect;
    wire         session_active, killed, gap_pulse;
    wire         bid_valid, ask_valid, lat_valid;
    wire  [31:0] bid_price, ask_price;
    wire  [31:0] lat_last, lat_min, lat_max, cnt_meas;
    wire  [31:0] cnt_orders_sent, cnt_risk_pass, cnt_risk_rej_kill, cnt_seq_gaps;

    hft_top #(.N_LEVELS(8)) dut (
        .clk(clk), .rst_n(rst_n),
        .rx_tdata(rx_tdata), .rx_tvalid(rx_tvalid),
        .rx_tready(rx_tready), .rx_tlast(rx_tlast),
        .tx_tdata(tx_tdata), .tx_tvalid(tx_tvalid),
        .tx_tready(tx_tready), .tx_tlast(tx_tlast),
        .promisc_en(1'b0),
        .cfg_ip_daddr(FEED_IP), .cfg_udp_dport(FEED_PORT),
        .cfg_secid(SECID),
        .strat_en(1'b1),
        .cfg_jump_ticks(16'd8), .cfg_max_spread(16'd10),
        .cfg_min_qty(32'd5), .cfg_order_qty(32'd50),
        .cfg_ref_period(8'd16), .cfg_cooldown(16'd0),
        .kill_switch(1'b0), .gap_clear(gap_clear), .cfg_kill_on_gap(1'b1),
        .cfg_price_min(32'd240000), .cfg_price_max(32'd250000),
        .cfg_max_qty(32'd100), .cfg_max_notional(64'd20000000),
        .cfg_max_gross(64'h1000_0000_0000_0000),
        .cfg_rate_limit(16'd1000), .cfg_rate_window(32'd1000),
        .connect(connect), .disconnect(1'b0),
        .cfg_session_id(SESSID), .cfg_hb_interval(32'd0),
        .session_active(session_active), .killed(killed),
        .gap_pulse(gap_pulse),
        .bid_valid(bid_valid), .bid_price(bid_price),
        .ask_valid(ask_valid), .ask_price(ask_price),
        .lat_valid(lat_valid), .lat_last(lat_last),
        .lat_min(lat_min), .lat_max(lat_max), .cnt_meas(cnt_meas),
        .cnt_orders_sent(cnt_orders_sent),
        .cnt_risk_pass(cnt_risk_pass),
        .cnt_risk_rej_kill(cnt_risk_rej_kill),
        .cnt_seq_gaps(cnt_seq_gaps)
    );

    // wire-side ready, ~75%
    always @(posedge clk) begin
        if (!rst_n) tx_tready <= 1'b1;
        else        tx_tready <= (($urandom % 4) != 0);
    end

    //-------------------------------------------------------------------------
    // Egress monitor + expected stream (logon + order frames)
    //-------------------------------------------------------------------------
    logic [7:0] act_bytes [0:4095];
    logic       act_lasts [0:4095];
    integer     act_count = 0;

    always @(posedge clk) begin
        if (rst_n && tx_tvalid && tx_tready) begin
            act_bytes[act_count] = tx_tdata;
            act_lasts[act_count] = tx_tlast;
            act_count = act_count + 1;
        end
    end

    logic [7:0]  exp_bytes [0:4095];
    logic        exp_lasts [0:4095];
    integer      exp_count  = 0;
    logic [31:0] tb_sess_seq = 32'd1;
    logic [63:0] tb_clordid  = 64'd0;

    task automatic xb(input logic [7:0] b, input logic last);
        begin
            exp_bytes[exp_count] = b;
            exp_lasts[exp_count] = last;
            exp_count = exp_count + 1;
        end
    endtask

    task automatic exp_hdr(input logic [15:0] flen);
        begin
            xb(flen[7:0],0); xb(flen[15:8],0);
            xb(SESSID[7:0],0); xb(SESSID[15:8],0);
            xb(tb_sess_seq[7:0],0); xb(tb_sess_seq[15:8],0);
            xb(tb_sess_seq[23:16],0); xb(tb_sess_seq[31:24],0);
        end
    endtask

    task automatic exp_logon;
        begin
            tb_sess_seq = 32'd1;
            exp_hdr(16'd24);
            xb(8'd16,0); xb(8'd0,0); xb(8'd0,0); xb(8'd0,0);
            xb(TID_SESSION_LOGON[7:0],0); xb(TID_SESSION_LOGON[15:8],0);
            xb(8'd0,0); xb(8'd0,0);
            xb(SESSID[7:0],0); xb(SESSID[15:8],0); xb(8'd0,0); xb(8'd0,0);
            xb(8'd0,0); xb(8'd0,0); xb(8'd0,0); xb(8'd0,1);
            tb_sess_seq = tb_sess_seq + 1;
        end
    endtask

    task automatic exp_order_frame(input logic [31:0] price,
                                   input logic [31:0] qty);
        begin
            tb_clordid = tb_clordid + 1;
            exp_hdr(16'd40);
            xb(8'd32,0); xb(8'd0,0); xb(8'd0,0); xb(8'd0,0);
            xb(TID_NEW_ORDER_SINGLE[7:0],0); xb(TID_NEW_ORDER_SINGLE[15:8],0);
            xb(8'd0,0); xb(8'd0,0);
            xb(tb_clordid[7:0],0);  xb(tb_clordid[15:8],0);
            xb(tb_clordid[23:16],0); xb(tb_clordid[31:24],0);
            xb(tb_clordid[39:32],0); xb(tb_clordid[47:40],0);
            xb(tb_clordid[55:48],0); xb(tb_clordid[63:56],0);
            xb(SECID[7:0],0); xb(SECID[15:8],0);
            xb(SECID[23:16],0); xb(SECID[31:24],0);
            xb(price[7:0],0); xb(price[15:8],0);
            xb(price[23:16],0); xb(price[31:24],0);
            xb(qty[7:0],0); xb(qty[15:8],0);
            xb(qty[23:16],0); xb(qty[31:24],0);
            xb(EOBI_SIDE_BUY,0);          // our scenario fires BUYs
            xb(ORDTYPE_LIMIT,0);
            xb(TIF_IOC,0);
            xb(8'd0,1);
            tb_sess_seq = tb_sess_seq + 1;
        end
    endtask

    //-------------------------------------------------------------------------
    // Independent latency mirror (same SOF semantics as the monitor)
    //-------------------------------------------------------------------------
    integer tb_cyc = 0;
    integer mir_in_frame = 0, mir_out_frame = 0, mir_tick_seen = 0;
    integer mir_tick_ts = 0, mir_last = 0, mir_meas = 0;

    always @(posedge clk) begin
        if (rst_n) begin
            if (rx_tvalid && rx_tready) begin
                if (!mir_in_frame) begin
                    mir_tick_ts   = tb_cyc;
                    mir_tick_seen = 1;
                end
                mir_in_frame = !rx_tlast;
            end
            if (tx_tvalid && tx_tready) begin
                if (!mir_out_frame && mir_tick_seen) begin
                    mir_last = tb_cyc - mir_tick_ts;
                    mir_meas = mir_meas + 1;
                end
                mir_out_frame = !tx_tlast;
            end
        end
        tb_cyc = tb_cyc + 1;
    end

    //-------------------------------------------------------------------------
    // Exchange-side builders: EOBI payload -> Eth/IP/UDP frame -> rx wire
    //-------------------------------------------------------------------------
    logic [7:0]  pl_buf [0:255];
    integer      plwr;
    logic [31:0] tb_eobi_seq = 32'd5000;
    logic [7:0]  frame_buf [0:511];
    integer      frame_len;

    task automatic p16(input integer off, input logic [15:0] v);
        begin pl_buf[off] = v[7:0]; pl_buf[off+1] = v[15:8]; end
    endtask
    task automatic p32(input integer off, input logic [31:0] v);
        begin
            pl_buf[off]   = v[7:0];   pl_buf[off+1] = v[15:8];
            pl_buf[off+2] = v[23:16]; pl_buf[off+3] = v[31:24];
        end
    endtask

    task automatic pb_begin;
        begin
            p16(0, BLEN_PACKET_HEADER);
            p16(2, TID_PACKET_HEADER);
            p32(4, tb_eobi_seq);
            p32(8, 32'd0);
            p32(12, 32'd0);
            tb_eobi_seq = tb_eobi_seq + 1;
            plwr = 16;
        end
    endtask

    task automatic pb_msg(input logic [15:0] tid,
                          input logic [31:0] price,
                          input logic [31:0] qty,
                          input logic [7:0]  side);
        begin
            p16(plwr, 16'd20);
            p16(plwr+2, tid);
            p32(plwr+4, SECID);
            p32(plwr+8, price);
            p32(plwr+12, qty);
            pl_buf[plwr+16] = side;
            pl_buf[plwr+17] = 8'd0;
            pl_buf[plwr+18] = 8'd0;
            pl_buf[plwr+19] = 8'd0;
            plwr = plwr + 20;
        end
    endtask

    // wrap pl_buf in UDP/IPv4/Ethernet and drive it onto the rx wire
    task automatic wrap_and_send;
        integer i, csum, totlen, udplen;
        begin
            for (i = 0; i < 6; i = i + 1) frame_buf[i]   = MCAST_MAC[8*(5-i) +: 8];
            for (i = 0; i < 6; i = i + 1) frame_buf[6+i] = SRC_MAC[8*(5-i) +: 8];
            frame_buf[12] = 8'h08; frame_buf[13] = 8'h00;
            totlen = 20 + 8 + plwr;
            udplen = 8 + plwr;
            frame_buf[14] = 8'h45;  frame_buf[15] = 8'h00;
            frame_buf[16] = (totlen >> 8) & 255;  frame_buf[17] = totlen & 255;
            frame_buf[18] = 8'h00;  frame_buf[19] = 8'h00;
            frame_buf[20] = 8'h40;  frame_buf[21] = 8'h00;
            frame_buf[22] = 8'h40;  frame_buf[23] = 8'd17;
            frame_buf[24] = 8'h00;  frame_buf[25] = 8'h00;
            frame_buf[26] = SRC_IP[31:24];  frame_buf[27] = SRC_IP[23:16];
            frame_buf[28] = SRC_IP[15:8];   frame_buf[29] = SRC_IP[7:0];
            frame_buf[30] = FEED_IP[31:24]; frame_buf[31] = FEED_IP[23:16];
            frame_buf[32] = FEED_IP[15:8];  frame_buf[33] = FEED_IP[7:0];
            csum = 0;
            for (i = 14; i < 34; i = i + 2)
                csum = csum + (frame_buf[i] << 8) + frame_buf[i+1];
            csum = (csum & 'hFFFF) + (csum >> 16);
            csum = (csum & 'hFFFF) + (csum >> 16);
            csum = (~csum) & 'hFFFF;
            frame_buf[24] = (csum >> 8) & 255;
            frame_buf[25] = csum & 255;
            frame_buf[34] = 8'hC0; frame_buf[35] = 8'h00;
            frame_buf[36] = FEED_PORT[15:8]; frame_buf[37] = FEED_PORT[7:0];
            frame_buf[38] = (udplen >> 8) & 255; frame_buf[39] = udplen & 255;
            frame_buf[40] = 8'h00; frame_buf[41] = 8'h00;
            for (i = 0; i < plwr; i = i + 1)
                frame_buf[42+i] = pl_buf[i];
            frame_len = 42 + plwr;

            i = 0;
            while (i < frame_len) begin
                @(negedge clk);
                rx_tdata  = frame_buf[i];
                rx_tvalid = 1'b1;
                rx_tlast  = (i == frame_len - 1);
                if (rx_tready) i = i + 1;
            end
            @(negedge clk);
            rx_tvalid = 1'b0;
            rx_tlast  = 1'b0;
        end
    endtask

    //-------------------------------------------------------------------------
    // Market scenario helpers (see doc §3)
    //-------------------------------------------------------------------------
    task automatic establish_book(input logic [31:0] base);
        begin
            pb_begin;
            pb_msg(TID_ORDER_ADD, base-4,  32'd50, EOBI_SIDE_BUY);
            pb_msg(TID_ORDER_ADD, base+4,  32'd40, EOBI_SIDE_SELL);
            pb_msg(TID_ORDER_ADD, base+12, 32'd30, EOBI_SIDE_SELL);
            wrap_and_send;
            repeat (30) @(negedge clk);
        end
    endtask

    task automatic creep(input logic [31:0] base);
        begin
            pb_begin;
            pb_msg(TID_ORDER_ADD,    base+2, 32'd60, EOBI_SIDE_BUY);
            pb_msg(TID_ORDER_DELETE, base+4, 32'd40, EOBI_SIDE_SELL);
            wrap_and_send;
            repeat (30) @(negedge clk);
        end
    endtask

    task automatic trigger_tick(input logic [31:0] base);
        begin
            pb_begin;
            pb_msg(TID_ORDER_ADD, base+8, 32'd20, EOBI_SIDE_BUY);
            wrap_and_send;
        end
    endtask

    task automatic pulse_gap_clear;
        begin
            @(negedge clk); gap_clear = 1'b1;
            @(negedge clk); gap_clear = 1'b0;
        end
    endtask

    //-------------------------------------------------------------------------
    // Checkers
    //-------------------------------------------------------------------------
    integer errs = 0;
    integer e0;
    reg [8*48-1:0] tname;

    task automatic begin_test(input [8*48-1:0] name);
        begin
            tname = name;
            e0    = errs;
        end
    endtask

    task automatic check_stream;
        integer j, guard;
        begin
            guard = 0;
            while ((act_count < exp_count) && (guard < 3000)) begin
                @(negedge clk);
                guard = guard + 1;
            end
            repeat (5) @(negedge clk);
            if (act_count != exp_count) begin
                $display("FAIL [%0s]: expected %0d egress bytes total, got %0d",
                         tname, exp_count, act_count);
                errs = errs + 1;
            end else begin
                for (j = 0; j < exp_count; j = j + 1) begin
                    if (act_bytes[j] !== exp_bytes[j]) begin
                        $display("FAIL [%0s]: byte %0d expected %02x got %02x",
                                 tname, j, exp_bytes[j], act_bytes[j]);
                        errs = errs + 1;
                    end
                    if (act_lasts[j] !== exp_lasts[j]) begin
                        $display("FAIL [%0s]: tlast wrong at byte %0d", tname, j);
                        errs = errs + 1;
                    end
                end
            end
            if (errs == e0) $display("PASS [%0s]", tname);
        end
    endtask

    task automatic check_lat(input integer target);
        integer guard;
        begin
            guard = 0;
            while ((cnt_meas < target[31:0]) && (guard < 3000)) begin
                @(negedge clk);
                guard = guard + 1;
            end
            repeat (2) @(negedge clk);
            if (cnt_meas !== target[31:0]) begin
                $display("FAIL [%0s]: no latency measurement (cnt_meas=%0d)",
                         tname, cnt_meas);
                errs = errs + 1;
            end else begin
                if (lat_last !== mir_last[31:0]) begin
                    $display("FAIL [%0s]: monitor says %0d, TB mirror says %0d",
                             tname, lat_last, mir_last);
                    errs = errs + 1;
                end
                if ((lat_last < 32'd60) || (lat_last > 32'd200)) begin
                    $display("FAIL [%0s]: latency %0d outside sane bounds",
                             tname, lat_last);
                    errs = errs + 1;
                end
                $display("  >>> tick-to-trade sample %0d: %0d cycles = %0d ns @ 100 MHz",
                         target, lat_last, lat_last * 10);
            end
        end
    endtask

    task automatic check_u32(input [8*32-1:0] what,
                             input logic [31:0] got,
                             input logic [31:0] want);
        begin
            if (got !== want) begin
                $display("FAIL [audit]: %0s = %0d, expected %0d", what, got, want);
                errs = errs + 1;
            end
        end
    endtask

    //-------------------------------------------------------------------------
    // The scenario
    //-------------------------------------------------------------------------
    initial begin
        $dumpfile("sim/tb_hft_top.vcd");
        $dumpvars(0, tb_hft_top);

        rst_n     = 1'b0;
        connect   = 1'b0;
        gap_clear = 1'b0;
        rx_tdata  = 8'h00;
        rx_tvalid = 1'b0;
        rx_tlast  = 1'b0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 session logon");
        @(negedge clk); connect = 1'b1;
        @(negedge clk); connect = 1'b0;
        exp_logon;
        check_stream;

        begin_test("T2 book establishment, no egress");
        establish_book(32'd245000);
        if (bid_price !== 32'd244996 || ask_price !== 32'd245004) begin
            $display("FAIL [%0s]: BBO %0d/%0d", tname, bid_price, ask_price);
            errs = errs + 1;
        end
        check_stream;                      // nothing new expected

        begin_test("T3 first end-to-end trade");
        creep(32'd245000);
        trigger_tick(32'd245000);
        exp_order_frame(32'd245012, 32'd30);
        check_stream;
        check_lat(1);

        begin_test("T4 gap kills the path");
        tb_eobi_seq = tb_eobi_seq + 5;     // 5 packets "lost"
        establish_book(32'd246000);
        if (killed !== 1'b1) begin
            $display("FAIL [%0s]: not killed after gap", tname);
            errs = errs + 1;
        end
        creep(32'd246000);
        trigger_tick(32'd246000);          // strategy fires, risk blocks
        repeat (120) @(negedge clk);
        if (act_count != exp_count) begin
            $display("FAIL [%0s]: order escaped while killed", tname);
            errs = errs + 1;
        end
        if (cnt_risk_rej_kill !== 32'd1) begin
            $display("FAIL [%0s]: cnt_rej_kill=%0d", tname, cnt_risk_rej_kill);
            errs = errs + 1;
        end
        if (errs == e0) $display("PASS [%0s]", tname);

        begin_test("T5 recovery round A");
        tb_eobi_seq = tb_eobi_seq + 5;
        establish_book(32'd247000);
        pulse_gap_clear;
        creep(32'd247000);
        trigger_tick(32'd247000);
        exp_order_frame(32'd247012, 32'd30);
        check_stream;
        check_lat(2);

        begin_test("T6 recovery round B");
        tb_eobi_seq = tb_eobi_seq + 5;
        establish_book(32'd248000);
        pulse_gap_clear;
        creep(32'd248000);
        trigger_tick(32'd248000);
        exp_order_frame(32'd248012, 32'd30);
        check_stream;
        check_lat(3);

        begin_test("T7 recovery round C");
        tb_eobi_seq = tb_eobi_seq + 5;
        establish_book(32'd249000);
        pulse_gap_clear;
        creep(32'd249000);
        trigger_tick(32'd249000);
        exp_order_frame(32'd249012, 32'd30);
        check_stream;
        check_lat(4);

        // ---- audit ----
        repeat (10) @(negedge clk);
        check_u32("cnt_orders_sent",   cnt_orders_sent,   32'd4);
        check_u32("cnt_risk_pass",     cnt_risk_pass,     32'd4);
        check_u32("cnt_risk_rej_kill", cnt_risk_rej_kill, 32'd1);
        check_u32("cnt_seq_gaps",      cnt_seq_gaps,      32'd4);
        check_u32("cnt_meas",          cnt_meas,          32'd4);
        if (killed !== 1'b0) begin
            $display("FAIL [audit]: killed still set"); errs = errs + 1;
        end
        if (session_active !== 1'b1) begin
            $display("FAIL [audit]: session down"); errs = errs + 1;
        end

        $display("");
        $display("=======================================================");
        $display("  TICK-TO-TRADE  min %0d / max %0d cycles", lat_min, lat_max);
        $display("                 = %0d..%0d ns at 100 MHz", lat_min*10, lat_max*10);
        $display("=======================================================");

        if (errs == 0) $display("\n== ALL TESTS PASSED ==");
        else           $display("\n== %0d ERROR(S) ==", errs);
        $finish;
    end

    // Watchdog
    initial begin
        #4000000;
        $display("FAIL: watchdog timeout");
        $finish;
    end

endmodule
