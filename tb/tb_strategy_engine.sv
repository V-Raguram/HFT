`timescale 1ns/1ps
//=============================================================================
// tb_strategy_engine — self-checking testbench for Block ⑥ (strategy_engine)
//
// A behavioral model of the trigger/gate/window semantics runs in lockstep
// with the DUT for most tests and the 300-update random walk (cooldown=0,
// output always ready => model is timing-free). Cooldown (T6) and
// backpressure (T12) are exercised with manual expectations, then DUT and
// model are RESYNCED by driving an invalid BBO — both sides re-seed.
// Test list: docs/blocks/06_strategy_engine.md §4.
//=============================================================================

module tb_strategy_engine;
    import hft_pkg::*;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic        strat_en;
    logic [15:0] cfg_jump_ticks;
    logic [15:0] cfg_max_spread;
    logic [31:0] cfg_min_qty;
    logic [31:0] cfg_order_qty;
    logic [7:0]  cfg_ref_period;
    logic [15:0] cfg_cooldown;
    logic        bid_valid, ask_valid, bbo_update;
    logic [31:0] bid_price, bid_qty, ask_price, ask_qty;
    wire         ord_valid;
    logic        ord_ready;
    wire         ord_side;
    wire  [31:0] ord_price, ord_qty;
    wire  [31:0] cnt_orders, cnt_supp, cnt_drop;

    strategy_engine dut (
        .clk            (clk),
        .rst_n          (rst_n),
        .strat_en       (strat_en),
        .cfg_jump_ticks (cfg_jump_ticks),
        .cfg_max_spread (cfg_max_spread),
        .cfg_min_qty    (cfg_min_qty),
        .cfg_order_qty  (cfg_order_qty),
        .cfg_ref_period (cfg_ref_period),
        .cfg_cooldown   (cfg_cooldown),
        .bid_valid      (bid_valid),
        .bid_price      (bid_price),
        .bid_qty        (bid_qty),
        .ask_valid      (ask_valid),
        .ask_price      (ask_price),
        .ask_qty        (ask_qty),
        .bbo_update     (bbo_update),
        .ord_valid      (ord_valid),
        .ord_ready      (ord_ready),
        .ord_side       (ord_side),
        .ord_price      (ord_price),
        .ord_qty        (ord_qty),
        .cnt_orders     (cnt_orders),
        .cnt_supp       (cnt_supp),
        .cnt_drop       (cnt_drop)
    );

    // output ready: 0 = always ready, 1 = never ready (T12)
    integer rdy_mode = 0;
    always @(posedge clk) begin
        if (!rst_n) ord_ready <= 1'b1;
        else        ord_ready <= (rdy_mode == 1) ? 1'b0 : 1'b1;
    end

    //-------------------------------------------------------------------------
    // Order monitor + expected queue
    //-------------------------------------------------------------------------
    logic        act_side [0:511];
    logic [31:0] act_price [0:511];
    logic [31:0] act_qty  [0:511];
    integer      act_count = 0;

    always @(posedge clk) begin
        if (rst_n && ord_valid && ord_ready) begin
            act_side[act_count]  = ord_side;
            act_price[act_count] = ord_price;
            act_qty[act_count]   = ord_qty;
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
    // Behavioral model (valid when cooldown=0 and output always ready)
    //-------------------------------------------------------------------------
    logic [31:0] m_ref;
    integer      m_refvalid = 0;
    integer      m_refcnt   = 0;
    integer      m_en       = 1;
    integer      exp_orders = 0;
    integer      exp_supp   = 0;
    integer      exp_drop   = 0;

    // drive one BBO update strobe into the DUT
    task automatic drive_bbo(input logic bv, input logic [31:0] bp,
                             input logic [31:0] bq,
                             input logic av, input logic [31:0] ap,
                             input logic [31:0] aq);
        begin
            @(negedge clk);
            bid_valid = bv;  bid_price = bv ? bp : 32'd0;  bid_qty = bv ? bq : 32'd0;
            ask_valid = av;  ask_price = av ? ap : 32'd0;  ask_qty = av ? aq : 32'd0;
            bbo_update = 1'b1;
            @(negedge clk);
            bbo_update = 1'b0;
            repeat (3) @(negedge clk);
        end
    endtask

    // drive + model in lockstep
    task automatic m_bbo(input logic bv, input logic [31:0] bp,
                         input logic [31:0] bq,
                         input logic av, input logic [31:0] ap,
                         input logic [31:0] aq);
        logic [31:0] mmid, mspread, mtouch, moqty;
        logic        mok, mtrig_up, mtrig_dn, mtrig, mgates;
        begin
            drive_bbo(bv, bp, bq, av, ap, aq);
            mok = bv && av && (bp < ap);
            if (!mok) begin
                m_refvalid = 0;
            end else begin
                mmid    = ({1'b0, bp} + {1'b0, ap}) >> 1;
                mspread = ap - bp;
                if (!m_refvalid) begin
                    m_ref = mmid; m_refvalid = 1; m_refcnt = 0;
                end else begin
                    mtrig_up = (mmid > m_ref) && ((mmid - m_ref) >= {16'd0, cfg_jump_ticks});
                    mtrig_dn = (m_ref > mmid) && ((m_ref - mmid) >= {16'd0, cfg_jump_ticks});
                    mtrig    = mtrig_up || mtrig_dn;
                    mtouch   = mtrig_up ? aq : bq;
                    mgates   = (m_en != 0)
                               && (mspread <= {16'd0, cfg_max_spread})
                               && (mtouch >= cfg_min_qty);
                    if (mtrig && mgates) begin
                        moqty = (mtouch < cfg_order_qty) ? mtouch : cfg_order_qty;
                        expect_ord(mtrig_up ? SIDE_BUY : SIDE_SELL,
                                   mtrig_up ? ap : bp, moqty);
                        exp_orders = exp_orders + 1;
                        m_ref = mmid; m_refcnt = 0;
                    end else begin
                        if (mtrig) exp_supp = exp_supp + 1;
                        if (m_refcnt + 1 >= {24'd0, cfg_ref_period}) begin
                            m_ref = mmid; m_refcnt = 0;
                        end else m_refcnt = m_refcnt + 1;
                    end
                end
            end
        end
    endtask

    // resync DUT and model: invalid BBO makes both stand down and re-seed
    task automatic resync;
        begin
            m_bbo(1'b0, 32'd0, 32'd0, 1'b0, 32'd0, 32'd0);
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
            repeat (5) @(negedge clk);
            if (act_count != exp_count) begin
                $display("FAIL [%0s]: expected %0d orders total, got %0d",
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
    integer k, r;
    integer m;                       // storm mid-price random walk
    integer s;
    logic [31:0] bp, ap, bq, aq;

    initial begin
        $dumpfile("sim/tb_strategy_engine.vcd");
        $dumpvars(0, tb_strategy_engine);

        rst_n          = 1'b0;
        strat_en       = 1'b1;
        cfg_jump_ticks = 16'd8;
        cfg_max_spread = 16'd6;
        cfg_min_qty    = 32'd5;
        cfg_order_qty  = 32'd50;
        cfg_ref_period = 8'd4;
        cfg_cooldown   = 16'd0;
        bid_valid = 0; bid_price = 0; bid_qty = 0;
        ask_valid = 0; ask_price = 0; ask_qty = 0;
        bbo_update = 0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 jump up -> BUY at ask");
        m_bbo(1, 32'd245000, 32'd20, 1, 32'd245004, 32'd30);   // seed ref=245002
        m_bbo(1, 32'd245010, 32'd20, 1, 32'd245014, 32'd30);   // mid 245012: +10
        check_orders;

        begin_test("T2 jump down -> SELL at bid");
        m_bbo(1, 32'd244998, 32'd25, 1, 32'd245002, 32'd30);   // mid 245000: -12
        check_orders;

        begin_test("T3 sub-threshold move -> silent");
        m_bbo(1, 32'd245002, 32'd20, 1, 32'd245006, 32'd30);   // +4 < 8
        check_orders;

        begin_test("T4 wide spread suppresses");
        m_bbo(1, 32'd245010, 32'd20, 1, 32'd245020, 32'd30);   // jump, spread 10
        check_orders;

        begin_test("T5 thin touch qty suppresses");
        m_bbo(1, 32'd245012, 32'd20, 1, 32'd245016, 32'd2);    // jump, ask_qty 2
        check_orders;

        begin_test("T6 cooldown throttle (manual)");
        resync;
        cfg_cooldown = 16'd40;
        drive_bbo(1, 32'd245000, 32'd20, 1, 32'd245004, 32'd30); // seed 245002
        drive_bbo(1, 32'd245010, 32'd20, 1, 32'd245014, 32'd30); // fires
        expect_ord(SIDE_BUY, 32'd245014, 32'd30);
        exp_orders = exp_orders + 1;
        drive_bbo(1, 32'd245020, 32'd20, 1, 32'd245024, 32'd30); // in cooldown
        exp_supp = exp_supp + 1;
        repeat (60) @(negedge clk);                              // cooldown over
        drive_bbo(1, 32'd245030, 32'd20, 1, 32'd245034, 32'd30); // fires again
        expect_ord(SIDE_BUY, 32'd245034, 32'd30);
        exp_orders = exp_orders + 1;
        cfg_cooldown = 16'd0;
        repeat (60) @(negedge clk);                              // drain last cooldown
        resync;
        check_orders;

        begin_test("T7 strat_en gate");
        strat_en = 1'b0;  m_en = 0;
        m_bbo(1, 32'd245000, 32'd20, 1, 32'd245004, 32'd30);   // seed
        m_bbo(1, 32'd245010, 32'd20, 1, 32'd245014, 32'd30);   // suppressed
        strat_en = 1'b1;  m_en = 1;
        m_bbo(1, 32'd245020, 32'd20, 1, 32'd245024, 32'd30);   // fires
        check_orders;

        begin_test("T8 re-arm after fire");
        m_bbo(1, 32'd245018, 32'd20, 1, 32'd245022, 32'd30);   // -2: silent
        m_bbo(1, 32'd245024, 32'd20, 1, 32'd245028, 32'd30);   // +4: silent
        m_bbo(1, 32'd245034, 32'd20, 1, 32'd245038, 32'd30);   // fresh jump: fires
        check_orders;

        begin_test("T9 slow drift never fires, jump does");
        resync;
        m_bbo(1, 32'd245000, 32'd20, 1, 32'd245004, 32'd30);   // seed
        for (k = 1; k <= 12; k = k + 1)                        // +1 tick per update
            m_bbo(1, 32'd245000 + k[31:0], 32'd20, 1, 32'd245004 + k[31:0], 32'd30);
        m_bbo(1, 32'd245030, 32'd20, 1, 32'd245034, 32'd30);   // real jump
        check_orders;

        begin_test("T10 no phantom fire across a book outage");
        m_bbo(0, 32'd0, 32'd0, 0, 32'd0, 32'd0);               // book gone
        m_bbo(1, 32'd245500, 32'd20, 1, 32'd245504, 32'd30);   // far away: seed only
        check_orders;

        begin_test("T11 thin ask caps order qty");
        m_bbo(1, 32'd245510, 32'd20, 1, 32'd245514, 32'd7);    // jump, ask_qty 7
        check_orders;                                          // model caps to 7

        begin_test("T12 backpressure drop (manual)");
        resync;
        rdy_mode = 1;                                          // risk gate stalled
        drive_bbo(1, 32'd245000, 32'd20, 1, 32'd245004, 32'd30); // seed
        drive_bbo(1, 32'd245010, 32'd20, 1, 32'd245014, 32'd30); // fires, pends
        expect_ord(SIDE_BUY, 32'd245014, 32'd30);
        exp_orders = exp_orders + 1;
        drive_bbo(1, 32'd245020, 32'd20, 1, 32'd245024, 32'd30); // trigger w/ pending
        exp_drop = exp_drop + 1;
        rdy_mode = 0;                                          // release: pending delivers
        repeat (5) @(negedge clk);
        resync;
        check_orders;

        begin_test("T13 random-walk storm vs model");
        m_bbo(1, 32'd245000, 32'd40, 1, 32'd245002, 32'd40);   // seed
        m = 245000;
        for (k = 0; k < 300; k = k + 1) begin
            r = $urandom % 100;
            s = 2 + ($urandom % 2) * 2;                        // spread 2 or 4
            if (r < 60) begin
                m = m + ($urandom % 7) - 3;                    // wiggle -3..+3
            end else if (r < 80) begin
                if ($urandom & 1) m = m + 8 + ($urandom % 8);  // jump up
                else              m = m - 8 - ($urandom % 8);  // jump down
            end else if (r < 90) begin
                s = 8;                                         // wide spread...
                if ($urandom & 1) m = m + 10;                  // ...during a jump
            end
            bq = 20 + ($urandom % 60);
            aq = 20 + ($urandom % 60);
            if (r >= 90) begin                                 // thin touch episode
                if ($urandom & 1) aq = 1 + ($urandom % 4);
                else              bq = 1 + ($urandom % 4);
                m = m - 10;                                    // with a jump
            end
            bp = m - s / 2;
            ap = bp + s[31:0];
            m_bbo(1, bp, bq, 1, ap, aq);
        end
        check_orders;

        // ---- audit ----
        repeat (5) @(negedge clk);
        check_u32("cnt_orders", cnt_orders, exp_orders[31:0]);
        check_u32("cnt_supp",   cnt_supp,   exp_supp[31:0]);
        check_u32("cnt_drop",   cnt_drop,   exp_drop[31:0]);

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
