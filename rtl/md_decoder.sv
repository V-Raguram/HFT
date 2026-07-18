`timescale 1ns/1ps
//=============================================================================
// md_decoder — Block ③ of the BSE HFT tick-to-trade pipeline
//
// Decodes EOBI-style market-data datagrams (little-endian!) into normalized
// book commands. Verifies the packet header, tracks ApplSeqNum for gap
// detection, walks BodyLen/TemplateID message headers, skips unknown
// templates (forward compatibility), and expands OrderModify into
// REMOVE(prev) + ADD(new) via a one-deep pending slot that stalls the input
// until it drains. Bad packet endings (truncation, tuser abort, malformed
// structure) pulse gap_detected: the book may no longer match the market.
//
// See docs/blocks/03_md_decoder.md for message layouts and theory.
//=============================================================================

module md_decoder
    import hft_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,

    // ingress: UDP payload stream from ipv4_udp_rx
    input  logic [7:0]  s_tdata,
    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic        s_tlast,
    input  logic        s_tuser,          // abort, asserted with s_tlast

    // egress: normalized book commands to order_book
    output logic        cmd_valid,
    input  logic        cmd_ready,
    output logic [1:0]  cmd_op,
    output logic        cmd_side,
    output logic [31:0] cmd_secid,
    output logic [31:0] cmd_price,
    output logic [31:0] cmd_qty,

    // feed-health signalling
    output logic        gap_detected,     // 1-cycle pulse
    output logic [31:0] cnt_pkts_ok,
    output logic [31:0] cnt_pkts_bad,
    output logic [31:0] cnt_msgs_dec,
    output logic [31:0] cnt_msgs_skip,
    output logic [31:0] cnt_seq_gaps
);

    typedef enum logic [2:0] {
        ST_PH      = 3'd0,   // 16-byte packet header (seq number lives here)
        ST_MSG_HDR = 3'd1,   // BodyLen(2) + TemplateID(2) of next message
        ST_BODY    = 3'd2,   // known template: capture fields, emit command
        ST_SKIP    = 3'd3,   // unknown template: BodyLen-4 bytes to oblivion
        ST_SINK    = 3'd4    // packet poisoned: swallow to tlast
    } state_t;

    state_t      state;
    logic [5:0]  bcnt;         // byte offset within PH / message
    logic [15:0] skip_rem;

    // packet-header fields
    logic [31:0] appl_seq;
    logic [31:0] exp_seq;
    logic        seq_valid;    // first packet after reset accepts any seq

    // message-header fields
    logic [7:0]  blen_lo;
    logic [15:0] mblen;
    logic [7:0]  tid_lo;

    // dispatched message kind
    logic        is_modify;
    logic [1:0]  op_sel;       // for add/delete/trade layouts

    // captured body fields (assembled little-endian)
    logic [31:0] secid;
    logic [31:0] price;
    logic [31:0] qty;
    logic [31:0] prev_price;
    logic [31:0] prev_qty;
    logic        side_reg;
    logic        side_ok;

    // pending slot: second half of a modify (the ADD)
    logic        pend_valid;
    logic [1:0]  pend_op;
    logic        pend_side;
    logic [31:0] pend_secid;
    logic [31:0] pend_price;
    logic [31:0] pend_qty;

    // A byte is consumed only when the command path can absorb its
    // consequences: command register free (or draining) and no pending half.
    assign s_tready = (!cmd_valid || cmd_ready) && !pend_valid;

    logic beat;
    assign beat = s_tvalid && s_tready;

    // "tlast landed exactly on a legal packet boundary"
    logic clean_end_now;
    assign clean_end_now =
        ((state == ST_PH)   && (bcnt == 6'd15)) ||
        ((state == ST_BODY) && (bcnt == (mblen[5:0] - 6'd1))) ||
        ((state == ST_SKIP) && (skip_rem == 16'd1));

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state         <= ST_PH;
            bcnt          <= 6'd0;
            skip_rem      <= 16'd0;
            appl_seq      <= 32'd0;
            exp_seq       <= 32'd0;
            seq_valid     <= 1'b0;
            blen_lo       <= 8'd0;
            mblen         <= 16'd0;
            tid_lo        <= 8'd0;
            is_modify     <= 1'b0;
            op_sel        <= OP_ADD;
            secid         <= 32'd0;
            price         <= 32'd0;
            qty           <= 32'd0;
            prev_price    <= 32'd0;
            prev_qty      <= 32'd0;
            side_reg      <= SIDE_BUY;
            side_ok       <= 1'b0;
            cmd_valid     <= 1'b0;
            cmd_op        <= OP_ADD;
            cmd_side      <= SIDE_BUY;
            cmd_secid     <= 32'd0;
            cmd_price     <= 32'd0;
            cmd_qty       <= 32'd0;
            pend_valid    <= 1'b0;
            pend_op       <= OP_ADD;
            pend_side     <= SIDE_BUY;
            pend_secid    <= 32'd0;
            pend_price    <= 32'd0;
            pend_qty      <= 32'd0;
            gap_detected  <= 1'b0;
            cnt_pkts_ok   <= 32'd0;
            cnt_pkts_bad  <= 32'd0;
            cnt_msgs_dec  <= 32'd0;
            cnt_msgs_skip <= 32'd0;
            cnt_seq_gaps  <= 32'd0;
        end else begin
            gap_detected <= 1'b0;

            // ---- command output stage ----
            if (cmd_valid && cmd_ready) begin
                if (pend_valid) begin
                    cmd_op     <= pend_op;
                    cmd_side   <= pend_side;
                    cmd_secid  <= pend_secid;
                    cmd_price  <= pend_price;
                    cmd_qty    <= pend_qty;
                    pend_valid <= 1'b0;
                end else begin
                    cmd_valid <= 1'b0;
                end
            end

            // ---- parser FSM (all branches gated on beat) ----
            case (state)

                ST_PH: begin
                    if (beat) begin
                        case (bcnt)
                            6'd0: blen_lo <= s_tdata;
                            6'd1: if ({s_tdata, blen_lo} != BLEN_PACKET_HEADER)
                                      state <= ST_SINK;
                            6'd2: tid_lo <= s_tdata;
                            6'd3: if ({s_tdata, tid_lo} != TID_PACKET_HEADER)
                                      state <= ST_SINK;
                            default: ;
                        endcase
                        if (bcnt >= 6'd4 && bcnt <= 6'd7)
                            appl_seq <= {s_tdata, appl_seq[31:8]};
                        // bytes 8..15: TransactTime — ignored

                        if (bcnt == 6'd15) begin
                            if (seq_valid && (appl_seq != exp_seq)) begin
                                cnt_seq_gaps <= cnt_seq_gaps + 32'd1;
                                gap_detected <= 1'b1;
                            end
                            exp_seq   <= appl_seq + 32'd1;
                            seq_valid <= 1'b1;
                            state     <= ST_MSG_HDR;
                            bcnt      <= 6'd0;
                        end else begin
                            bcnt <= bcnt + 6'd1;
                        end
                    end
                end

                ST_MSG_HDR: begin
                    if (beat) begin
                        case (bcnt)
                            6'd0: begin blen_lo <= s_tdata; bcnt <= 6'd1; end
                            6'd1: begin mblen <= {s_tdata, blen_lo}; bcnt <= 6'd2; end
                            6'd2: begin tid_lo <= s_tdata; bcnt <= 6'd3; end
                            default: begin   // bcnt == 3: dispatch
                                bcnt <= 6'd4;
                                if (mblen < 16'd8) begin
                                    state <= ST_SINK;   // structurally impossible
                                end else if ({s_tdata, tid_lo} == TID_ORDER_ADD
                                             && mblen == BLEN_ORDER_ADD) begin
                                    state <= ST_BODY; is_modify <= 1'b0; op_sel <= OP_ADD;
                                end else if ({s_tdata, tid_lo} == TID_ORDER_DELETE
                                             && mblen == BLEN_ORDER_DELETE) begin
                                    state <= ST_BODY; is_modify <= 1'b0; op_sel <= OP_REMOVE;
                                end else if ({s_tdata, tid_lo} == TID_EXEC_SUMMARY
                                             && mblen == BLEN_EXEC_SUMMARY) begin
                                    state <= ST_BODY; is_modify <= 1'b0; op_sel <= OP_TRADE;
                                end else if ({s_tdata, tid_lo} == TID_ORDER_MODIFY
                                             && mblen == BLEN_ORDER_MODIFY) begin
                                    state <= ST_BODY; is_modify <= 1'b1;
                                end else begin
                                    // unknown template (or unexpected length):
                                    // forward compatibility — skip its body
                                    state    <= ST_SKIP;
                                    skip_rem <= mblen - 16'd4;
                                end
                            end
                        endcase
                    end
                end

                ST_BODY: begin
                    if (beat) begin
                        // little-endian field assembly (see doc §2.2)
                        if (bcnt >= 6'd4 && bcnt <= 6'd7)
                            secid <= {s_tdata, secid[31:8]};
                        if (is_modify) begin
                            if (bcnt >= 6'd8  && bcnt <= 6'd11)
                                prev_price <= {s_tdata, prev_price[31:8]};
                            if (bcnt >= 6'd12 && bcnt <= 6'd15)
                                prev_qty <= {s_tdata, prev_qty[31:8]};
                            if (bcnt >= 6'd16 && bcnt <= 6'd19)
                                price <= {s_tdata, price[31:8]};
                            if (bcnt >= 6'd20 && bcnt <= 6'd23)
                                qty <= {s_tdata, qty[31:8]};
                            if (bcnt == 6'd24) begin
                                side_reg <= (s_tdata == EOBI_SIDE_SELL) ? SIDE_SELL : SIDE_BUY;
                                side_ok  <= (s_tdata == EOBI_SIDE_BUY)
                                         || (s_tdata == EOBI_SIDE_SELL);
                            end
                        end else begin
                            if (bcnt >= 6'd8  && bcnt <= 6'd11)
                                price <= {s_tdata, price[31:8]};
                            if (bcnt >= 6'd12 && bcnt <= 6'd15)
                                qty <= {s_tdata, qty[31:8]};
                            if (bcnt == 6'd16) begin
                                side_reg <= (s_tdata == EOBI_SIDE_SELL) ? SIDE_SELL : SIDE_BUY;
                                side_ok  <= (s_tdata == EOBI_SIDE_BUY)
                                         || (s_tdata == EOBI_SIDE_SELL);
                            end
                        end

                        if (bcnt == (mblen[5:0] - 6'd1)) begin
                            // message complete: emit (s_tready already
                            // guaranteed the command slot is available)
                            if (side_ok) begin
                                cnt_msgs_dec <= cnt_msgs_dec + 32'd1;
                                cmd_valid    <= 1'b1;
                                cmd_secid    <= secid;
                                cmd_side     <= side_reg;
                                if (is_modify) begin
                                    cmd_op     <= OP_REMOVE;
                                    cmd_price  <= prev_price;
                                    cmd_qty    <= prev_qty;
                                    pend_valid <= 1'b1;
                                    pend_op    <= OP_ADD;
                                    pend_side  <= side_reg;
                                    pend_secid <= secid;
                                    pend_price <= price;
                                    pend_qty   <= qty;
                                end else begin
                                    cmd_op    <= op_sel;
                                    cmd_price <= price;
                                    cmd_qty   <= qty;
                                end
                            end else begin
                                cnt_msgs_skip <= cnt_msgs_skip + 32'd1;
                            end
                            state <= ST_MSG_HDR;
                            bcnt  <= 6'd0;
                        end else begin
                            bcnt <= bcnt + 6'd1;
                        end
                    end
                end

                ST_SKIP: begin
                    if (beat) begin
                        if (skip_rem == 16'd1) begin
                            cnt_msgs_skip <= cnt_msgs_skip + 32'd1;
                            state <= ST_MSG_HDR;
                            bcnt  <= 6'd0;
                        end else begin
                            skip_rem <= skip_rem - 16'd1;
                        end
                    end
                end

                ST_SINK: ;     // poisoned packet: bytes vanish until tlast

                default: state <= ST_PH;
            endcase

            // ---- single re-arm point: packet's final byte consumed ----
            if (beat && s_tlast) begin
                state <= ST_PH;
                bcnt  <= 6'd0;
                if (s_tuser || !clean_end_now) begin
                    cnt_pkts_bad <= cnt_pkts_bad + 32'd1;
                    gap_detected <= 1'b1;    // book integrity no longer certain
                end else begin
                    cnt_pkts_ok <= cnt_pkts_ok + 32'd1;
                end
            end
        end
    end

endmodule
