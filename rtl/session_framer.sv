`timescale 1ns/1ps
//=============================================================================
// session_framer — Block ⑨ of the BSE HFT tick-to-trade pipeline
//
// ETI-style session layer: logon (TID 10000), per-frame MsgSeqNum, and
// auto-heartbeats (TID 10011) after cfg_hb_interval idle cycles (0 =
// disabled; any frame resets the timer). Every message from eti_encoder is
// wrapped in an 8-byte session header [FrameLen u16 | SessionID u16 |
// MsgSeqNum u32], little-endian.
//
// FrameLen is learned by PEEKING the first 4 payload bytes — the ETI
// BodyLen field — so framing is cut-through with only 4 bytes of buffering
// (see docs/blocks/09_session_framer.md §2.1). At frame boundaries a
// waiting order outranks a due heartbeat. While the session is down,
// s_tready stays low: upstream holds, nothing is dropped here.
//=============================================================================

module session_framer
    import hft_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,

    // session control (pulses; applied at frame boundaries)
    input  logic        connect,
    input  logic        disconnect,
    input  logic [15:0] cfg_session_id,
    input  logic [31:0] cfg_hb_interval,   // idle cycles before heartbeat; 0 = off

    // message bytes from eti_encoder
    input  logic [7:0]  s_tdata,
    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic        s_tlast,

    // framed bytes to the wire (what a TCP offload core would carry)
    output logic [7:0]  m_tdata,
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic        m_tlast,

    // status
    output logic        session_active,
    output logic [31:0] next_seq,
    output logic [31:0] cnt_frames,
    output logic [31:0] cnt_orders,
    output logic [31:0] cnt_heartbeats,
    output logic [31:0] cnt_errs
);

    typedef enum logic [2:0] {
        TX_IDLE    = 3'd0,
        TX_PEEK    = 3'd1,   // capture payload bytes 0-3 (= ETI BodyLen)
        TX_HDR     = 3'd2,   // emit the 8-byte session header
        TX_REPLAY  = 3'd3,   // re-emit the 4 peeked bytes
        TX_PAYLOAD = 3'd4,   // cut-through the rest of the message
        TX_INT     = 3'd5    // emit an internal body (logon / heartbeat)
    } state_t;

    typedef enum logic [1:0] {
        F_ORDER = 2'd0,
        F_LOGON = 2'd1,
        F_HB    = 2'd2
    } ftype_t;

    state_t      state;
    ftype_t      ftype;
    logic [5:0]  tx_cnt;
    logic        active;
    logic        conn_pend;
    logic        disc_pend;
    logic [31:0] seq_num;       // next MsgSeqNum to assign
    logic [31:0] hb_cnt;
    logic [63:0] hdr_flat;      // {seq, session_id, framelen} — LE by layout
    logic [127:0] int_flat;     // internal frame body (logon 16B / hb 8B)
    logic [4:0]  int_len;
    logic [31:0] peek_word;     // payload bytes 0-3, i.e. the ETI BodyLen

    assign session_active = active;
    assign next_seq       = seq_num;

    logic hb_due;
    assign hb_due = active && (cfg_hb_interval != 32'd0)
                    && (hb_cnt >= cfg_hb_interval);

    // ---- stream plumbing ----
    always_comb begin
        case (state)
            TX_HDR:     begin m_tvalid = 1'b1;     m_tdata = hdr_flat[8*tx_cnt +: 8];  end
            TX_REPLAY:  begin m_tvalid = 1'b1;     m_tdata = peek_word[8*tx_cnt +: 8]; end
            TX_INT:     begin m_tvalid = 1'b1;     m_tdata = int_flat[8*tx_cnt +: 8];  end
            TX_PAYLOAD: begin m_tvalid = s_tvalid; m_tdata = s_tdata;                  end
            default:    begin m_tvalid = 1'b0;     m_tdata = 8'h00;                    end
        endcase
        m_tlast  = ((state == TX_INT) && (tx_cnt == {1'b0, int_len} - 6'd1))
                 || ((state == TX_PAYLOAD) && s_tlast);
        s_tready = (state == TX_PEEK)
                 || ((state == TX_PAYLOAD) && m_tready);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= TX_IDLE;
            ftype          <= F_ORDER;
            tx_cnt         <= 6'd0;
            active         <= 1'b0;
            conn_pend      <= 1'b0;
            disc_pend      <= 1'b0;
            seq_num        <= 32'd1;
            hb_cnt         <= 32'd0;
            hdr_flat       <= 64'd0;
            int_flat       <= 128'd0;
            int_len        <= 5'd0;
            peek_word      <= 32'd0;
            cnt_frames     <= 32'd0;
            cnt_orders     <= 32'd0;
            cnt_heartbeats <= 32'd0;
            cnt_errs       <= 32'd0;
        end else begin
            if (connect)    conn_pend <= 1'b1;
            if (disconnect) disc_pend <= 1'b1;
            if (active && (hb_cnt < 32'hFFFF_FFFF))
                hb_cnt <= hb_cnt + 32'd1;

            case (state)

                TX_IDLE: begin
                    if (conn_pend) begin
                        conn_pend <= 1'b0;
                        if (!active) begin
                            // new session: logon carries MsgSeqNum 1
                            active   <= 1'b1;
                            seq_num  <= 32'd1;
                            ftype    <= F_LOGON;
                            hdr_flat <= {32'd1, cfg_session_id, 16'd24};
                            int_flat <= {32'd0, 16'd0, cfg_session_id,
                                         16'h0000, TID_SESSION_LOGON, 32'd16};
                            int_len  <= 5'd16;
                            tx_cnt   <= 6'd0;
                            state    <= TX_HDR;
                        end
                    end else if (disc_pend) begin
                        disc_pend <= 1'b0;
                        active    <= 1'b0;
                    end else if (active && s_tvalid) begin
                        ftype  <= F_ORDER;
                        tx_cnt <= 6'd0;
                        state  <= TX_PEEK;
                    end else if (hb_due) begin
                        ftype    <= F_HB;
                        hdr_flat <= {seq_num, cfg_session_id, 16'd16};
                        int_flat <= {64'd0, 16'h0000, TID_HEARTBEAT, 32'd8};
                        int_len  <= 5'd8;
                        tx_cnt   <= 6'd0;
                        state    <= TX_HDR;
                    end
                end

                TX_PEEK: begin
                    if (s_tvalid) begin
                        peek_word[8*tx_cnt +: 8] <= s_tdata;
                        if (s_tlast) begin
                            // message shorter than its own length field:
                            // impossible from our encoder, but never trust
                            cnt_errs <= cnt_errs + 32'd1;
                            state    <= TX_IDLE;
                        end else if (tx_cnt == 6'd3) begin
                            // FrameLen = 8 + BodyLen (low 16 bits = peek
                            // bytes 0 and 1, captured two cycles ago)
                            hdr_flat <= {seq_num, cfg_session_id,
                                         16'd8 + peek_word[15:0]};
                            tx_cnt   <= 6'd0;
                            state    <= TX_HDR;
                        end else begin
                            tx_cnt <= tx_cnt + 6'd1;
                        end
                    end
                end

                TX_HDR: begin
                    if (m_tready) begin
                        if (tx_cnt == 6'd7) begin
                            tx_cnt <= 6'd0;
                            state  <= (ftype == F_ORDER) ? TX_REPLAY : TX_INT;
                        end else begin
                            tx_cnt <= tx_cnt + 6'd1;
                        end
                    end
                end

                TX_REPLAY: begin
                    if (m_tready) begin
                        if (tx_cnt == 6'd3) begin
                            tx_cnt <= 6'd0;
                            state  <= TX_PAYLOAD;
                        end else begin
                            tx_cnt <= tx_cnt + 6'd1;
                        end
                    end
                end

                TX_PAYLOAD: begin
                    if (s_tvalid && m_tready && s_tlast) begin
                        seq_num    <= seq_num + 32'd1;
                        hb_cnt     <= 32'd0;
                        cnt_frames <= cnt_frames + 32'd1;
                        cnt_orders <= cnt_orders + 32'd1;
                        state      <= TX_IDLE;
                    end
                end

                TX_INT: begin
                    if (m_tready) begin
                        if (tx_cnt == {1'b0, int_len} - 6'd1) begin
                            seq_num    <= seq_num + 32'd1;
                            hb_cnt     <= 32'd0;
                            cnt_frames <= cnt_frames + 32'd1;
                            if (ftype == F_HB)
                                cnt_heartbeats <= cnt_heartbeats + 32'd1;
                            state <= TX_IDLE;
                        end else begin
                            tx_cnt <= tx_cnt + 6'd1;
                        end
                    end
                end

                default: state <= TX_IDLE;
            endcase
        end
    end

endmodule
