`timescale 1ns/1ps
//=============================================================================
// order_book — Block ④ of the BSE HFT tick-to-trade pipeline
//
// Per-instrument limit order book: filters commands by SecurityID, routes
// ADD/REMOVE to the two book_side instances (bids descending / asks
// ascending — same module, one parameter flipped), forwards TRADE commands
// to the trade tape, and publishes the Best Bid/Offer with a change pulse.
//
// cmd_ready is constant 1: every update completes in a single cycle, so the
// book can absorb commands back-to-back at line rate.
//
// See docs/blocks/04_order_book.md for the architecture discussion.
//=============================================================================

module order_book
    import hft_pkg::*;
#(
    parameter N_LEVELS = 8
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        flush,          // gap recovery: invalidate the book
    input  logic [31:0] cfg_secid,      // instrument this book tracks

    // command input from md_decoder
    input  logic        cmd_valid,
    output logic        cmd_ready,
    input  logic [1:0]  cmd_op,
    input  logic        cmd_side,
    input  logic [31:0] cmd_secid,
    input  logic [31:0] cmd_price,
    input  logic [31:0] cmd_qty,

    // Best Bid/Offer to strategy_engine (price/qty forced 0 when invalid)
    output logic        bid_valid,
    output logic [31:0] bid_price,
    output logic [31:0] bid_qty,
    output logic        ask_valid,
    output logic [31:0] ask_price,
    output logic [31:0] ask_qty,
    output logic        bbo_update,     // 1-cycle pulse on any BBO change

    // trade tape to strategy_engine
    output logic        trade_valid,    // 1-cycle pulse
    output logic        trade_side,
    output logic [31:0] trade_price,
    output logic [31:0] trade_qty,

    // status counters
    output logic [31:0] cnt_updates,
    output logic [31:0] cnt_trades,
    output logic [31:0] cnt_trunc,
    output logic [31:0] cnt_miss,
    output logic [31:0] cnt_filtered
);

    assign cmd_ready = 1'b1;

    logic sec_match;
    logic accept;
    logic is_trade;
    logic is_add;      // named wire: Icarus mis-elaborates package constants
                       // inside port-connection expressions (yields X)
    assign sec_match = (cmd_secid == cfg_secid);
    assign accept    = cmd_valid && sec_match;
    assign is_trade  = (cmd_op == OP_TRADE);
    assign is_add    = (cmd_op == OP_ADD);

    logic bid_op;
    logic ask_op;
    assign bid_op = accept && !is_trade && (cmd_side == SIDE_BUY);
    assign ask_op = accept && !is_trade && (cmd_side == SIDE_SELL);

    logic        bid_v_raw, ask_v_raw;
    logic [31:0] bid_p_raw, bid_q_raw;
    logic [31:0] ask_p_raw, ask_q_raw;
    logic        bid_trunc, bid_miss;
    logic        ask_trunc, ask_miss;

    book_side #(.N_LEVELS(N_LEVELS), .IS_BID(1)) bid_side (
        .clk        (clk),
        .rst_n      (rst_n),
        .flush      (flush),
        .op_valid   (bid_op),
        .op_is_add  (is_add),
        .op_price   (cmd_price),
        .op_qty     (cmd_qty),
        .best_valid (bid_v_raw),
        .best_price (bid_p_raw),
        .best_qty   (bid_q_raw),
        .trunc_now  (bid_trunc),
        .miss_now   (bid_miss)
    );

    book_side #(.N_LEVELS(N_LEVELS), .IS_BID(0)) ask_side (
        .clk        (clk),
        .rst_n      (rst_n),
        .flush      (flush),
        .op_valid   (ask_op),
        .op_is_add  (is_add),
        .op_price   (cmd_price),
        .op_qty     (cmd_qty),
        .best_valid (ask_v_raw),
        .best_price (ask_p_raw),
        .best_qty   (ask_q_raw),
        .trunc_now  (ask_trunc),
        .miss_now   (ask_miss)
    );

    // gate prices/qtys so an invalid side reads as clean zeros
    assign bid_valid = bid_v_raw;
    assign bid_price = bid_v_raw ? bid_p_raw : 32'd0;
    assign bid_qty   = bid_v_raw ? bid_q_raw : 32'd0;
    assign ask_valid = ask_v_raw;
    assign ask_price = ask_v_raw ? ask_p_raw : 32'd0;
    assign ask_qty   = ask_v_raw ? ask_q_raw : 32'd0;

    // BBO change detection: register the bundle, pulse on any difference
    logic [129:0] bbo_bundle;
    logic [129:0] bbo_prev;
    assign bbo_bundle = {bid_valid, bid_price, bid_qty,
                         ask_valid, ask_price, ask_qty};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bbo_prev   <= 130'd0;
            bbo_update <= 1'b0;
        end else begin
            bbo_prev   <= bbo_bundle;
            bbo_update <= (bbo_bundle != bbo_prev);
        end
    end

    // trade tape + counters
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            trade_valid  <= 1'b0;
            trade_side   <= SIDE_BUY;
            trade_price  <= 32'd0;
            trade_qty    <= 32'd0;
            cnt_updates  <= 32'd0;
            cnt_trades   <= 32'd0;
            cnt_trunc    <= 32'd0;
            cnt_miss     <= 32'd0;
            cnt_filtered <= 32'd0;
        end else begin
            trade_valid <= accept && is_trade;
            if (accept && is_trade) begin
                trade_side  <= cmd_side;
                trade_price <= cmd_price;
                trade_qty   <= cmd_qty;
            end

            if (accept && !is_trade)
                cnt_updates <= cnt_updates + 32'd1;
            if (accept && is_trade)
                cnt_trades <= cnt_trades + 32'd1;
            if (cmd_valid && !sec_match)
                cnt_filtered <= cnt_filtered + 32'd1;
            if (bid_trunc || ask_trunc)
                cnt_trunc <= cnt_trunc + 32'd1;
            if (bid_miss || ask_miss)
                cnt_miss <= cnt_miss + 32'd1;
        end
    end

endmodule
