`timescale 1ns/1ps
//=============================================================================
// eti_encoder — Block ⑧ of the BSE HFT tick-to-trade pipeline
//
// Serializes one approved order into an ETI-style NewOrderSingle message
// (TemplateID 10100, 32 bytes, little-endian): the exact mirror of
// md_decoder's field assembly. The whole message is latched as one flat
// 256-bit vector; an indexed part-select emits it a byte per cycle, and
// little-endian order falls out of the bit layout for free. ClOrdID is a
// hardware 64-bit counter — unique per order, forever.
//
// One message at a time: s_ready only in idle; risk_gate's register stage
// holds the next order. See docs/blocks/08_eti_encoder.md.
//=============================================================================

module eti_encoder
    import hft_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,

    input  logic [31:0] cfg_secid,      // instrument stamped into every order

    // approved orders from risk_gate
    input  logic        s_valid,
    output logic        s_ready,
    input  logic        s_side,
    input  logic [31:0] s_price,
    input  logic [31:0] s_qty,

    // message byte stream to session_framer
    output logic [7:0]  m_tdata,
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic        m_tlast,

    // status
    output logic [31:0] cnt_sent,
    output logic [63:0] last_clordid
);

    localparam             MSG_BYTES = 32;
    localparam logic [5:0] LAST_BYTE = 6'd31;

    typedef enum logic {
        ST_IDLE   = 1'b0,
        ST_STREAM = 1'b1
    } state_t;

    state_t       state;
    logic [255:0] msg_flat;
    logic [5:0]   cnt;
    logic [63:0]  ord_seq;              // last assigned ClOrdID

    assign s_ready      = (state == ST_IDLE);
    assign m_tvalid     = (state == ST_STREAM);
    assign m_tdata      = msg_flat[8*cnt +: 8];
    assign m_tlast      = (state == ST_STREAM) && (cnt == LAST_BYTE);
    assign last_clordid = ord_seq;

    logic [7:0] side_byte;
    assign side_byte = (s_side == SIDE_SELL) ? EOBI_SIDE_SELL : EOBI_SIDE_BUY;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= ST_IDLE;
            msg_flat <= 256'd0;
            cnt      <= 6'd0;
            ord_seq  <= 64'd0;
            cnt_sent <= 32'd0;
        end else begin
            case (state)
                ST_IDLE: begin
                    if (s_valid) begin
                        // concatenation is MSB-first, so the wire's byte 0
                        // (BodyLen LSB) sits at the vector's low end
                        msg_flat <= {8'h00,                 // 31    : pad
                                     TIF_IOC,               // 30    : IOC
                                     ORDTYPE_LIMIT,         // 29    : limit
                                     side_byte,             // 28    : side
                                     s_qty,                 // 24-27 : qty
                                     s_price,               // 20-23 : price
                                     cfg_secid,             // 16-19 : secid
                                     ord_seq + 64'd1,       // 8-15  : ClOrdID
                                     16'h0000,              // 6-7   : pad
                                     TID_NEW_ORDER_SINGLE,  // 4-5   : template
                                     BLEN_NEW_ORDER};       // 0-3   : bodylen
                        ord_seq <= ord_seq + 64'd1;
                        cnt     <= 6'd0;
                        state   <= ST_STREAM;
                    end
                end

                ST_STREAM: begin
                    if (m_tready) begin
                        if (cnt == LAST_BYTE) begin
                            cnt_sent <= cnt_sent + 32'd1;
                            state    <= ST_IDLE;
                        end else begin
                            cnt <= cnt + 6'd1;
                        end
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
