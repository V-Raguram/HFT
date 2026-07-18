`timescale 1ns/1ps
//=============================================================================
// tb_eti_encoder — self-checking testbench for Block ⑧ (eti_encoder)
//
// For every order sent, the TB independently constructs the expected
// 32-byte little-endian NewOrderSingle image (own LE writer, block ③
// builder style) and compares the emitted stream byte-for-byte including
// tlast. Random downstream backpressure throughout.
// Test list: docs/blocks/08_eti_encoder.md §4.
//=============================================================================

module tb_eti_encoder;
    import hft_pkg::*;

    localparam logic [31:0] SECID = 32'd500325;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic        s_valid;
    wire         s_ready;
    logic        s_side;
    logic [31:0] s_price, s_qty;
    wire  [7:0]  m_tdata;
    wire         m_tvalid, m_tlast;
    logic        m_tready;
    wire  [31:0] cnt_sent;
    wire  [63:0] last_clordid;

    eti_encoder dut (
        .clk          (clk),
        .rst_n        (rst_n),
        .cfg_secid    (SECID),
        .s_valid      (s_valid),
        .s_ready      (s_ready),
        .s_side       (s_side),
        .s_price      (s_price),
        .s_qty        (s_qty),
        .m_tdata      (m_tdata),
        .m_tvalid     (m_tvalid),
        .m_tready     (m_tready),
        .m_tlast      (m_tlast),
        .cnt_sent     (cnt_sent),
        .last_clordid (last_clordid)
    );

    // downstream ready: 0 = ~75% random, 1 = heavy backpressure (~30%)
    integer rdy_mode = 0;
    always @(posedge clk) begin
        if (!rst_n)           m_tready <= 1'b1;
        else if (rdy_mode==1) m_tready <= (($urandom % 10) < 3);
        else                  m_tready <= (($urandom % 4) != 0);
    end

    //-------------------------------------------------------------------------
    // Byte monitor + expected stream
    //-------------------------------------------------------------------------
    logic [7:0] act_bytes [0:4095];
    logic       act_lasts [0:4095];
    integer     act_count = 0;

    always @(posedge clk) begin
        if (rst_n && m_tvalid && m_tready) begin
            act_bytes[act_count] = m_tdata;
            act_lasts[act_count] = m_tlast;
            act_count = act_count + 1;
        end
    end

    logic [7:0] exp_bytes [0:4095];
    logic       exp_lasts [0:4095];
    integer     exp_count = 0;

    // independent little-endian image builder
    logic [7:0]  tmp [0:31];
    logic [63:0] tb_clordid = 64'd0;

    task automatic p16(input integer off, input logic [15:0] v);
        begin tmp[off] = v[7:0]; tmp[off+1] = v[15:8]; end
    endtask
    task automatic p32(input integer off, input logic [31:0] v);
        begin
            tmp[off]   = v[7:0];   tmp[off+1] = v[15:8];
            tmp[off+2] = v[23:16]; tmp[off+3] = v[31:24];
        end
    endtask
    task automatic p64(input integer off, input logic [63:0] v);
        begin p32(off, v[31:0]); p32(off+4, v[63:32]); end
    endtask

    task automatic build_expected(input logic side,
                                  input logic [31:0] price,
                                  input logic [31:0] qty);
        integer i;
        begin
            tb_clordid = tb_clordid + 1;
            p32(0,  BLEN_NEW_ORDER);
            p16(4,  TID_NEW_ORDER_SINGLE);
            p16(6,  16'h0000);
            p64(8,  tb_clordid);
            p32(16, SECID);
            p32(20, price);
            p32(24, qty);
            tmp[28] = (side == SIDE_SELL) ? EOBI_SIDE_SELL : EOBI_SIDE_BUY;
            tmp[29] = ORDTYPE_LIMIT;
            tmp[30] = TIF_IOC;
            tmp[31] = 8'h00;
            for (i = 0; i < 32; i = i + 1) begin
                exp_bytes[exp_count] = tmp[i];
                exp_lasts[exp_count] = (i == 31);
                exp_count = exp_count + 1;
            end
        end
    endtask

    //-------------------------------------------------------------------------
    // Driver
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
            build_expected(side, price, qty);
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
        integer j;
        integer guard;
        begin
            // adaptive drain: heavy backpressure can stretch a 32-byte
            // message far beyond a fixed wait
            guard = 0;
            while ((act_count < exp_count) && (guard < 2000)) begin
                @(negedge clk);
                guard = guard + 1;
            end
            repeat (5) @(negedge clk);
            if (act_count != exp_count) begin
                $display("FAIL [%0s]: expected %0d bytes total, got %0d",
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

    //-------------------------------------------------------------------------
    // Test sequence
    //-------------------------------------------------------------------------
    integer k;

    initial begin
        $dumpfile("sim/tb_eti_encoder.vcd");
        $dumpvars(0, tb_eti_encoder);

        rst_n   = 1'b0;
        s_valid = 1'b0;
        s_side  = SIDE_BUY;
        s_price = 32'd0;
        s_qty   = 32'd0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 single BUY order byte-exact");
        send_ord(SIDE_BUY, 32'd245650, 32'd100);
        check_stream;

        begin_test("T2 ClOrdID increments on the wire");
        send_ord(SIDE_BUY,  32'd245700, 32'd10);
        send_ord(SIDE_SELL, 32'd245600, 32'd20);
        check_stream;                            // images carry ClOrdID 2, 3

        begin_test("T3 order offered mid-stream waits");
        @(negedge clk);
        s_valid = 1'b1; s_side = SIDE_BUY; s_price = 32'd245800; s_qty = 32'd30;
        while (!s_ready) @(negedge clk);
        @(negedge clk);                          // order A accepted, streaming
        s_side = SIDE_SELL; s_price = 32'd245900; s_qty = 32'd40;  // offer B now
        build_expected(SIDE_BUY, 32'd245800, 32'd30);
        if (s_ready !== 1'b0) begin
            $display("FAIL [%0s]: s_ready high mid-stream", tname);
            errs = errs + 1;
        end
        while (!s_ready) @(negedge clk);         // B waits for A to finish
        @(negedge clk);
        s_valid = 1'b0;
        build_expected(SIDE_SELL, 32'd245900, 32'd40);
        check_stream;

        begin_test("T4 heavy backpressure");
        rdy_mode = 1;
        send_ord(SIDE_BUY, 32'd245123, 32'd55);
        check_stream;
        rdy_mode = 0;

        begin_test("T5 SELL side encoding");
        send_ord(SIDE_SELL, 32'd245400, 32'd60);
        check_stream;

        begin_test("T6 extreme field values");
        send_ord(SIDE_BUY, 32'h0000_0000, 32'hFFFF_FFFF);
        send_ord(SIDE_SELL, 32'hFFFF_FFFF, 32'h0000_0001);
        check_stream;

        begin_test("T7 50-order random storm");
        for (k = 0; k < 50; k = k + 1) begin
            send_ord(($urandom & 1) ? SIDE_SELL : SIDE_BUY,
                     32'd244000 + ($urandom % 2000),
                     32'd1 + ($urandom % 100));
            repeat ($urandom % 4) @(negedge clk);
        end
        check_stream;

        // ---- audit ----
        repeat (5) @(negedge clk);
        if (cnt_sent !== tb_clordid[31:0]) begin
            $display("FAIL [audit]: cnt_sent=%0d expected %0d",
                     cnt_sent, tb_clordid[31:0]);
            errs = errs + 1;
        end
        if (last_clordid !== tb_clordid) begin
            $display("FAIL [audit]: last_clordid=%0d expected %0d",
                     last_clordid, tb_clordid);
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
