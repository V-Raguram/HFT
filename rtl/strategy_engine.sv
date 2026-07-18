`timescale 1ns/1ps
//=============================================================================
// strategy_engine — Block ⑥ of the BSE HFT tick-to-trade pipeline
//
// Mid-price momentum trigger, evaluated ONLY on bbo_update pulses (no stale
// signals): fires when the mid moves >= cfg_jump_ticks away from a reference
// snapshotted every cfg_ref_period updates (jump vs drift discrimination).
// Gates: enable, spread cap, touch-liquidity minimum, cooldown throttle.
// Orders are marketable limits at the touch, qty capped by displayed size.
// A trigger while the previous order is still undelivered is dropped and
// counted — a strategy cannot stall the market.
//
// See docs/blocks/06_strategy_engine.md for the theory.
//=============================================================================

module strategy_engine
    import hft_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,

    // runtime configuration
    input  logic        strat_en,
    input  logic [15:0] cfg_jump_ticks,
    input  logic [15:0] cfg_max_spread,
    input  logic [31:0] cfg_min_qty,
    input  logic [31:0] cfg_order_qty,
    input  logic [7:0]  cfg_ref_period,
    input  logic [15:0] cfg_cooldown,

    // market state from order_book
    input  logic        bid_valid,
    input  logic [31:0] bid_price,
    input  logic [31:0] bid_qty,
    input  logic        ask_valid,
    input  logic [31:0] ask_price,
    input  logic [31:0] ask_qty,
    input  logic        bbo_update,     // evaluation strobe

    // order decision to risk_gate
    output logic        ord_valid,
    input  logic        ord_ready,
    output logic        ord_side,
    output logic [31:0] ord_price,
    output logic [31:0] ord_qty,

    // status counters
    output logic [31:0] cnt_orders,
    output logic [31:0] cnt_supp,
    output logic [31:0] cnt_drop
);

    // strategy state
    logic [31:0] ref_price;
    logic        ref_valid;
    logic [7:0]  ref_cnt;
    logic [15:0] cooldown;

    // ---- market view (combinational) ----
    logic        bbo_ok;
    logic [32:0] price_sum;
    logic [31:0] mid;
    logic [31:0] spread;
    assign bbo_ok    = bid_valid && ask_valid && (bid_price < ask_price);
    assign price_sum = {1'b0, bid_price} + {1'b0, ask_price};
    assign mid       = price_sum[32:1];
    assign spread    = ask_price - bid_price;

    // ---- trigger + gates (combinational) ----
    logic        trig_up;
    logic        trig_dn;
    logic        trig;
    logic [31:0] touch_qty;
    logic        gates_ok;
    assign trig_up   = ref_valid && bbo_ok && (mid > ref_price)
                       && ((mid - ref_price) >= {16'd0, cfg_jump_ticks});
    assign trig_dn   = ref_valid && bbo_ok && (ref_price > mid)
                       && ((ref_price - mid) >= {16'd0, cfg_jump_ticks});
    assign trig      = trig_up || trig_dn;
    assign touch_qty = trig_up ? ask_qty : bid_qty;
    assign gates_ok  = strat_en
                       && (spread <= {16'd0, cfg_max_spread})
                       && (touch_qty >= cfg_min_qty)
                       && (cooldown == 16'd0);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ref_price  <= 32'd0;
            ref_valid  <= 1'b0;
            ref_cnt    <= 8'd0;
            cooldown   <= 16'd0;
            ord_valid  <= 1'b0;
            ord_side   <= SIDE_BUY;
            ord_price  <= 32'd0;
            ord_qty    <= 32'd0;
            cnt_orders <= 32'd0;
            cnt_supp   <= 32'd0;
            cnt_drop   <= 32'd0;
        end else begin
            if (ord_valid && ord_ready)
                ord_valid <= 1'b0;
            if (cooldown != 16'd0)
                cooldown <= cooldown - 16'd1;

            if (bbo_update) begin
                if (!bbo_ok) begin
                    // one-sided / locked / crossed / flushed book:
                    // stand down and re-seed on recovery
                    ref_valid <= 1'b0;
                end else if (!ref_valid) begin
                    ref_price <= mid;       // seed
                    ref_valid <= 1'b1;
                    ref_cnt   <= 8'd0;
                end else if (trig && gates_ok) begin
                    // decision made: state advances even if delivery fails
                    if (!ord_valid || ord_ready) begin
                        ord_valid  <= 1'b1;
                        ord_side   <= trig_up ? SIDE_BUY : SIDE_SELL;
                        ord_price  <= trig_up ? ask_price : bid_price;
                        ord_qty    <= (touch_qty < cfg_order_qty) ? touch_qty
                                                                  : cfg_order_qty;
                        cnt_orders <= cnt_orders + 32'd1;
                    end else begin
                        cnt_drop <= cnt_drop + 32'd1;
                    end
                    ref_price <= mid;       // re-arm from here
                    ref_cnt   <= 8'd0;
                    cooldown  <= cfg_cooldown;
                end else begin
                    if (trig)               // blocked by a gate
                        cnt_supp <= cnt_supp + 32'd1;
                    // advance the sampling window (jump-vs-drift)
                    if ({1'b0, ref_cnt} + 9'd1 >= {1'b0, cfg_ref_period}) begin
                        ref_price <= mid;
                        ref_cnt   <= 8'd0;
                    end else begin
                        ref_cnt <= ref_cnt + 8'd1;
                    end
                end
            end
        end
    end

endmodule
