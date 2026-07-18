`timescale 1ns/1ps
//=============================================================================
// ipv4_udp_rx — Block ② of the BSE HFT tick-to-trade pipeline
//
// Parses the IPv4 packet stream delivered by eth_mac_rx: validates the IP
// header (version/IHL, no fragmentation, protocol=UDP, checksum), filters on
// destination IP (multicast group) + UDP destination port, then forwards the
// UDP payload cut-through. m_tlast is REGENERATED from the UDP length field
// (Ethernet min-frame padding makes s_tlast unreliable); a truncated datagram
// is terminated with m_tlast + m_tuser (abort) so downstream can roll back.
//
// See docs/blocks/02_ipv4_udp_rx.md for the theory and full spec.
//=============================================================================

module ipv4_udp_rx (
    input  logic        clk,
    input  logic        rst_n,

    // feed configuration — hold stable between packets
    input  logic [31:0] cfg_ip_daddr,     // subscribed multicast group
    input  logic [15:0] cfg_udp_dport,    // market-data feed port

    // ingress: IPv4 packet bytes (Ethernet payload) from eth_mac_rx
    input  logic [7:0]  s_tdata,
    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic        s_tlast,

    // egress: UDP payload bytes (market data) to md_decoder
    output logic [7:0]  m_tdata,
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic        m_tlast,
    output logic        m_tuser,           // abort: with m_tlast on truncation

    // status counters
    output logic [31:0] cnt_pkts_ok,
    output logic [31:0] cnt_pkts_drop,
    output logic [31:0] cnt_pkts_err
);

    localparam logic [7:0] IP_VER4_IHL5 = 8'h45;
    localparam logic [7:0] IPPROTO_UDP  = 8'd17;

    typedef enum logic [2:0] {
        ST_IP      = 3'd0,   // bytes 0..19 : IPv4 header (validate + filter)
        ST_UDP     = 3'd1,   // bytes 0..7  : UDP header (port filter, length)
        ST_PAYLOAD = 3'd2,   // forward exactly udp_length-8 bytes
        ST_PAD     = 3'd3,   // swallow Ethernet min-frame padding
        ST_DISCARD = 3'd4    // swallow a rejected packet to its end
    } state_t;

    state_t      state;
    logic [4:0]  cnt;            // byte position within current header
    logic [19:0] csum_acc;       // running one's-complement sum (10 words max)
    logic        vihl_ok;
    logic        frag_ok;
    logic        proto_ok;
    logic        ip_dst_match;   // running compare vs cfg_ip_daddr
    logic        port_match;     // running compare vs cfg_udp_dport
    logic        len_ok;         // UDP length sane (>= 9: at least 1 payload byte)
    logic [7:0]  udp_len_hi;
    logic [15:0] pay_rem;        // payload bytes still to forward

    // Incremental checksum: even offsets are the high byte of a 16-bit word.
    logic [19:0] csum_next;
    logic [16:0] csum_fold1;
    logic [16:0] csum_fold2;
    logic        csum_ok_now;
    assign csum_next   = csum_acc
                       + (cnt[0] ? {12'd0, s_tdata} : {4'd0, s_tdata, 8'h00});
    assign csum_fold1  = {1'b0, csum_next[15:0]} + {13'd0, csum_next[19:16]};
    assign csum_fold2  = {1'b0, csum_fold1[15:0]} + {16'd0, csum_fold1[16]};
    assign csum_ok_now = (csum_fold2[15:0] == 16'hFFFF);

    // Destination-IP byte expected at the current position (MSB first).
    // (continuous assign rather than always_comb: Icarus 12 grumbles about
    // constant part-selects inside always_* blocks)
    logic [7:0] dip_byte;
    assign dip_byte = (cnt == 5'd16) ? cfg_ip_daddr[31:24]
                    : (cnt == 5'd17) ? cfg_ip_daddr[23:16]
                    : (cnt == 5'd18) ? cfg_ip_daddr[15:8]
                    :                  cfg_ip_daddr[7:0];

    //-------------------------------------------------------------------------
    // Cut-through datapath. m_tlast comes from the payload countdown, not
    // from s_tlast — except on truncation, where both m_tlast and m_tuser
    // fire so downstream sees a terminated-but-poisoned packet.
    //-------------------------------------------------------------------------
    always_comb begin
        m_tdata  = s_tdata;
        m_tvalid = (state == ST_PAYLOAD) && s_tvalid;
        m_tlast  = (state == ST_PAYLOAD) && ((pay_rem == 16'd1) || s_tlast);
        m_tuser  = (state == ST_PAYLOAD) && s_tlast && (pay_rem != 16'd1);
        s_tready = (state == ST_PAYLOAD) ? m_tready : 1'b1;
    end

    //-------------------------------------------------------------------------
    // Header-walking FSM
    //-------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state         <= ST_IP;
            cnt           <= 5'd0;
            csum_acc      <= 20'd0;
            vihl_ok       <= 1'b1;
            frag_ok       <= 1'b1;
            proto_ok      <= 1'b1;
            ip_dst_match  <= 1'b1;
            port_match    <= 1'b1;
            len_ok        <= 1'b1;
            udp_len_hi    <= 8'd0;
            pay_rem       <= 16'd0;
            cnt_pkts_ok   <= 32'd0;
            cnt_pkts_drop <= 32'd0;
            cnt_pkts_err  <= 32'd0;
        end else begin
            case (state)

                ST_IP: begin
                    if (s_tvalid) begin
                        if (s_tlast) begin
                            // runt: frame died inside the IP header
                            cnt_pkts_drop <= cnt_pkts_drop + 32'd1;
                        end else begin
                            csum_acc <= csum_next;
                            case (cnt)
                                5'd0: vihl_ok <= (s_tdata == IP_VER4_IHL5);
                                // byte 6: |Rsv|DF|MF|fragoff[12:8]| — MF and
                                // any offset bit forbidden, DF is fine
                                5'd6: if ((s_tdata & 8'h3F) != 8'h00)
                                          frag_ok <= 1'b0;
                                5'd7: if (s_tdata != 8'h00)
                                          frag_ok <= 1'b0;
                                5'd9: proto_ok <= (s_tdata == IPPROTO_UDP);
                                5'd16, 5'd17, 5'd18:
                                      if (s_tdata != dip_byte)
                                          ip_dst_match <= 1'b0;
                                default: ;
                            endcase
                            if (cnt == 5'd19) begin
                                // last header byte: checksum + final IP byte
                                // are checked combinationally this cycle
                                cnt <= 5'd0;
                                if (vihl_ok && frag_ok && proto_ok
                                    && csum_ok_now
                                    && ip_dst_match && (s_tdata == dip_byte))
                                    state <= ST_UDP;
                                else
                                    state <= ST_DISCARD;
                            end else begin
                                cnt <= cnt + 5'd1;
                            end
                        end
                    end
                end

                ST_UDP: begin
                    if (s_tvalid) begin
                        if (s_tlast) begin
                            // truncated: frame died inside the UDP header
                            cnt_pkts_drop <= cnt_pkts_drop + 32'd1;
                        end else begin
                            case (cnt)
                                5'd2: if (s_tdata != cfg_udp_dport[15:8])
                                          port_match <= 1'b0;
                                5'd3: if (s_tdata != cfg_udp_dport[7:0])
                                          port_match <= 1'b0;
                                5'd4: udp_len_hi <= s_tdata;
                                5'd5: begin
                                    pay_rem <= {udp_len_hi, s_tdata} - 16'd8;
                                    len_ok  <= ({udp_len_hi, s_tdata} >= 16'd9);
                                end
                                default: ;
                            endcase
                            if (cnt == 5'd7) begin
                                cnt   <= 5'd0;
                                state <= (port_match && len_ok) ? ST_PAYLOAD
                                                                : ST_DISCARD;
                            end else begin
                                cnt <= cnt + 5'd1;
                            end
                        end
                    end
                end

                ST_PAYLOAD: begin
                    if (s_tvalid && m_tready) begin
                        if (s_tlast) begin
                            if (pay_rem == 16'd1)
                                cnt_pkts_ok  <= cnt_pkts_ok + 32'd1;  // exact fit
                            else
                                cnt_pkts_err <= cnt_pkts_err + 32'd1; // truncated
                        end else if (pay_rem == 16'd1) begin
                            cnt_pkts_ok <= cnt_pkts_ok + 32'd1;
                            state <= ST_PAD;      // rest of frame is padding
                        end else begin
                            pay_rem <= pay_rem - 16'd1;
                        end
                    end
                end

                ST_PAD: ;      // padding bytes vanish; re-arm below ends it

                ST_DISCARD: begin
                    if (s_tvalid && s_tlast)
                        cnt_pkts_drop <= cnt_pkts_drop + 32'd1;
                end

                default: state <= ST_IP;
            endcase

            // Single re-arm point: the frame's final byte is consumed this
            // cycle. Last assignment wins in an always_ff, so this overrides
            // any state/cnt written above — counters are untouched.
            if (s_tvalid && s_tready && s_tlast) begin
                state        <= ST_IP;
                cnt          <= 5'd0;
                csum_acc     <= 20'd0;
                vihl_ok      <= 1'b1;
                frag_ok      <= 1'b1;
                proto_ok     <= 1'b1;
                ip_dst_match <= 1'b1;
                port_match   <= 1'b1;
                len_ok       <= 1'b1;
                pay_rem      <= 16'd0;
            end
        end
    end

endmodule
