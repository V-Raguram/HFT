`timescale 1ns/1ps
//=============================================================================
// tb_md_decoder — self-checking testbench for Block ③ (md_decoder)
//
// Builds byte-accurate little-endian EOBI-style packets, keeps a running
// ApplSeqNum, queues every command the DUT should emit, and compares the
// actual command stream against the queue. Random input gaps + ~75%
// cmd_ready backpressure throughout. Test list: docs/blocks/03_md_decoder.md §4.
//=============================================================================

module tb_md_decoder;
    import hft_pkg::*;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic [7:0]  s_tdata;
    logic        s_tvalid;
    logic        s_tlast;
    logic        s_tuser;
    wire         s_tready;
    wire         cmd_valid;
    logic        cmd_ready;
    wire  [1:0]  cmd_op;
    wire         cmd_side;
    wire  [31:0] cmd_secid;
    wire  [31:0] cmd_price;
    wire  [31:0] cmd_qty;
    wire         gap_detected;
    wire  [31:0] cnt_pkts_ok;
    wire  [31:0] cnt_pkts_bad;
    wire  [31:0] cnt_msgs_dec;
    wire  [31:0] cnt_msgs_skip;
    wire  [31:0] cnt_seq_gaps;

    md_decoder dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_tdata       (s_tdata),
        .s_tvalid      (s_tvalid),
        .s_tready      (s_tready),
        .s_tlast       (s_tlast),
        .s_tuser       (s_tuser),
        .cmd_valid     (cmd_valid),
        .cmd_ready     (cmd_ready),
        .cmd_op        (cmd_op),
        .cmd_side      (cmd_side),
        .cmd_secid     (cmd_secid),
        .cmd_price     (cmd_price),
        .cmd_qty       (cmd_qty),
        .gap_detected  (gap_detected),
        .cnt_pkts_ok   (cnt_pkts_ok),
        .cnt_pkts_bad  (cnt_pkts_bad),
        .cnt_msgs_dec  (cnt_msgs_dec),
        .cnt_msgs_skip (cnt_msgs_skip),
        .cnt_seq_gaps  (cnt_seq_gaps)
    );

    // Random book backpressure, ~75% ready
    always @(posedge clk) begin
        if (!rst_n) cmd_ready <= 1'b1;
        else        cmd_ready <= (($urandom % 4) != 0);
    end

    //-------------------------------------------------------------------------
    // Command monitor + gap-pulse counter
    //-------------------------------------------------------------------------
    logic [1:0]  act_op    [0:255];
    logic        act_side  [0:255];
    logic [31:0] act_secid [0:255];
    logic [31:0] act_price [0:255];
    logic [31:0] act_qty   [0:255];
    integer      act_count = 0;
    integer      gap_seen  = 0;

    always @(posedge clk) begin
        if (rst_n && cmd_valid && cmd_ready) begin
            act_op[act_count]    = cmd_op;
            act_side[act_count]  = cmd_side;
            act_secid[act_count] = cmd_secid;
            act_price[act_count] = cmd_price;
            act_qty[act_count]   = cmd_qty;
            act_count = act_count + 1;
        end
        if (rst_n && gap_detected)
            gap_seen = gap_seen + 1;
    end

    //-------------------------------------------------------------------------
    // Expected-command queue
    //-------------------------------------------------------------------------
    logic [1:0]  exp_op    [0:255];
    logic        exp_side  [0:255];
    logic [31:0] exp_secid [0:255];
    logic [31:0] exp_price [0:255];
    logic [31:0] exp_qty   [0:255];
    integer      exp_count = 0;

    task automatic expect_cmd(input logic [1:0]  op,
                              input logic        side,
                              input logic [31:0] secid,
                              input logic [31:0] price,
                              input logic [31:0] qty);
        begin
            exp_op[exp_count]    = op;
            exp_side[exp_count]  = side;
            exp_secid[exp_count] = secid;
            exp_price[exp_count] = price;
            exp_qty[exp_count]   = qty;
            exp_count = exp_count + 1;
        end
    endtask

    //-------------------------------------------------------------------------
    // Little-endian packet builder
    //-------------------------------------------------------------------------
    logic [7:0]  frame_buf [0:2047];
    integer      frame_len;
    integer      wr;
    logic [31:0] tb_seq = 32'd1000;    // running ApplSeqNum

    task automatic put16(input integer off, input logic [15:0] v);
        begin
            frame_buf[off]   = v[7:0];
            frame_buf[off+1] = v[15:8];
        end
    endtask

    task automatic put32(input integer off, input logic [31:0] v);
        begin
            frame_buf[off]   = v[7:0];
            frame_buf[off+1] = v[15:8];
            frame_buf[off+2] = v[23:16];
            frame_buf[off+3] = v[31:24];
        end
    endtask

    // packet header; tb_seq auto-increments unless a jump is forced
    task automatic pkt_begin;
        begin
            put16(0, BLEN_PACKET_HEADER);
            put16(2, TID_PACKET_HEADER);
            put32(4, tb_seq);
            put32(8, 32'h0);                 // TransactTime lo (unused)
            put32(12, 32'h0);                // TransactTime hi
            tb_seq = tb_seq + 1;
            wr = 16;
        end
    endtask

    task automatic add_simple_msg(input logic [15:0] tid,
                                  input logic [31:0] secid,
                                  input logic [31:0] price,
                                  input logic [31:0] qty,
                                  input logic [7:0]  side);
        begin
            put16(wr, 16'd20);
            put16(wr+2, tid);
            put32(wr+4, secid);
            put32(wr+8, price);
            put32(wr+12, qty);
            frame_buf[wr+16] = side;
            frame_buf[wr+17] = 8'h00;
            frame_buf[wr+18] = 8'h00;
            frame_buf[wr+19] = 8'h00;
            wr = wr + 20;
        end
    endtask

    task automatic add_modify(input logic [31:0] secid,
                              input logic [31:0] pprice,
                              input logic [31:0] pqty,
                              input logic [31:0] price,
                              input logic [31:0] qty,
                              input logic [7:0]  side);
        begin
            put16(wr, BLEN_ORDER_MODIFY);
            put16(wr+2, TID_ORDER_MODIFY);
            put32(wr+4, secid);
            put32(wr+8, pprice);
            put32(wr+12, pqty);
            put32(wr+16, price);
            put32(wr+20, qty);
            frame_buf[wr+24] = side;
            frame_buf[wr+25] = 8'h00;
            frame_buf[wr+26] = 8'h00;
            frame_buf[wr+27] = 8'h00;
            wr = wr + 28;
        end
    endtask

    task automatic add_unknown(input logic [15:0] tid, input integer blen);
        integer i;
        begin
            put16(wr, blen[15:0]);
            put16(wr+2, tid);
            for (i = 4; i < blen; i = i + 1)
                frame_buf[wr+i] = 8'hEE;
            wr = wr + blen;
        end
    endtask

    // Negedge driver (same scheme as blocks ①/②) + optional abort on last byte
    task automatic send_frame(input integer gaps, input integer abort_last);
        integer i;
        integer pending;
        begin
            frame_len = wr;
            i       = 0;
            pending = 0;
            while (i < frame_len) begin
                @(negedge clk);
                if (!pending && gaps && (($urandom % 4) == 0)) begin
                    s_tvalid = 1'b0;
                    s_tlast  = 1'b0;
                    s_tuser  = 1'b0;
                end else begin
                    s_tdata  = frame_buf[i];
                    s_tvalid = 1'b1;
                    s_tlast  = (i == frame_len - 1);
                    s_tuser  = (i == frame_len - 1) && (abort_last != 0);
                    if (s_tready) begin
                        i       = i + 1;
                        pending = 0;
                    end else begin
                        pending = 1;
                    end
                end
            end
            @(negedge clk);
            s_tvalid = 1'b0;
            s_tlast  = 1'b0;
            s_tuser  = 1'b0;
            s_tdata  = 8'h00;
        end
    endtask

    //-------------------------------------------------------------------------
    // Checkers
    //-------------------------------------------------------------------------
    integer errs = 0;
    integer e0;
    integer chk_base;
    reg [8*48-1:0] tname;

    task automatic begin_test(input [8*48-1:0] name);
        begin
            tname    = name;
            e0       = errs;
            chk_base = exp_count;   // = act_count if all previous tests matched
        end
    endtask

    // flush, then compare every newly expected command against actuals
    task automatic check_cmds;
        integer j;
        begin
            repeat (40) @(negedge clk);
            if (act_count != exp_count) begin
                $display("FAIL [%0s]: expected %0d commands total, got %0d",
                         tname, exp_count, act_count);
                errs = errs + 1;
            end else begin
                for (j = chk_base; j < exp_count; j = j + 1) begin
                    if (act_op[j] !== exp_op[j]
                        || act_side[j] !== exp_side[j]
                        || act_secid[j] !== exp_secid[j]
                        || act_price[j] !== exp_price[j]
                        || act_qty[j] !== exp_qty[j]) begin
                        $display("FAIL [%0s]: cmd %0d mismatch:", tname, j);
                        $display("  exp op=%0d side=%0d secid=%0d price=%0d qty=%0d",
                                 exp_op[j], exp_side[j], exp_secid[j],
                                 exp_price[j], exp_qty[j]);
                        $display("  got op=%0d side=%0d secid=%0d price=%0d qty=%0d",
                                 act_op[j], act_side[j], act_secid[j],
                                 act_price[j], act_qty[j]);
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
    localparam logic [31:0] SEC_RELIANCE = 32'd500325;   // BSE scrip code!

    initial begin
        $dumpfile("sim/tb_md_decoder.vcd");
        $dumpvars(0, tb_md_decoder);

        rst_n    = 1'b0;
        s_tdata  = 8'h00;
        s_tvalid = 1'b0;
        s_tlast  = 1'b0;
        s_tuser  = 1'b0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 PH + OrderAdd -> 1 ADD");
        pkt_begin;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd245650, 32'd100, EOBI_SIDE_BUY);
        expect_cmd(OP_ADD, SIDE_BUY, SEC_RELIANCE, 32'd245650, 32'd100);
        send_frame(0, 0);
        check_cmds;

        begin_test("T2 Add + Delete + Trade -> 3 cmds");
        pkt_begin;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd245700, 32'd50, EOBI_SIDE_BUY);
        add_simple_msg(TID_ORDER_DELETE, SEC_RELIANCE, 32'd245900, 32'd75, EOBI_SIDE_SELL);
        add_simple_msg(TID_EXEC_SUMMARY, SEC_RELIANCE, 32'd245800, 32'd25, EOBI_SIDE_SELL);
        expect_cmd(OP_ADD,    SIDE_BUY,  SEC_RELIANCE, 32'd245700, 32'd50);
        expect_cmd(OP_REMOVE, SIDE_SELL, SEC_RELIANCE, 32'd245900, 32'd75);
        expect_cmd(OP_TRADE,  SIDE_SELL, SEC_RELIANCE, 32'd245800, 32'd25);
        send_frame(0, 0);
        check_cmds;

        begin_test("T3 Modify -> REMOVE(prev) + ADD(new)");
        pkt_begin;
        add_modify(SEC_RELIANCE, 32'd245700, 32'd50, 32'd245750, 32'd60, EOBI_SIDE_BUY);
        expect_cmd(OP_REMOVE, SIDE_BUY, SEC_RELIANCE, 32'd245700, 32'd50);
        expect_cmd(OP_ADD,    SIDE_BUY, SEC_RELIANCE, 32'd245750, 32'd60);
        send_frame(0, 0);
        check_cmds;

        begin_test("T4 heartbeat (PH only) -> no cmds");
        pkt_begin;
        send_frame(0, 0);
        check_cmds;

        begin_test("T5 unknown TID between knowns -> skipped");
        pkt_begin;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd246000, 32'd10, EOBI_SIDE_SELL);
        add_unknown(16'd13333, 24);
        add_simple_msg(TID_ORDER_DELETE, SEC_RELIANCE, 32'd246000, 32'd10, EOBI_SIDE_SELL);
        expect_cmd(OP_ADD,    SIDE_SELL, SEC_RELIANCE, 32'd246000, 32'd10);
        expect_cmd(OP_REMOVE, SIDE_SELL, SEC_RELIANCE, 32'd246000, 32'd10);
        send_frame(0, 0);
        check_cmds;

        begin_test("T6 sequence jump -> gap counted, still decodes");
        tb_seq = tb_seq + 7;                 // lose 7 packets
        pkt_begin;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd246100, 32'd30, EOBI_SIDE_BUY);
        expect_cmd(OP_ADD, SIDE_BUY, SEC_RELIANCE, 32'd246100, 32'd30);
        send_frame(0, 0);
        check_cmds;

        begin_test("T7 tuser abort mid-message");
        pkt_begin;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd246200, 32'd40, EOBI_SIDE_BUY);
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd246300, 32'd45, EOBI_SIDE_BUY);
        wr = wr - 10;                        // cut the 2nd message short
        expect_cmd(OP_ADD, SIDE_BUY, SEC_RELIANCE, 32'd246200, 32'd40);
        send_frame(0, 1);                    // abort on final byte
        check_cmds;

        begin_test("T8 first message not a PacketHeader");
        wr = 0;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd246400, 32'd50, EOBI_SIDE_BUY);
        send_frame(0, 0);
        check_cmds;                          // nothing expected

        begin_test("T9 BodyLen < 8 poisons packet");
        pkt_begin;
        put16(wr, 16'd6);                    // impossible BodyLen
        put16(wr+2, TID_ORDER_ADD);
        frame_buf[wr+4] = 8'hAA;
        frame_buf[wr+5] = 8'hBB;
        wr = wr + 6;
        send_frame(0, 0);
        check_cmds;                          // nothing expected

        begin_test("T10 bad side value -> msg skipped, pkt ok");
        pkt_begin;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd246500, 32'd60, 8'd5);
        send_frame(0, 0);
        check_cmds;                          // nothing expected

        begin_test("T11 Add+Modify+Delete, gaps+backpressure");
        pkt_begin;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd246600, 32'd70, EOBI_SIDE_SELL);
        add_modify(SEC_RELIANCE, 32'd246600, 32'd70, 32'd246550, 32'd80, EOBI_SIDE_SELL);
        add_simple_msg(TID_ORDER_DELETE, SEC_RELIANCE, 32'd246550, 32'd80, EOBI_SIDE_SELL);
        expect_cmd(OP_ADD,    SIDE_SELL, SEC_RELIANCE, 32'd246600, 32'd70);
        expect_cmd(OP_REMOVE, SIDE_SELL, SEC_RELIANCE, 32'd246600, 32'd70);
        expect_cmd(OP_ADD,    SIDE_SELL, SEC_RELIANCE, 32'd246550, 32'd80);
        expect_cmd(OP_REMOVE, SIDE_SELL, SEC_RELIANCE, 32'd246550, 32'd80);
        send_frame(1, 0);
        check_cmds;

        begin_test("T12 truncation without tuser");
        pkt_begin;
        add_simple_msg(TID_ORDER_ADD, SEC_RELIANCE, 32'd246700, 32'd90, EOBI_SIDE_BUY);
        wr = wr - 7;                         // tlast lands mid-body
        send_frame(0, 0);
        check_cmds;                          // nothing expected

        // ---- audit ----
        // ok: T1..T6, T10, T11 = 8   bad: T7, T8, T9, T12 = 4
        // msgs decoded: 1+3+1+0+2+1+1+3 = 12   skipped: T5 unknown + T10 side = 2
        // seq gaps: T6 = 1   gap pulses: T6 + (T7,T8,T9,T12 bad ends) = 5
        check_u32("cnt_pkts_ok",   cnt_pkts_ok,   32'd8);
        check_u32("cnt_pkts_bad",  cnt_pkts_bad,  32'd4);
        check_u32("cnt_msgs_dec",  cnt_msgs_dec,  32'd12);
        check_u32("cnt_msgs_skip", cnt_msgs_skip, 32'd2);
        check_u32("cnt_seq_gaps",  cnt_seq_gaps,  32'd1);
        check_u32("gap_pulses",    gap_seen[31:0], 32'd5);

        if (errs == 0) $display("\n== ALL TESTS PASSED ==");
        else           $display("\n== %0d ERROR(S) ==", errs);
        $finish;
    end

    // Watchdog
    initial begin
        #1000000;
        $display("FAIL: watchdog timeout");
        $finish;
    end

endmodule
