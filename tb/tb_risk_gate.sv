`timescale 1ns/1ps
//=============================================================================
// tb_risk_gate — self-checking testbench for Block ⑦ (risk_gate)
//
// A lockstep model mirrors the check priority chain, reading the SAME cfg_*
// signals as the DUT — tests retune limits live and the model follows.
// Rate limiting (cycle-coupled) is exercised with a directed burst inside a
// guaranteed-fresh window (grey-box peek at dut.win_cnt); everything else,
// including the 300-order storm, is model-driven. Random downstream
// backpressure runs throughout (the gate stalls, so nothing is ever lost).
// Test list: docs/blocks/07_risk_gate.md §4.
//=============================================================================

module tb_risk_gate;
    import hft_pkg::*;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic        kill_switch, gap_detected, gap_clear, cfg_kill_on_gap;
    logic [31:0] cfg_price_min, cfg_price_max, cfg_max_qty;
    logic [63:0] cfg_max_notional, cfg_max_gross;
    logic [15:0] cfg_rate_limit;
    logic [31:0] cfg_rate_window;
    logic        s_valid;
    wire         s_ready;
    logic        s_side;
    logic [31:0] s_price, s_qty;
    wire         m_valid;
    logic        m_ready;
    wire         m_side;
    wire  [31:0] m_price, m_qty;
    wire         killed;
    wire  [63:0] gross_sent;
    wire  [31:0] cnt_pass, cnt_rej_kill, cnt_rej_band, cnt_rej_qty;
    wire  [31:0] cnt_rej_notional, cnt_rej_gross, cnt_rej_rate;

    risk_gate dut (
        .clk              (clk),
        .rst_n            (rst_n),
        .kill_switch      (kill_switch),
        .gap_detected     (gap_detected),
        .gap_clear        (gap_clear),
        .cfg_kill_on_gap  (cfg_kill_on_gap),
        .cfg_price_min    (cfg_price_min),
        .cfg_price_max    (cfg_price_max),
        .cfg_max_qty      (cfg_max_qty),
        .cfg_max_notional (cfg_max_notional),
        .cfg_max_gross    (cfg_max_gross),
        .cfg_rate_limit   (cfg_rate_limit),
        .cfg_rate_window  (cfg_rate_window),
        .s_valid          (s_valid),
        .s_ready          (s_ready),
        .s_side           (s_side),
        .s_price          (s_price),
        .s_qty            (s_qty),
        .m_valid          (m_valid),
        .m_ready          (m_ready),
        .m_side           (m_side),
        .m_price          (m_price),
        .m_qty            (m_qty),
        .killed           (killed),
        .gross_sent       (gross_sent),
        .cnt_pass         (cnt_pass),
        .cnt_rej_kill     (cnt_rej_kill),
        .cnt_rej_band     (cnt_rej_band),
        .cnt_rej_qty      (cnt_rej_qty),
        .cnt_rej_notional (cnt_rej_notional),
        .cnt_rej_gross    (cnt_rej_gross),
        .cnt_rej_rate     (cnt_rej_rate)
    );

    // downstream ready: 0 = ~75% random, 1 = never ready (T11)
    integer rdy_mode = 0;
    always @(posedge clk) begin
        if (!rst_n)           m_ready <= 1'b1;
        else if (rdy_mode==1) m_ready <= 1'b0;
        else                  m_ready <= (($urandom % 4) != 0);
    end

    //-------------------------------------------------------------------------
    // Monitor + expected queue
    //-------------------------------------------------------------------------
    logic        act_side [0:511];
    logic [31:0] act_price [0:511];
    logic [31:0] act_qty  [0:511];
    integer      act_count = 0;

    always @(posedge clk) begin
        if (rst_n && m_valid && m_ready) begin
            act_side[act_count]  = m_side;
            act_price[act_count] = m_price;
            act_qty[act_count]   = m_qty;
            act_count = act_count + 1;
        end
    end

    logic        exp_side [0:511];
    logic [31:0] exp_price [0:511];
    logic [31:0] exp_qty  [0:511];
    integer      exp_count = 0;

    task automatic expect_ord(input logic side,
                              input logic [31:0] price,
                              input logic [31:0] qty);
        begin
            exp_side[exp_count]  = side;
            exp_price[exp_count] = price;
            exp_qty[exp_count]   = qty;
            exp_count = exp_count + 1;
        end
    endtask

    //-------------------------------------------------------------------------
    // Driver + lockstep model
    //-------------------------------------------------------------------------
    task automatic send_ord(input logic side,
                            input logic [31:0] price,
                            input logic [31:0] qty);
        begin
            @(negedge clk);
            s_valid = 1'b1;
            s_side  = side;
            s_price = price;
            s_qty   = qty;
            while (!s_ready) @(negedge clk);
            @(negedge clk);
            s_valid = 1'b0;
        end
    endtask

    integer      m_killed   = 0;
    logic [63:0] m_gross    = 64'd0;
    integer      exp_pass = 0, exp_kill = 0, exp_band = 0, exp_qty_r = 0;
    integer      exp_notional = 0, exp_gross = 0, exp_rate = 0;

    // mirrors the DUT's priority chain, reading the live cfg_* values
    // (rate limiting excluded: covered by directed T8)
    task automatic model_send(input logic side,
                              input logic [31:0] price,
                              input logic [31:0] qty);
        logic [63:0] mn;
        begin
            send_ord(side, price, qty);
            mn = price * qty;
            if (m_killed != 0)
                exp_kill = exp_kill + 1;
            else if (!((price >= cfg_price_min) && (price <= cfg_price_max)))
                exp_band = exp_band + 1;
            else if ((qty == 32'd0) || (qty > cfg_max_qty))
                exp_qty_r = exp_qty_r + 1;
            else if (mn > cfg_max_notional)
                exp_notional = exp_notional + 1;
            else if ((m_gross + mn) > cfg_max_gross)
                exp_gross = exp_gross + 1;
            else begin
                exp_pass = exp_pass + 1;
                m_gross  = m_gross + mn;
                expect_ord(side, price, qty);
            end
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

    task automatic check_orders;
        integer j;
        begin
            repeat (10) @(negedge clk);
            if (act_count != exp_count) begin
                $display("FAIL [%0s]: expected %0d delivered total, got %0d",
                         tname, exp_count, act_count);
                errs = errs + 1;
            end else begin
                for (j = 0; j < exp_count; j = j + 1) begin
                    if (act_side[j] !== exp_side[j]
                        || act_price[j] !== exp_price[j]
                        || act_qty[j] !== exp_qty[j]) begin
                        $display("FAIL [%0s]: order %0d: exp s=%0d p=%0d q=%0d, got s=%0d p=%0d q=%0d",
                                 tname, j, exp_side[j], exp_price[j], exp_qty[j],
                                 act_side[j], act_price[j], act_qty[j]);
                        errs = errs + 1;
                    end
                end
            end
            if (errs == e0) $display("PASS [%0s]", tname);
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
    // Test sequence
    //-------------------------------------------------------------------------
    integer k;
    logic [31:0] rp, rq;

    initial begin
        $dumpfile("sim/tb_risk_gate.vcd");
        $dumpvars(0, tb_risk_gate);

        rst_n            = 1'b0;
        kill_switch      = 1'b0;
        gap_detected     = 1'b0;
        gap_clear        = 1'b0;
        cfg_kill_on_gap  = 1'b1;
        cfg_price_min    = 32'd244000;
        cfg_price_max    = 32'd246000;
        cfg_max_qty      = 32'd100;
        cfg_max_notional = 64'd20000000;
        cfg_max_gross    = 64'h1000_0000_0000_0000;
        cfg_rate_limit   = 16'd1000;
        cfg_rate_window  = 32'd200;
        s_valid = 0; s_side = SIDE_BUY; s_price = 0; s_qty = 0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 clean order passes");
        model_send(SIDE_BUY, 32'd245000, 32'd10);
        check_orders;
        if (gross_sent !== 64'd2450000) begin
            $display("FAIL [%0s]: gross_sent=%0d", tname, gross_sent);
            errs = errs + 1;
        end

        begin_test("T2 oversized qty rejected");
        model_send(SIDE_SELL, 32'd245000, 32'd101);
        check_orders;

        begin_test("T3 notional cap rejected");
        model_send(SIDE_BUY, 32'd245500, 32'd90);   // 22.1M > 20M, qty legal
        check_orders;

        begin_test("T4 price band rejects both ways");
        model_send(SIDE_BUY,  32'd243999, 32'd10);
        model_send(SIDE_SELL, 32'd246001, 32'd10);
        check_orders;

        begin_test("T5 kill switch");
        kill_switch = 1'b1;  m_killed = 1;
        model_send(SIDE_BUY, 32'd245000, 32'd10);
        repeat (2) @(negedge clk);
        if (killed !== 1'b1) begin
            $display("FAIL [%0s]: killed not asserted", tname); errs = errs + 1;
        end
        kill_switch = 1'b0;  m_killed = 0;
        model_send(SIDE_BUY, 32'd245000, 32'd10);
        repeat (2) @(negedge clk);
        if (killed !== 1'b0) begin
            $display("FAIL [%0s]: killed stuck", tname); errs = errs + 1;
        end
        check_orders;

        begin_test("T6 sticky gap-kill until cleared");
        @(negedge clk); gap_detected = 1'b1;
        @(negedge clk); gap_detected = 1'b0;
        m_killed = 1;
        model_send(SIDE_BUY,  32'd245000, 32'd10);
        model_send(SIDE_SELL, 32'd245000, 32'd10);   // still latched
        repeat (2) @(negedge clk);
        if (killed !== 1'b1) begin
            $display("FAIL [%0s]: gap-kill not latched", tname); errs = errs + 1;
        end
        @(negedge clk); gap_clear = 1'b1;
        @(negedge clk); gap_clear = 1'b0;
        m_killed = 0;
        model_send(SIDE_BUY, 32'd245000, 32'd10);
        check_orders;

        begin_test("T7 gap ignored when disarmed");
        cfg_kill_on_gap = 1'b0;
        @(negedge clk); gap_detected = 1'b1;
        @(negedge clk); gap_detected = 1'b0;
        model_send(SIDE_BUY, 32'd245000, 32'd10);    // passes
        cfg_kill_on_gap = 1'b1;
        check_orders;

        begin_test("T8 rate limit: 3 per window (manual)");
        cfg_rate_limit = 16'd3;
        // wait for a freshly reloaded window so the burst fits inside it
        @(negedge clk);
        while (dut.win_cnt != cfg_rate_window) @(negedge clk);
        for (k = 0; k < 5; k = k + 1)
            send_ord(SIDE_BUY, 32'd245000, 32'd10);
        expect_ord(SIDE_BUY, 32'd245000, 32'd10);
        expect_ord(SIDE_BUY, 32'd245000, 32'd10);
        expect_ord(SIDE_BUY, 32'd245000, 32'd10);
        exp_pass = exp_pass + 3;
        exp_rate = exp_rate + 2;
        m_gross  = m_gross + 3 * 64'd2450000;
        repeat (250) @(negedge clk);                 // next window
        send_ord(SIDE_BUY, 32'd245000, 32'd10);
        expect_ord(SIDE_BUY, 32'd245000, 32'd10);
        exp_pass = exp_pass + 1;
        m_gross  = m_gross + 64'd2450000;
        cfg_rate_limit = 16'd1000;
        check_orders;

        begin_test("T9 gross exposure cap");
        cfg_max_gross = m_gross + 3 * 64'd2450000;   // room for exactly 3 more
        model_send(SIDE_BUY, 32'd245000, 32'd10);
        model_send(SIDE_BUY, 32'd245000, 32'd10);
        model_send(SIDE_BUY, 32'd245000, 32'd10);
        model_send(SIDE_BUY, 32'd245000, 32'd10);    // model rejects: gross
        cfg_max_gross = 64'h1000_0000_0000_0000;
        check_orders;

        begin_test("T10 kill outranks other rejects");
        kill_switch = 1'b1;  m_killed = 1;
        model_send(SIDE_BUY, 32'd249999, 32'd999);   // killed AND band AND qty
        kill_switch = 1'b0;  m_killed = 0;
        check_orders;

        begin_test("T11 backpressure holds, upstream stalls");
        rdy_mode = 1;
        model_send(SIDE_SELL, 32'd245100, 32'd20);   // sits in output reg
        @(negedge clk);
        s_valid = 1'b1; s_side = SIDE_BUY; s_price = 32'd245200; s_qty = 32'd30;
        repeat (5) @(negedge clk);
        if (s_ready !== 1'b0 || m_valid !== 1'b1) begin
            $display("FAIL [%0s]: gate not holding under backpressure", tname);
            errs = errs + 1;
        end
        rdy_mode = 0;                                // release
        while (!s_ready) @(negedge clk);
        @(negedge clk);
        s_valid = 1'b0;
        exp_pass = exp_pass + 1;
        m_gross  = m_gross + 64'd245200 * 64'd30;
        expect_ord(SIDE_BUY, 32'd245200, 32'd30);
        check_orders;

        begin_test("T12 zero qty rejected");
        model_send(SIDE_BUY, 32'd245000, 32'd0);
        check_orders;

        begin_test("T13 300-order random storm vs model");
        for (k = 0; k < 300; k = k + 1) begin
            rp = 32'd243500 + ($urandom % 3000);
            rq = ($urandom % 20 == 0) ? 32'd0 : (32'd1 + ($urandom % 120));
            model_send(($urandom & 1) ? SIDE_SELL : SIDE_BUY, rp, rq);
            repeat ($urandom % 3) @(negedge clk);
        end
        check_orders;

        // ---- audit ----
        repeat (5) @(negedge clk);
        check_u32("cnt_pass",         cnt_pass,         exp_pass[31:0]);
        check_u32("cnt_rej_kill",     cnt_rej_kill,     exp_kill[31:0]);
        check_u32("cnt_rej_band",     cnt_rej_band,     exp_band[31:0]);
        check_u32("cnt_rej_qty",      cnt_rej_qty,      exp_qty_r[31:0]);
        check_u32("cnt_rej_notional", cnt_rej_notional, exp_notional[31:0]);
        check_u32("cnt_rej_gross",    cnt_rej_gross,    exp_gross[31:0]);
        check_u32("cnt_rej_rate",     cnt_rej_rate,     exp_rate[31:0]);
        if (gross_sent !== m_gross) begin
            $display("FAIL [audit]: gross_sent=%0d expected %0d", gross_sent, m_gross);
            errs = errs + 1;
        end

        if (errs == 0) $display("\n== ALL TESTS PASSED ==");
        else           $display("\n== %0d ERROR(S) ==", errs);
        $finish;
    end

    // Watchdog
    initial begin
        #2000000;
        $display("FAIL: watchdog timeout");
        $finish;
    end

endmodule
