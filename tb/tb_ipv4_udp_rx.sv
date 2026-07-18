`timescale 1ns/1ps
//=============================================================================
// tb_ipv4_udp_rx — self-checking testbench for Block ② (ipv4_udp_rx)
//
// Same timing scheme as tb_eth_mac_rx: drive on negedge, sample on posedge.
// The packet builder constructs real IPv4/UDP wire data — correct big-endian
// fields and a genuine Internet checksum — with knobs to break each thing
// the DUT must catch. Test list: docs/blocks/02_ipv4_udp_rx.md §4.
//=============================================================================

module tb_ipv4_udp_rx;

    localparam logic [31:0] FEED_IP    = 32'hEF01_0203;  // 239.1.2.3
    localparam logic [31:0] WRONG_IP   = 32'hEF01_0204;  // 239.1.2.4
    localparam logic [15:0] FEED_PORT  = 16'd59500;
    localparam logic [15:0] WRONG_PORT = 16'd59501;
    localparam logic [31:0] SRC_IP     = 32'h0A14_1E28;  // 10.20.30.40
    localparam logic [7:0]  PROTO_UDP  = 8'd17;
    localparam logic [7:0]  PROTO_TCP  = 8'd6;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic [7:0]  s_tdata;
    logic        s_tvalid;
    logic        s_tlast;
    wire         s_tready;
    wire  [7:0]  m_tdata;
    wire         m_tvalid;
    wire         m_tlast;
    wire         m_tuser;
    logic        m_tready;
    wire  [31:0] cnt_pkts_ok;
    wire  [31:0] cnt_pkts_drop;
    wire  [31:0] cnt_pkts_err;

    ipv4_udp_rx dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .cfg_ip_daddr  (FEED_IP),
        .cfg_udp_dport (FEED_PORT),
        .s_tdata       (s_tdata),
        .s_tvalid      (s_tvalid),
        .s_tready      (s_tready),
        .s_tlast       (s_tlast),
        .m_tdata       (m_tdata),
        .m_tvalid      (m_tvalid),
        .m_tready      (m_tready),
        .m_tlast       (m_tlast),
        .m_tuser       (m_tuser),
        .cnt_pkts_ok   (cnt_pkts_ok),
        .cnt_pkts_drop (cnt_pkts_drop),
        .cnt_pkts_err  (cnt_pkts_err)
    );

    // Random downstream backpressure, ~75% ready
    always @(posedge clk) begin
        if (!rst_n) m_tready <= 1'b1;
        else        m_tready <= (($urandom % 4) != 0);
    end

    //-------------------------------------------------------------------------
    // Output monitor
    //-------------------------------------------------------------------------
    logic [7:0] rx_bytes [0:4095];
    logic       rx_lasts [0:4095];
    logic       rx_users [0:4095];
    integer     rx_count = 0;

    always @(posedge clk) begin
        if (rst_n && m_tvalid && m_tready) begin
            rx_bytes[rx_count] = m_tdata;
            rx_lasts[rx_count] = m_tlast;
            rx_users[rx_count] = m_tuser;
            rx_count = rx_count + 1;
        end
    end

    //-------------------------------------------------------------------------
    // Packet builder: IPv4 + UDP + payload (+ Ethernet min-frame padding)
    //-------------------------------------------------------------------------
    logic [7:0] frame_buf [0:2047];
    integer     frame_len;

    task automatic build_udp_pkt(
        input logic [31:0] dip,
        input logic [15:0] dport,
        input integer      payload_len,
        input integer      pad_len,       // zero-padding after the datagram
        input logic [7:0]  seed,
        input integer      corrupt_csum,
        input integer      set_mf,        // set More-Fragments flag
        input logic [7:0]  proto,
        input logic [7:0]  vihl           // normally 8'h45
    );
        integer i;
        integer csum;
        integer totlen;
        integer udplen;
        begin
            totlen = 20 + 8 + payload_len;
            udplen = 8 + payload_len;
            // --- IPv4 header ---
            frame_buf[0]  = vihl;
            frame_buf[1]  = 8'h00;
            frame_buf[2]  = (totlen >> 8) & 255;
            frame_buf[3]  = totlen & 255;
            frame_buf[4]  = 8'h00;                       // identification
            frame_buf[5]  = 8'h00;
            frame_buf[6]  = set_mf ? 8'h20 : 8'h40;      // MF : DF
            frame_buf[7]  = 8'h00;
            frame_buf[8]  = 8'h40;                       // TTL 64
            frame_buf[9]  = proto;
            frame_buf[10] = 8'h00;                       // checksum placeholder
            frame_buf[11] = 8'h00;
            frame_buf[12] = SRC_IP[31:24];
            frame_buf[13] = SRC_IP[23:16];
            frame_buf[14] = SRC_IP[15:8];
            frame_buf[15] = SRC_IP[7:0];
            frame_buf[16] = dip[31:24];
            frame_buf[17] = dip[23:16];
            frame_buf[18] = dip[15:8];
            frame_buf[19] = dip[7:0];
            // genuine Internet checksum over the ten header words
            csum = 0;
            for (i = 0; i < 20; i = i + 2)
                csum = csum + (frame_buf[i] << 8) + frame_buf[i+1];
            csum = (csum & 'hFFFF) + (csum >> 16);
            csum = (csum & 'hFFFF) + (csum >> 16);
            csum = (~csum) & 'hFFFF;
            if (corrupt_csum) csum = csum ^ 'h5A5A;
            frame_buf[10] = (csum >> 8) & 255;
            frame_buf[11] = csum & 255;
            // --- UDP header ---
            frame_buf[20] = 8'hC0;                       // src port 49152
            frame_buf[21] = 8'h00;
            frame_buf[22] = dport[15:8];
            frame_buf[23] = dport[7:0];
            frame_buf[24] = (udplen >> 8) & 255;
            frame_buf[25] = udplen & 255;
            frame_buf[26] = 8'h00;                       // UDP csum 0 = unused
            frame_buf[27] = 8'h00;
            // --- payload + padding ---
            for (i = 0; i < payload_len; i = i + 1)
                frame_buf[28+i] = seed + i;
            for (i = 0; i < pad_len; i = i + 1)
                frame_buf[28+payload_len+i] = 8'h00;
            frame_len = 28 + payload_len + pad_len;
        end
    endtask

    // Same race-free negedge driver as block ①
    task automatic send_frame(input integer gaps);
        integer i;
        integer pending;
        begin
            i       = 0;
            pending = 0;
            while (i < frame_len) begin
                @(negedge clk);
                if (!pending && gaps && (($urandom % 4) == 0)) begin
                    s_tvalid = 1'b0;
                    s_tlast  = 1'b0;
                end else begin
                    s_tdata  = frame_buf[i];
                    s_tvalid = 1'b1;
                    s_tlast  = (i == frame_len - 1);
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
            s_tdata  = 8'h00;
        end
    endtask

    //-------------------------------------------------------------------------
    // Checkers
    //-------------------------------------------------------------------------
    integer errs = 0;
    integer e0;
    integer exp_rx_base;
    reg [8*48-1:0] tname;

    task automatic begin_test(input [8*48-1:0] name);
        begin
            tname       = name;
            e0          = errs;
            exp_rx_base = rx_count;
        end
    endtask

    // clean delivery: payload matches frame_buf[28+..], tlast on final byte,
    // tuser never set
    task automatic check_accepted(input integer payload_len);
        integer j;
        begin
            repeat (30) @(negedge clk);
            if (rx_count != exp_rx_base + payload_len) begin
                $display("FAIL [%0s]: expected %0d payload bytes, got %0d",
                         tname, payload_len, rx_count - exp_rx_base);
                errs = errs + 1;
            end else begin
                for (j = 0; j < payload_len; j = j + 1) begin
                    if (rx_bytes[exp_rx_base + j] !== frame_buf[28 + j]) begin
                        $display("FAIL [%0s]: byte %0d expected %02x got %02x",
                                 tname, j, frame_buf[28+j], rx_bytes[exp_rx_base+j]);
                        errs = errs + 1;
                    end
                    if (rx_lasts[exp_rx_base + j] !== (j == payload_len - 1)) begin
                        $display("FAIL [%0s]: tlast wrong at byte %0d", tname, j);
                        errs = errs + 1;
                    end
                    if (rx_users[exp_rx_base + j] !== 1'b0) begin
                        $display("FAIL [%0s]: spurious abort at byte %0d", tname, j);
                        errs = errs + 1;
                    end
                end
            end
            if (errs == e0) $display("PASS [%0s]", tname);
        end
    endtask

    // truncated delivery: fwd_len bytes escape, final one carries tlast+tuser
    task automatic check_aborted(input integer fwd_len);
        integer j;
        begin
            repeat (30) @(negedge clk);
            if (rx_count != exp_rx_base + fwd_len) begin
                $display("FAIL [%0s]: expected %0d forwarded bytes, got %0d",
                         tname, fwd_len, rx_count - exp_rx_base);
                errs = errs + 1;
            end else begin
                for (j = 0; j < fwd_len; j = j + 1) begin
                    if (rx_lasts[exp_rx_base + j] !== (j == fwd_len - 1)) begin
                        $display("FAIL [%0s]: tlast wrong at byte %0d", tname, j);
                        errs = errs + 1;
                    end
                    if (rx_users[exp_rx_base + j] !== (j == fwd_len - 1)) begin
                        $display("FAIL [%0s]: tuser wrong at byte %0d", tname, j);
                        errs = errs + 1;
                    end
                end
            end
            if (errs == e0) $display("PASS [%0s]", tname);
        end
    endtask

    task automatic check_dropped;
        begin
            repeat (30) @(negedge clk);
            if (rx_count != exp_rx_base) begin
                $display("FAIL [%0s]: %0d bytes leaked out of a dropped packet",
                         tname, rx_count - exp_rx_base);
                errs = errs + 1;
            end
            if (errs == e0) $display("PASS [%0s]", tname);
        end
    endtask

    //-------------------------------------------------------------------------
    // Test sequence
    //-------------------------------------------------------------------------
    initial begin
        $dumpfile("sim/tb_ipv4_udp_rx.vcd");
        $dumpvars(0, tb_ipv4_udp_rx);

        rst_n    = 1'b0;
        s_tdata  = 8'h00;
        s_tvalid = 1'b0;
        s_tlast  = 1'b0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 good packet, 16B payload -> accept");
        build_udp_pkt(FEED_IP, FEED_PORT, 16, 0, 8'h10, 0, 0, PROTO_UDP, 8'h45);
        send_frame(0);
        check_accepted(16);

        begin_test("T2 4B payload + min-frame padding -> 4B out");
        build_udp_pkt(FEED_IP, FEED_PORT, 4, 14, 8'h20, 0, 0, PROTO_UDP, 8'h45);
        send_frame(0);
        check_accepted(4);

        begin_test("T3 wrong dst IP -> drop");
        build_udp_pkt(WRONG_IP, FEED_PORT, 16, 0, 8'h30, 0, 0, PROTO_UDP, 8'h45);
        send_frame(0);
        check_dropped;

        begin_test("T4 wrong UDP port -> drop");
        build_udp_pkt(FEED_IP, WRONG_PORT, 16, 0, 8'h40, 0, 0, PROTO_UDP, 8'h45);
        send_frame(0);
        check_dropped;

        begin_test("T5 protocol TCP -> drop");
        build_udp_pkt(FEED_IP, FEED_PORT, 16, 0, 8'h50, 0, 0, PROTO_TCP, 8'h45);
        send_frame(0);
        check_dropped;

        begin_test("T6 fragmented (MF set) -> drop");
        build_udp_pkt(FEED_IP, FEED_PORT, 16, 0, 8'h60, 0, 1, PROTO_UDP, 8'h45);
        send_frame(0);
        check_dropped;

        begin_test("T7 corrupted IP checksum -> drop");
        build_udp_pkt(FEED_IP, FEED_PORT, 16, 0, 8'h70, 1, 0, PROTO_UDP, 8'h45);
        send_frame(0);
        check_dropped;

        begin_test("T8 truncated datagram -> abort with tuser");
        build_udp_pkt(FEED_IP, FEED_PORT, 32, 0, 8'h80, 0, 0, PROTO_UDP, 8'h45);
        frame_len = 28 + 20;             // cut 12 payload bytes short
        send_frame(0);
        check_aborted(20);

        begin_test("T9 empty datagram (len=8) -> drop");
        build_udp_pkt(FEED_IP, FEED_PORT, 0, 18, 8'h90, 0, 0, PROTO_UDP, 8'h45);
        send_frame(0);
        check_dropped;

        begin_test("T10 runt inside IP header -> drop");
        build_udp_pkt(FEED_IP, FEED_PORT, 16, 0, 8'hA0, 0, 0, PROTO_UDP, 8'h45);
        frame_len = 10;
        send_frame(0);
        check_dropped;

        begin_test("T11 good packet, gapped + backpressure");
        build_udp_pkt(FEED_IP, FEED_PORT, 24, 0, 8'hB0, 0, 0, PROTO_UDP, 8'h45);
        send_frame(1);
        check_accepted(24);

        begin_test("T12 IHL=6 (IP options) -> drop");
        build_udp_pkt(FEED_IP, FEED_PORT, 16, 0, 8'hC0, 0, 0, PROTO_UDP, 8'h46);
        send_frame(0);
        check_dropped;

        // Counter audit: ok = T1,T2,T11 ; err = T8 ; drop = T3..T7,T9,T10,T12
        if (cnt_pkts_ok !== 32'd3) begin
            $display("FAIL [counters]: cnt_pkts_ok=%0d expected 3", cnt_pkts_ok);
            errs = errs + 1;
        end
        if (cnt_pkts_err !== 32'd1) begin
            $display("FAIL [counters]: cnt_pkts_err=%0d expected 1", cnt_pkts_err);
            errs = errs + 1;
        end
        if (cnt_pkts_drop !== 32'd8) begin
            $display("FAIL [counters]: cnt_pkts_drop=%0d expected 8", cnt_pkts_drop);
            errs = errs + 1;
        end

        if (errs == 0) $display("\n== ALL TESTS PASSED ==");
        else           $display("\n== %0d ERROR(S) ==", errs);
        $finish;
    end

    // Watchdog
    initial begin
        #500000;
        $display("FAIL: watchdog timeout");
        $finish;
    end

endmodule
