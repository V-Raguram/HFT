`timescale 1ns/1ps
//=============================================================================
// tb_eth_mac_rx — self-checking testbench for Block ① (eth_mac_rx)
//
// Timing scheme (used by all TBs in this project):
//   * TB drives DUT inputs on the FALLING edge (blocking assigns)
//   * DUT samples on the RISING edge
//   * TB monitors sample DUT outputs on the RISING edge
// This half-cycle offset makes the handshake race-free and easy to read
// in GTKWave. Random tvalid gaps + random m_tready backpressure run all
// the time to stress rule 2 of the stream handshake.
//
// Test list: see docs/blocks/01_eth_mac_rx.md §4.
//=============================================================================

module tb_eth_mac_rx;

    localparam logic [47:0] LOCAL_MAC = 48'h02_00_00_AB_CD_01;
    localparam logic [47:0] OTHER_MAC = 48'h02_00_00_99_99_99;
    localparam logic [47:0] BCAST_MAC = 48'hFF_FF_FF_FF_FF_FF;
    localparam logic [47:0] MCAST_MAC = 48'h01_00_5E_01_02_03;
    localparam logic [47:0] SRC_MAC   = 48'h02_11_22_33_44_55;
    localparam logic [15:0] ETH_IPV4  = 16'h0800;
    localparam logic [15:0] ETH_ARP   = 16'h0806;

    // 100 MHz clock
    logic clk = 1'b0;
    always #5 clk = ~clk;

    // DUT hookup
    logic        rst_n;
    logic        promisc_en;
    logic [7:0]  s_tdata;
    logic        s_tvalid;
    logic        s_tlast;
    wire         s_tready;
    wire  [7:0]  m_tdata;
    wire         m_tvalid;
    wire         m_tlast;
    logic        m_tready;
    wire  [31:0] cnt_frames_ok;
    wire  [31:0] cnt_frames_drop;

    eth_mac_rx #(.LOCAL_MAC(LOCAL_MAC)) dut (
        .clk             (clk),
        .rst_n           (rst_n),
        .promisc_en      (promisc_en),
        .s_tdata         (s_tdata),
        .s_tvalid        (s_tvalid),
        .s_tready        (s_tready),
        .s_tlast         (s_tlast),
        .m_tdata         (m_tdata),
        .m_tvalid        (m_tvalid),
        .m_tready        (m_tready),
        .m_tlast         (m_tlast),
        .cnt_frames_ok   (cnt_frames_ok),
        .cnt_frames_drop (cnt_frames_drop)
    );

    // Random downstream backpressure, ~75% ready
    always @(posedge clk) begin
        if (!rst_n) m_tready <= 1'b1;
        else        m_tready <= (($urandom % 4) != 0);
    end

    //-------------------------------------------------------------------------
    // Output monitor: log every accepted egress byte
    //-------------------------------------------------------------------------
    logic [7:0] rx_bytes [0:4095];
    logic       rx_lasts [0:4095];
    integer     rx_count = 0;

    always @(posedge clk) begin
        if (rst_n && m_tvalid && m_tready) begin
            rx_bytes[rx_count] = m_tdata;
            rx_lasts[rx_count] = m_tlast;
            rx_count = rx_count + 1;
        end
    end

    //-------------------------------------------------------------------------
    // Frame builder + wire driver
    //-------------------------------------------------------------------------
    logic [7:0] frame_buf [0:2047];
    integer     frame_len;

    task automatic build_frame(input logic [47:0] dst,
                               input logic [47:0] src,
                               input logic [15:0] ethertype,
                               input integer      payload_len,
                               input logic [7:0]  seed);
        integer i;
        begin
            for (i = 0; i < 6; i = i + 1) frame_buf[i]   = dst[8*(5-i) +: 8];
            for (i = 0; i < 6; i = i + 1) frame_buf[6+i] = src[8*(5-i) +: 8];
            frame_buf[12] = ethertype[15:8];
            frame_buf[13] = ethertype[7:0];
            for (i = 0; i < payload_len; i = i + 1)
                frame_buf[14+i] = seed + i[7:0];
            frame_len = 14 + payload_len;
        end
    endtask

    // Drives frame_buf onto the ingress stream. gaps=1 inserts random
    // tvalid bubbles (never mid-byte: a stalled byte is held, per the rules).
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
                    // s_tready is stable until the coming posedge, so if it
                    // is high now this byte transfers at that edge.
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

    task automatic check_accepted(input integer payload_len);
        integer j;
        begin
            repeat (30) @(negedge clk);   // flush
            if (rx_count != exp_rx_base + payload_len) begin
                $display("FAIL [%0s]: expected %0d payload bytes, got %0d",
                         tname, payload_len, rx_count - exp_rx_base);
                errs = errs + 1;
            end else begin
                for (j = 0; j < payload_len; j = j + 1) begin
                    if (rx_bytes[exp_rx_base + j] !== frame_buf[14 + j]) begin
                        $display("FAIL [%0s]: byte %0d expected %02x got %02x",
                                 tname, j, frame_buf[14+j], rx_bytes[exp_rx_base+j]);
                        errs = errs + 1;
                    end
                    if (rx_lasts[exp_rx_base + j] !== (j == payload_len - 1)) begin
                        $display("FAIL [%0s]: tlast wrong at byte %0d", tname, j);
                        errs = errs + 1;
                    end
                end
            end
            if (errs == e0) $display("PASS [%0s]", tname);
        end
    endtask

    task automatic check_dropped;
        begin
            repeat (30) @(negedge clk);   // flush
            if (rx_count != exp_rx_base) begin
                $display("FAIL [%0s]: %0d bytes leaked out of a dropped frame",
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
        $dumpfile("sim/tb_eth_mac_rx.vcd");
        $dumpvars(0, tb_eth_mac_rx);

        rst_n      = 1'b0;
        promisc_en = 1'b0;
        s_tdata    = 8'h00;
        s_tvalid   = 1'b0;
        s_tlast    = 1'b0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        begin_test("T1 IPv4 unicast to us -> accept");
        build_frame(LOCAL_MAC, SRC_MAC, ETH_IPV4, 16, 8'h10);
        send_frame(0);
        check_accepted(16);

        begin_test("T2 ARP to us -> drop");
        build_frame(LOCAL_MAC, SRC_MAC, ETH_ARP, 12, 8'h20);
        send_frame(0);
        check_dropped;

        begin_test("T3 IPv4 multicast, gapped -> accept");
        build_frame(MCAST_MAC, SRC_MAC, ETH_IPV4, 32, 8'h30);
        send_frame(1);
        check_accepted(32);

        begin_test("T4 IPv4 to foreign MAC -> drop");
        build_frame(OTHER_MAC, SRC_MAC, ETH_IPV4, 20, 8'h40);
        send_frame(0);
        check_dropped;

        begin_test("T5 runt frame (7 bytes) -> drop");
        build_frame(LOCAL_MAC, SRC_MAC, ETH_IPV4, 0, 8'h00);
        frame_len = 7;
        send_frame(0);
        check_dropped;

        begin_test("T6 IPv4 broadcast -> accept");
        build_frame(BCAST_MAC, SRC_MAC, ETH_IPV4, 8, 8'h60);
        send_frame(1);
        check_accepted(8);

        begin_test("T7 promiscuous, foreign MAC -> accept");
        promisc_en = 1'b1;
        build_frame(OTHER_MAC, SRC_MAC, ETH_IPV4, 10, 8'h70);
        send_frame(0);
        check_accepted(10);
        promisc_en = 1'b0;

        begin_test("T8 header-only frame -> drop");
        build_frame(LOCAL_MAC, SRC_MAC, ETH_IPV4, 0, 8'h00);
        send_frame(0);
        check_dropped;

        // Final counter audit: T1,T3,T6,T7 ok; T2,T4,T5,T8 dropped
        if (cnt_frames_ok !== 32'd4) begin
            $display("FAIL [counters]: cnt_frames_ok=%0d expected 4", cnt_frames_ok);
            errs = errs + 1;
        end
        if (cnt_frames_drop !== 32'd4) begin
            $display("FAIL [counters]: cnt_frames_drop=%0d expected 4", cnt_frames_drop);
            errs = errs + 1;
        end

        if (errs == 0) $display("\n== ALL TESTS PASSED ==");
        else           $display("\n== %0d ERROR(S) ==", errs);
        $finish;
    end

    // Watchdog: no test should take anywhere near this long
    initial begin
        #200000;
        $display("FAIL: watchdog timeout");
        $finish;
    end

endmodule
