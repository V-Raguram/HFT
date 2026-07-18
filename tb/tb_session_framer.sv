`timescale 1ns/1ps
//=============================================================================
// tb_session_framer — self-checking testbench for Block ⑨ (session_framer)
//
// Byte-exact expected-stream comparison. The TB mirrors MsgSeqNum itself
// and builds every expected frame (logon / heartbeat / framed message)
// independently. Heartbeat tests bound-wait on the counter and then set
// cfg_hb_interval=0 (disable) so frame CONTENT stays deterministic even
// where heartbeat timing is approximate.
// Test list: docs/blocks/09_session_framer.md §4.
//=============================================================================

module tb_session_framer;
    import hft_pkg::*;

    localparam logic [15:0] SESSID = 16'd7;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic        connect, disconnect;
    logic [31:0] cfg_hb_interval;
    logic [7:0]  s_tdata;
    logic        s_tvalid, s_tlast;
    wire         s_tready;
    wire  [7:0]  m_tdata;
    wire         m_tvalid, m_tlast;
    logic        m_tready;
    wire         session_active;
    wire  [31:0] next_seq, cnt_frames, cnt_orders, cnt_heartbeats, cnt_errs;

    session_framer dut (
        .clk             (clk),
        .rst_n           (rst_n),
        .connect         (connect),
        .disconnect      (disconnect),
        .cfg_session_id  (SESSID),
        .cfg_hb_interval (cfg_hb_interval),
        .s_tdata         (s_tdata),
        .s_tvalid        (s_tvalid),
        .s_tready        (s_tready),
        .s_tlast         (s_tlast),
        .m_tdata         (m_tdata),
        .m_tvalid        (m_tvalid),
        .m_tready        (m_tready),
        .m_tlast         (m_tlast),
        .session_active  (session_active),
        .next_seq        (next_seq),
        .cnt_frames      (cnt_frames),
        .cnt_orders      (cnt_orders),
        .cnt_heartbeats  (cnt_heartbeats),
        .cnt_errs        (cnt_errs)
    );

    // wire-side ready: 0 = ~75% random, 1 = heavy (~30%)
    integer rdy_mode = 0;
    always @(posedge clk) begin
        if (!rst_n)           m_tready <= 1'b1;
        else if (rdy_mode==1) m_tready <= (($urandom % 10) < 3);
        else                  m_tready <= (($urandom % 4) != 0);
    end

    //-------------------------------------------------------------------------
    // Byte monitor + expected stream
    //-------------------------------------------------------------------------
    logic [7:0] act_bytes [0:8191];
    logic       act_lasts [0:8191];
    integer     act_count = 0;

    always @(posedge clk) begin
        if (rst_n && m_tvalid && m_tready) begin
            act_bytes[act_count] = m_tdata;
            act_lasts[act_count] = m_tlast;
            act_count = act_count + 1;
        end
    end

    logic [7:0] exp_bytes [0:8191];
    logic       exp_lasts [0:8191];
    integer     exp_count = 0;
    logic [31:0] tb_seq   = 32'd1;      // TB's MsgSeqNum mirror

    task automatic xb(input logic [7:0] b, input logic last);
        begin
            exp_bytes[exp_count] = b;
            exp_lasts[exp_count] = last;
            exp_count = exp_count + 1;
        end
    endtask

    task automatic exp_hdr(input logic [15:0] flen);
        begin
            xb(flen[7:0], 0);  xb(flen[15:8], 0);
            xb(SESSID[7:0], 0); xb(SESSID[15:8], 0);
            xb(tb_seq[7:0], 0);  xb(tb_seq[15:8], 0);
            xb(tb_seq[23:16], 0); xb(tb_seq[31:24], 0);
        end
    endtask

    task automatic exp_logon;
        begin
            tb_seq = 32'd1;
            exp_hdr(16'd24);
            xb(8'd16,0); xb(8'd0,0); xb(8'd0,0); xb(8'd0,0);       // BodyLen 16
            xb(TID_SESSION_LOGON[7:0],0); xb(TID_SESSION_LOGON[15:8],0);
            xb(8'd0,0); xb(8'd0,0);                                 // pad
            xb(SESSID[7:0],0); xb(SESSID[15:8],0); xb(8'd0,0); xb(8'd0,0);
            xb(8'd0,0); xb(8'd0,0); xb(8'd0,0); xb(8'd0,1);         // pad, last
            tb_seq = tb_seq + 1;
        end
    endtask

    task automatic exp_hb;
        begin
            exp_hdr(16'd16);
            xb(8'd8,0); xb(8'd0,0); xb(8'd0,0); xb(8'd0,0);         // BodyLen 8
            xb(TID_HEARTBEAT[7:0],0); xb(TID_HEARTBEAT[15:8],0);
            xb(8'd0,0); xb(8'd0,1);                                 // pad, last
            tb_seq = tb_seq + 1;
        end
    endtask

    //-------------------------------------------------------------------------
    // Message builder + driver (plays the eti_encoder role)
    //-------------------------------------------------------------------------
    logic [7:0] msg_buf [0:63];
    integer     msg_len;

    task automatic build_msg(input integer bodylen, input logic [7:0] seed);
        integer i;
        begin
            msg_buf[0] = bodylen[7:0];
            msg_buf[1] = bodylen[15:8];
            msg_buf[2] = 8'd0;
            msg_buf[3] = 8'd0;
            for (i = 4; i < bodylen; i = i + 1)
                msg_buf[i] = seed + i[7:0];
            msg_len = bodylen;
        end
    endtask

    // queue the expected framed image of msg_buf
    task automatic exp_msg_frame;
        integer i;
        begin
            exp_hdr(16'd8 + msg_len[15:0]);
            for (i = 0; i < msg_len; i = i + 1)
                xb(msg_buf[i], (i == msg_len - 1));
            tb_seq = tb_seq + 1;
        end
    endtask

    task automatic send_msg(input integer gaps);
        integer i;
        integer pending;
        begin
            i       = 0;
            pending = 0;
            while (i < msg_len) begin
                @(negedge clk);
                if (!pending && gaps && (($urandom % 4) == 0)) begin
                    s_tvalid = 1'b0;
                    s_tlast  = 1'b0;
                end else begin
                    s_tdata  = msg_buf[i];
                    s_tvalid = 1'b1;
                    s_tlast  = (i == msg_len - 1);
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
        end
    endtask

    task automatic pulse_connect;
        begin
            @(negedge clk); connect = 1'b1;
            @(negedge clk); connect = 1'b0;
        end
    endtask

    task automatic pulse_disconnect;
        begin
            @(negedge clk); disconnect = 1'b1;
            @(negedge clk); disconnect = 1'b0;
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
            guard = 0;
            while ((act_count < exp_count) && (guard < 3000)) begin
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
    integer k, guard;
    integer hb_total = 0;

    initial begin
        $dumpfile("sim/tb_session_framer.vcd");
        $dumpvars(0, tb_session_framer);

        rst_n           = 1'b0;
        connect         = 1'b0;
        disconnect      = 1'b0;
        cfg_hb_interval = 32'd0;         // heartbeats off by default
        s_tdata  = 8'h00;
        s_tvalid = 1'b0;
        s_tlast  = 1'b0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 connect -> logon frame");
        pulse_connect;
        exp_logon;
        check_stream;
        if (session_active !== 1'b1) begin
            $display("FAIL [%0s]: session not active", tname); errs = errs + 1;
        end

        begin_test("T2 one framed order message");
        build_msg(32, 8'h40);
        exp_msg_frame;
        send_msg(0);
        check_stream;

        begin_test("T3 seq increments; FrameLen follows BodyLen");
        build_msg(32, 8'h50);
        exp_msg_frame;
        send_msg(0);
        build_msg(20, 8'h60);            // shorter message: peek must adapt
        exp_msg_frame;
        send_msg(0);
        check_stream;

        begin_test("T4 idle heartbeats");
        cfg_hb_interval = 32'd50;
        guard = 0;
        while ((cnt_heartbeats < hb_total + 2) && (guard < 2000)) begin
            @(negedge clk);
            guard = guard + 1;
        end
        cfg_hb_interval = 32'd0;
        hb_total = hb_total + 2;
        exp_hb;
        exp_hb;
        check_stream;

        begin_test("T5 traffic suppresses heartbeats");
        cfg_hb_interval = 32'd200;
        for (k = 0; k < 3; k = k + 1) begin
            build_msg(32, 8'h70 + k[7:0]);
            exp_msg_frame;
            send_msg(0);
        end
        cfg_hb_interval = 32'd0;
        check_stream;
        check_u32("cnt_heartbeats(T5)", cnt_heartbeats, hb_total[31:0]);

        begin_test("T6 orders precede a due heartbeat");
        cfg_hb_interval = 32'd60;
        build_msg(32, 8'h90);
        exp_msg_frame;
        send_msg(0);
        build_msg(32, 8'hA0);
        exp_msg_frame;
        send_msg(0);
        guard = 0;
        while ((cnt_heartbeats < hb_total + 1) && (guard < 2000)) begin
            @(negedge clk);
            guard = guard + 1;
        end
        cfg_hb_interval = 32'd0;
        hb_total = hb_total + 1;
        exp_hb;
        check_stream;

        begin_test("T7 heavy output backpressure");
        rdy_mode = 1;
        build_msg(32, 8'hB0);
        exp_msg_frame;
        send_msg(0);
        check_stream;
        rdy_mode = 0;

        begin_test("T8 gappy input stream");
        build_msg(32, 8'hC0);
        exp_msg_frame;
        send_msg(1);
        check_stream;

        begin_test("T9 disconnect stalls, reconnect restarts seq");
        pulse_disconnect;
        repeat (3) @(negedge clk);
        if (session_active !== 1'b0) begin
            $display("FAIL [%0s]: still active", tname); errs = errs + 1;
        end
        // offer a byte while down: must not be accepted, nothing emitted
        @(negedge clk);
        s_tvalid = 1'b1; s_tdata = 8'd32; s_tlast = 1'b0;
        for (k = 0; k < 20; k = k + 1) begin
            @(negedge clk);
            if (s_tready !== 1'b0) begin
                $display("FAIL [%0s]: s_tready high while down", tname);
                errs = errs + 1;
                k = 20;
            end
        end
        s_tvalid = 1'b0;
        if (act_count != exp_count) begin
            $display("FAIL [%0s]: bytes leaked while down", tname);
            errs = errs + 1;
        end
        pulse_connect;
        exp_logon;                       // resets tb_seq to 1, then 2
        build_msg(32, 8'hD0);
        exp_msg_frame;
        send_msg(0);
        check_stream;

        // ---- audit ----
        repeat (5) @(negedge clk);
        check_u32("cnt_orders",     cnt_orders,     32'd11);
        check_u32("cnt_heartbeats", cnt_heartbeats, hb_total[31:0]);
        check_u32("cnt_frames",     cnt_frames,     32'd16);  // 2 logon + 11 ord + 3 hb
        check_u32("cnt_errs",       cnt_errs,       32'd0);
        check_u32("next_seq",       next_seq,       tb_seq);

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
