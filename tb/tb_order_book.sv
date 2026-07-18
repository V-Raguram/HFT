`timescale 1ns/1ps
//=============================================================================
// tb_order_book — self-checking testbench for Block ④ (order_book)
//
// Differential verification: a golden reference model (same top-N truncating
// book semantics, written behaviorally) is driven with the exact same
// commands as the DUT. The BBO is compared after EVERY command; counters and
// bbo_update/trade pulse counts are audited at the end. 12 directed tests
// for readable failures, then a 1000-command randomized storm.
// Test list: docs/blocks/04_order_book.md §4.
//=============================================================================

module tb_order_book;
    import hft_pkg::*;

    localparam N = 8;
    localparam logic [31:0] SECID    = 32'd500325;   // Reliance scrip code
    localparam logic [31:0] BADSECID = 32'd500112;   // SBI — not our book
    localparam logic [31:0] PBASE    = 32'd245000;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic        flush;
    logic        cmd_valid;
    wire         cmd_ready;
    logic [1:0]  cmd_op;
    logic        cmd_side;
    logic [31:0] cmd_secid;
    logic [31:0] cmd_price;
    logic [31:0] cmd_qty;
    wire         bid_valid, ask_valid;
    wire  [31:0] bid_price, bid_qty, ask_price, ask_qty;
    wire         bbo_update;
    wire         trade_valid, trade_side;
    wire  [31:0] trade_price, trade_qty;
    wire  [31:0] cnt_updates, cnt_trades, cnt_trunc, cnt_miss, cnt_filtered;

    order_book #(.N_LEVELS(N)) dut (
        .clk          (clk),
        .rst_n        (rst_n),
        .flush        (flush),
        .cfg_secid    (SECID),
        .cmd_valid    (cmd_valid),
        .cmd_ready    (cmd_ready),
        .cmd_op       (cmd_op),
        .cmd_side     (cmd_side),
        .cmd_secid    (cmd_secid),
        .cmd_price    (cmd_price),
        .cmd_qty      (cmd_qty),
        .bid_valid    (bid_valid),
        .bid_price    (bid_price),
        .bid_qty      (bid_qty),
        .ask_valid    (ask_valid),
        .ask_price    (ask_price),
        .ask_qty      (ask_qty),
        .bbo_update   (bbo_update),
        .trade_valid  (trade_valid),
        .trade_side   (trade_side),
        .trade_price  (trade_price),
        .trade_qty    (trade_qty),
        .cnt_updates  (cnt_updates),
        .cnt_trades   (cnt_trades),
        .cnt_trunc    (cnt_trunc),
        .cnt_miss     (cnt_miss),
        .cnt_filtered (cnt_filtered)
    );

    // pulse monitors
    integer pulse_seen = 0;
    integer trade_seen = 0;
    logic        last_trade_side;
    logic [31:0] last_trade_price, last_trade_qty;

    always @(posedge clk) begin
        if (rst_n && bbo_update) pulse_seen = pulse_seen + 1;
        if (rst_n && trade_valid) begin
            trade_seen       = trade_seen + 1;
            last_trade_side  = trade_side;
            last_trade_price = trade_price;
            last_trade_qty   = trade_qty;
        end
    end

    //-------------------------------------------------------------------------
    // Golden reference model: top-N truncating book, behavioral
    //-------------------------------------------------------------------------
    logic [31:0] mb_p [0:N-1];  logic [31:0] mb_q [0:N-1];  integer mb_n = 0;
    logic [31:0] ma_p [0:N-1];  logic [31:0] ma_q [0:N-1];  integer ma_n = 0;

    integer exp_updates  = 0;
    integer exp_trades   = 0;
    integer exp_trunc    = 0;
    integer exp_miss     = 0;
    integer exp_filtered = 0;
    integer exp_pulses   = 0;

    logic [129:0] m_prev_bundle = 130'd0;

    function automatic logic [129:0] model_bundle();
        logic        bv, av;
        logic [31:0] bp, bq, ap, aq;
        begin
            bv = (mb_n > 0);
            bp = bv ? mb_p[0] : 32'd0;
            bq = bv ? mb_q[0] : 32'd0;
            av = (ma_n > 0);
            ap = av ? ma_p[0] : 32'd0;
            aq = av ? ma_q[0] : 32'd0;
            model_bundle = {bv, bp, bq, av, ap, aq};
        end
    endfunction

    task automatic model_pulse_check;
        begin
            if (model_bundle() != m_prev_bundle) exp_pulses = exp_pulses + 1;
            m_prev_bundle = model_bundle();
        end
    endtask

    task automatic model_add(input logic side,
                             input logic [31:0] price,
                             input logic [31:0] qty);
        integer i, pos, found, limit;
        begin
            found = -1;
            if (side == SIDE_BUY) begin
                for (i = 0; i < mb_n; i = i + 1)
                    if (mb_p[i] == price) found = i;
                if (found >= 0) mb_q[found] = mb_q[found] + qty;
                else begin
                    pos = mb_n;
                    for (i = mb_n-1; i >= 0; i = i - 1)
                        if (price > mb_p[i]) pos = i;
                    if (pos >= N) exp_trunc = exp_trunc + 1;
                    else begin
                        if (mb_n == N) exp_trunc = exp_trunc + 1;
                        limit = (mb_n == N) ? N-1 : mb_n;
                        for (i = limit; i > pos; i = i - 1) begin
                            mb_p[i] = mb_p[i-1];
                            mb_q[i] = mb_q[i-1];
                        end
                        mb_p[pos] = price;
                        mb_q[pos] = qty;
                        if (mb_n < N) mb_n = mb_n + 1;
                    end
                end
            end else begin
                for (i = 0; i < ma_n; i = i + 1)
                    if (ma_p[i] == price) found = i;
                if (found >= 0) ma_q[found] = ma_q[found] + qty;
                else begin
                    pos = ma_n;
                    for (i = ma_n-1; i >= 0; i = i - 1)
                        if (price < ma_p[i]) pos = i;
                    if (pos >= N) exp_trunc = exp_trunc + 1;
                    else begin
                        if (ma_n == N) exp_trunc = exp_trunc + 1;
                        limit = (ma_n == N) ? N-1 : ma_n;
                        for (i = limit; i > pos; i = i - 1) begin
                            ma_p[i] = ma_p[i-1];
                            ma_q[i] = ma_q[i-1];
                        end
                        ma_p[pos] = price;
                        ma_q[pos] = qty;
                        if (ma_n < N) ma_n = ma_n + 1;
                    end
                end
            end
        end
    endtask

    task automatic model_remove(input logic side,
                                input logic [31:0] price,
                                input logic [31:0] qty);
        integer i, found;
        begin
            found = -1;
            if (side == SIDE_BUY) begin
                for (i = 0; i < mb_n; i = i + 1)
                    if (mb_p[i] == price) found = i;
                if (found < 0) exp_miss = exp_miss + 1;
                else if (qty >= mb_q[found]) begin
                    for (i = found; i < mb_n-1; i = i + 1) begin
                        mb_p[i] = mb_p[i+1];
                        mb_q[i] = mb_q[i+1];
                    end
                    mb_n = mb_n - 1;
                end else mb_q[found] = mb_q[found] - qty;
            end else begin
                for (i = 0; i < ma_n; i = i + 1)
                    if (ma_p[i] == price) found = i;
                if (found < 0) exp_miss = exp_miss + 1;
                else if (qty >= ma_q[found]) begin
                    for (i = found; i < ma_n-1; i = i + 1) begin
                        ma_p[i] = ma_p[i+1];
                        ma_q[i] = ma_q[i+1];
                    end
                    ma_n = ma_n - 1;
                end else ma_q[found] = ma_q[found] - qty;
            end
        end
    endtask

    //-------------------------------------------------------------------------
    // Drive DUT + model together
    //-------------------------------------------------------------------------
    task automatic do_cmd(input logic [1:0]  op,
                          input logic        side,
                          input logic [31:0] secid,
                          input logic [31:0] price,
                          input logic [31:0] qty);
        begin
            @(negedge clk);
            cmd_valid = 1'b1;
            cmd_op    = op;
            cmd_side  = side;
            cmd_secid = secid;
            cmd_price = price;
            cmd_qty   = qty;
            @(negedge clk);
            cmd_valid = 1'b0;
            // model mirrors the DUT's decision logic
            if (secid != SECID) exp_filtered = exp_filtered + 1;
            else if (op == OP_TRADE) exp_trades = exp_trades + 1;
            else begin
                exp_updates = exp_updates + 1;
                if (op == OP_ADD) model_add(side, price, qty);
                else              model_remove(side, price, qty);
            end
            model_pulse_check;
        end
    endtask

    task automatic do_flush;
        begin
            @(negedge clk);
            flush = 1'b1;
            @(negedge clk);
            flush = 1'b0;
            mb_n = 0;
            ma_n = 0;
            model_pulse_check;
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

    task automatic end_test;
        begin
            if (errs == e0) $display("PASS [%0s]", tname);
        end
    endtask

    // compare DUT BBO against the model (call after every command)
    task automatic compare_bbo;
        logic        ebv, eav;
        logic [31:0] ebp, ebq, eap, eaq;
        begin
            repeat (2) @(negedge clk);
            ebv = (mb_n > 0);
            ebp = ebv ? mb_p[0] : 32'd0;
            ebq = ebv ? mb_q[0] : 32'd0;
            eav = (ma_n > 0);
            eap = eav ? ma_p[0] : 32'd0;
            eaq = eav ? ma_q[0] : 32'd0;
            if (bid_valid !== ebv || bid_price !== ebp || bid_qty !== ebq
                || ask_valid !== eav || ask_price !== eap || ask_qty !== eaq) begin
                $display("FAIL [%0s]: BBO mismatch", tname);
                $display("  exp bid v=%0d p=%0d q=%0d | ask v=%0d p=%0d q=%0d",
                         ebv, ebp, ebq, eav, eap, eaq);
                $display("  got bid v=%0d p=%0d q=%0d | ask v=%0d p=%0d q=%0d",
                         bid_valid, bid_price, bid_qty,
                         ask_valid, ask_price, ask_qty);
                errs = errs + 1;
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
    // Test sequence
    //-------------------------------------------------------------------------
    integer k, r, stormlen;
    logic        s_side;
    logic [31:0] s_price, s_qty;

    initial begin
        $dumpfile("sim/tb_order_book.vcd");
        $dumpvars(0, tb_order_book);

        rst_n     = 1'b0;
        flush     = 1'b0;
        cmd_valid = 1'b0;
        cmd_op    = OP_ADD;
        cmd_side  = SIDE_BUY;
        cmd_secid = 32'd0;
        cmd_price = 32'd0;
        cmd_qty   = 32'd0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 first bid");
        do_cmd(OP_ADD, SIDE_BUY, SECID, PBASE+100, 32'd50);
        compare_bbo;
        if (bid_price !== PBASE+100 || bid_qty !== 32'd50 || ask_valid !== 1'b0) begin
            $display("FAIL [%0s]: literal check", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T2 better bid replaces, worse absorbs");
        do_cmd(OP_ADD, SIDE_BUY, SECID, PBASE+120, 32'd30);  compare_bbo;
        if (bid_price !== PBASE+120) begin
            $display("FAIL [%0s]: better bid not promoted", tname); errs = errs + 1;
        end
        do_cmd(OP_ADD, SIDE_BUY, SECID, PBASE+90, 32'd70);   compare_bbo;
        if (bid_price !== PBASE+120) begin
            $display("FAIL [%0s]: worse bid disturbed BBO", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T3 same-price add aggregates");
        do_cmd(OP_ADD, SIDE_BUY, SECID, PBASE+120, 32'd20);  compare_bbo;
        if (bid_qty !== 32'd50) begin
            $display("FAIL [%0s]: qty not aggregated", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T4 partial remove at best");
        do_cmd(OP_REMOVE, SIDE_BUY, SECID, PBASE+120, 32'd15); compare_bbo;
        if (bid_price !== PBASE+120 || bid_qty !== 32'd35) begin
            $display("FAIL [%0s]: partial remove wrong", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T5 full remove promotes next level");
        do_cmd(OP_REMOVE, SIDE_BUY, SECID, PBASE+120, 32'd35); compare_bbo;
        if (bid_price !== PBASE+100) begin
            $display("FAIL [%0s]: next level not promoted", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T6 ask side sorts ascending");
        do_cmd(OP_ADD, SIDE_SELL, SECID, PBASE+200, 32'd40); compare_bbo;
        do_cmd(OP_ADD, SIDE_SELL, SECID, PBASE+180, 32'd25); compare_bbo;
        do_cmd(OP_ADD, SIDE_SELL, SECID, PBASE+220, 32'd60); compare_bbo;
        if (ask_price !== PBASE+180) begin
            $display("FAIL [%0s]: best ask not lowest", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T7 truncation provably loses a level");
        do_flush;
        compare_bbo;
        for (k = 0; k < N; k = k + 1) begin
            do_cmd(OP_ADD, SIDE_BUY, SECID, PBASE+10+k, 32'd10);
            compare_bbo;
        end
        // full side: one better insert displaces the worst (PBASE+10)
        do_cmd(OP_ADD, SIDE_BUY, SECID, PBASE+50, 32'd10);
        compare_bbo;
        // drain from the top: after N deletes the book must be EMPTY —
        // the displaced level is gone forever
        do_cmd(OP_REMOVE, SIDE_BUY, SECID, PBASE+50, 32'd10);
        compare_bbo;
        for (k = N-1; k >= 1; k = k - 1) begin
            do_cmd(OP_REMOVE, SIDE_BUY, SECID, PBASE+10+k, 32'd10);
            compare_bbo;
        end
        if (bid_valid !== 1'b0) begin
            $display("FAIL [%0s]: displaced level resurfaced", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T8 insert worse than full book drops");
        for (k = 0; k < N; k = k + 1) begin
            do_cmd(OP_ADD, SIDE_BUY, SECID, PBASE+30+k, 32'd10);
            compare_bbo;
        end
        do_cmd(OP_ADD, SIDE_BUY, SECID, PBASE+5, 32'd10);   // worse than all
        compare_bbo;
        end_test;

        begin_test("T9 remove unknown price");
        do_cmd(OP_REMOVE, SIDE_BUY, SECID, PBASE+999, 32'd10);
        compare_bbo;
        end_test;

        begin_test("T10 wrong secid filtered");
        do_cmd(OP_ADD, SIDE_BUY, BADSECID, PBASE+500, 32'd99);
        compare_bbo;
        end_test;

        begin_test("T11 trade tape");
        do_cmd(OP_TRADE, SIDE_SELL, SECID, PBASE+150, 32'd12);
        compare_bbo;
        repeat (2) @(negedge clk);
        if (last_trade_side !== SIDE_SELL || last_trade_price !== PBASE+150
            || last_trade_qty !== 32'd12) begin
            $display("FAIL [%0s]: trade fields wrong", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T12 flush invalidates both sides");
        do_cmd(OP_ADD, SIDE_SELL, SECID, PBASE+300, 32'd20);
        compare_bbo;
        do_flush;
        compare_bbo;
        if (bid_valid !== 1'b0 || ask_valid !== 1'b0) begin
            $display("FAIL [%0s]: flush left levels valid", tname); errs = errs + 1;
        end
        end_test;

        begin_test("T13 randomized storm vs golden model");
        stormlen = 1000;
        for (k = 0; k < stormlen; k = k + 1) begin
            r       = $urandom % 100;
            s_side  = $urandom & 1;
            s_price = PBASE + ($urandom % 24);
            s_qty   = 32'd1 + ($urandom % 90);
            if (r < 45) begin
                do_cmd(OP_ADD, s_side, SECID, s_price, s_qty);
            end else if (r < 85) begin
                // aim 60% of removes at a real level so deletes actually land
                if (($urandom % 10) < 6) begin
                    if (s_side == SIDE_BUY && mb_n > 0)
                        s_price = mb_p[$urandom % mb_n];
                    else if (s_side == SIDE_SELL && ma_n > 0)
                        s_price = ma_p[$urandom % ma_n];
                end
                do_cmd(OP_REMOVE, s_side, SECID, s_price, s_qty);
            end else if (r < 92) begin
                do_cmd(OP_TRADE, s_side, SECID, s_price, s_qty);
            end else begin
                do_cmd(OP_ADD, s_side, BADSECID, s_price, s_qty);
            end
            compare_bbo;
            if (errs != e0) begin
                $display("  (storm aborted at op %0d)", k);
                k = stormlen;   // stop early on first mismatch
            end
        end
        end_test;

        // ---- audit ----
        repeat (5) @(negedge clk);
        check_u32("cnt_updates",  cnt_updates,  exp_updates[31:0]);
        check_u32("cnt_trades",   cnt_trades,   exp_trades[31:0]);
        check_u32("cnt_trunc",    cnt_trunc,    exp_trunc[31:0]);
        check_u32("cnt_miss",     cnt_miss,     exp_miss[31:0]);
        check_u32("cnt_filtered", cnt_filtered, exp_filtered[31:0]);
        check_u32("bbo_pulses",   pulse_seen[31:0], exp_pulses[31:0]);
        check_u32("trade_pulses", trade_seen[31:0], exp_trades[31:0]);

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
