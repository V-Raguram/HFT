`timescale 1ns/1ps
//=============================================================================
// eth_mac_rx — Block ① of the BSE HFT tick-to-trade pipeline
//
// Parses Ethernet II frames arriving as a byte stream, filters on destination
// MAC (local / broadcast / IPv4-multicast / promiscuous) and EtherType (IPv4
// only), strips the 14-byte header and forwards the payload CUT-THROUGH:
// each accepted payload byte leaves the same cycle it arrives.
//
// Stream convention (both sides): byte transfers on posedge clk when
// tvalid && tready. tlast marks the final byte of a frame.
// See docs/blocks/01_eth_mac_rx.md for the full spec and theory.
//=============================================================================

module eth_mac_rx #(
    // 02:xx:... = "locally administered" unicast MAC (made-up but legal)
    parameter logic [47:0] LOCAL_MAC = 48'h02_00_00_AB_CD_01
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        promisc_en,       // accept any destination MAC

    // ingress: raw frame bytes from the PHY/MAC boundary (preamble/FCS absent)
    input  logic [7:0]  s_tdata,
    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic        s_tlast,

    // egress: payload-only bytes, header stripped (to ipv4_udp_rx)
    output logic [7:0]  m_tdata,
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic        m_tlast,

    // status counters
    output logic [31:0] cnt_frames_ok,
    output logic [31:0] cnt_frames_drop
);

    localparam logic [15:0] ETHERTYPE_IPV4 = 16'h0800;

    typedef enum logic [2:0] {
        ST_DST     = 3'd0,   // bytes  0..5  : destination MAC (filter runs here)
        ST_SRC     = 3'd1,   // bytes  6..11 : source MAC (skipped)
        ST_TYPE    = 3'd2,   // bytes 12..13 : EtherType, then accept/drop decision
        ST_PAYLOAD = 3'd3,   // forward bytes until tlast
        ST_DROP    = 3'd4    // consume bytes until tlast
    } state_t;

    state_t     state;
    logic [2:0] byte_cnt;        // position within the current header field

    // Running-comparison flags: start each frame at 1, cleared on first
    // mismatching byte. Avoids storing the whole 48-bit address.
    logic       match_local;
    logic       match_bcast;
    logic       match_mcast;

    logic [7:0] ethertype_hi;    // first EtherType byte, held one cycle

    // Expected byte of each MAC pattern at the current position (MSB first
    // on the wire). 01:00:5E:xx:xx:xx is the IPv4 multicast MAC prefix.
    logic [7:0] local_mac_byte;
    logic [7:0] mcast_byte;

    always_comb begin
        case (byte_cnt)
            3'd0:    local_mac_byte = LOCAL_MAC[47:40];
            3'd1:    local_mac_byte = LOCAL_MAC[39:32];
            3'd2:    local_mac_byte = LOCAL_MAC[31:24];
            3'd3:    local_mac_byte = LOCAL_MAC[23:16];
            3'd4:    local_mac_byte = LOCAL_MAC[15:8];
            default: local_mac_byte = LOCAL_MAC[7:0];
        endcase
        case (byte_cnt)
            3'd0:    mcast_byte = 8'h01;
            3'd1:    mcast_byte = 8'h00;
            3'd2:    mcast_byte = 8'h5E;
            default: mcast_byte = 8'h00;   // bytes 3..5 are don't-care
        endcase
    end

    //-------------------------------------------------------------------------
    // Cut-through datapath: pure pass-through, gated by state.
    // Header/drop phases never stall the wire; payload propagates downstream
    // backpressure upstream (a FIFO will absorb this from block ② onward).
    //-------------------------------------------------------------------------
    always_comb begin
        m_tdata  = s_tdata;
        m_tlast  = s_tlast;
        m_tvalid = (state == ST_PAYLOAD) && s_tvalid;
        s_tready = (state == ST_PAYLOAD) ? m_tready : 1'b1;
    end

    //-------------------------------------------------------------------------
    // Header-walking FSM
    //-------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= ST_DST;
            byte_cnt        <= 3'd0;
            match_local     <= 1'b1;
            match_bcast     <= 1'b1;
            match_mcast     <= 1'b1;
            ethertype_hi    <= 8'h00;
            cnt_frames_ok   <= 32'd0;
            cnt_frames_drop <= 32'd0;
        end else begin
            case (state)

                ST_DST: begin
                    if (s_tvalid) begin
                        if (s_tdata != local_mac_byte)
                            match_local <= 1'b0;
                        if (s_tdata != 8'hFF)
                            match_bcast <= 1'b0;
                        if ((byte_cnt < 3'd3) && (s_tdata != mcast_byte))
                            match_mcast <= 1'b0;

                        if (s_tlast) begin                      // runt frame
                            cnt_frames_drop <= cnt_frames_drop + 32'd1;
                            state       <= ST_DST;
                            byte_cnt    <= 3'd0;
                            match_local <= 1'b1;
                            match_bcast <= 1'b1;
                            match_mcast <= 1'b1;
                        end else if (byte_cnt == 3'd5) begin
                            state    <= ST_SRC;
                            byte_cnt <= 3'd0;
                        end else begin
                            byte_cnt <= byte_cnt + 3'd1;
                        end
                    end
                end

                ST_SRC: begin
                    if (s_tvalid) begin
                        if (s_tlast) begin                      // runt frame
                            cnt_frames_drop <= cnt_frames_drop + 32'd1;
                            state       <= ST_DST;
                            byte_cnt    <= 3'd0;
                            match_local <= 1'b1;
                            match_bcast <= 1'b1;
                            match_mcast <= 1'b1;
                        end else if (byte_cnt == 3'd5) begin
                            state    <= ST_TYPE;
                            byte_cnt <= 3'd0;
                        end else begin
                            byte_cnt <= byte_cnt + 3'd1;
                        end
                    end
                end

                ST_TYPE: begin
                    if (s_tvalid) begin
                        if (byte_cnt == 3'd0) begin
                            ethertype_hi <= s_tdata;
                            if (s_tlast) begin                  // runt frame
                                cnt_frames_drop <= cnt_frames_drop + 32'd1;
                                state       <= ST_DST;
                                byte_cnt    <= 3'd0;
                                match_local <= 1'b1;
                                match_bcast <= 1'b1;
                                match_mcast <= 1'b1;
                            end else begin
                                byte_cnt <= 3'd1;
                            end
                        end else begin
                            // Full EtherType known this cycle: accept/drop.
                            byte_cnt <= 3'd0;
                            if (s_tlast) begin                  // header-only frame
                                cnt_frames_drop <= cnt_frames_drop + 32'd1;
                                state       <= ST_DST;
                                match_local <= 1'b1;
                                match_bcast <= 1'b1;
                                match_mcast <= 1'b1;
                            end else if (({ethertype_hi, s_tdata} == ETHERTYPE_IPV4)
                                      && (promisc_en || match_local
                                          || match_bcast || match_mcast)) begin
                                state <= ST_PAYLOAD;
                            end else begin
                                state <= ST_DROP;
                            end
                        end
                    end
                end

                ST_PAYLOAD: begin
                    if (s_tvalid && m_tready && s_tlast) begin
                        cnt_frames_ok <= cnt_frames_ok + 32'd1;
                        state       <= ST_DST;
                        byte_cnt    <= 3'd0;
                        match_local <= 1'b1;
                        match_bcast <= 1'b1;
                        match_mcast <= 1'b1;
                    end
                end

                ST_DROP: begin
                    if (s_tvalid && s_tlast) begin
                        cnt_frames_drop <= cnt_frames_drop + 32'd1;
                        state       <= ST_DST;
                        byte_cnt    <= 3'd0;
                        match_local <= 1'b1;
                        match_bcast <= 1'b1;
                        match_mcast <= 1'b1;
                    end
                end

                default: state <= ST_DST;
            endcase
        end
    end

endmodule
