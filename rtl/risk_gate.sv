`timescale 1ns/1ps
//=============================================================================
// risk_gate — Block ⑦ of the BSE HFT tick-to-trade pipeline
//
// SEBI-style pre-trade risk checks between strategy and encoder. Six checks
// evaluated combinationally on each order, reject priority
// kill > band > qty > notional > gross > rate (one counter per order).
// Kill is a level input OR a sticky gap-kill latch (armed by
// cfg_kill_on_gap, set by md_decoder's gap_detected, cleared only by an
// explicit gap_clear pulse): a feed gap halts trading until someone
// deliberately resumes it. One-deep register stage: stalls upstream when
// the encoder stalls; rejected orders are consumed and vanish.
//
// See docs/blocks/07_risk_gate.md for the regulatory context.
//=============================================================================

module risk_gate (
    input  logic        clk,
    input  logic        rst_n,

    // kill controls
    input  logic        kill_switch,      // level: block while high
    input  logic        gap_detected,     // pulse from md_decoder
    input  logic        gap_clear,        // pulse: clear the sticky latch
    input  logic        cfg_kill_on_gap,

    // limits (hold stable while trading; retune between orders)
    input  logic [31:0] cfg_price_min,
    input  logic [31:0] cfg_price_max,
    input  logic [31:0] cfg_max_qty,
    input  logic [63:0] cfg_max_notional,
    input  logic [63:0] cfg_max_gross,
    input  logic [15:0] cfg_rate_limit,
    input  logic [31:0] cfg_rate_window,

    // orders in (from strategy_engine)
    input  logic        s_valid,
    output logic        s_ready,
    input  logic        s_side,
    input  logic [31:0] s_price,
    input  logic [31:0] s_qty,

    // approved orders out (to eti_encoder)
    output logic        m_valid,
    input  logic        m_ready,
    output logic        m_side,
    output logic [31:0] m_price,
    output logic [31:0] m_qty,

    // status
    output logic        killed,
    output logic [63:0] gross_sent,
    output logic [31:0] cnt_pass,
    output logic [31:0] cnt_rej_kill,
    output logic [31:0] cnt_rej_band,
    output logic [31:0] cnt_rej_qty,
    output logic [31:0] cnt_rej_notional,
    output logic [31:0] cnt_rej_gross,
    output logic [31:0] cnt_rej_rate
);

    // sticky gap-kill latch
    logic gap_killed;
    assign killed = kill_switch || gap_killed;

    // rate-limit window
    logic [31:0] win_cnt;
    logic [15:0] win_orders;

    // one-deep register stage: accept a new order when the slot is free
    // or being drained this cycle
    assign s_ready = !m_valid || m_ready;

    logic beat;
    assign beat = s_valid && s_ready;

    // ---- the checks (combinational; note the 32x32->64 multiplier) ----
    logic [63:0] notional;
    logic        band_ok, qty_ok, notional_ok, gross_ok, rate_ok, pass;
    assign notional    = s_price * s_qty;
    assign band_ok     = (s_price >= cfg_price_min) && (s_price <= cfg_price_max);
    assign qty_ok      = (s_qty != 32'd0) && (s_qty <= cfg_max_qty);
    assign notional_ok = (notional <= cfg_max_notional);
    assign gross_ok    = ((gross_sent + notional) <= cfg_max_gross);
    assign rate_ok     = (win_orders < cfg_rate_limit);
    assign pass        = !killed && band_ok && qty_ok
                         && notional_ok && gross_ok && rate_ok;

    logic rollover;
    assign rollover = (win_cnt == 32'd0);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            gap_killed       <= 1'b0;
            win_cnt          <= 32'd0;
            win_orders       <= 16'd0;
            m_valid          <= 1'b0;
            m_side           <= 1'b0;
            m_price          <= 32'd0;
            m_qty            <= 32'd0;
            gross_sent       <= 64'd0;
            cnt_pass         <= 32'd0;
            cnt_rej_kill     <= 32'd0;
            cnt_rej_band     <= 32'd0;
            cnt_rej_qty      <= 32'd0;
            cnt_rej_notional <= 32'd0;
            cnt_rej_gross    <= 32'd0;
            cnt_rej_rate     <= 32'd0;
        end else begin
            // sticky gap-kill
            if (gap_detected && cfg_kill_on_gap) gap_killed <= 1'b1;
            else if (gap_clear)                  gap_killed <= 1'b0;

            // window timer + budget
            if (rollover) win_cnt <= cfg_rate_window;
            else          win_cnt <= win_cnt - 32'd1;
            if (rollover && beat && pass)      win_orders <= 16'd1;
            else if (rollover)                 win_orders <= 16'd0;
            else if (beat && pass)             win_orders <= win_orders + 16'd1;

            // output stage drain (a same-cycle pass below overrides)
            if (m_valid && m_ready)
                m_valid <= 1'b0;

            // decision
            if (beat) begin
                if (pass) begin
                    m_valid    <= 1'b1;
                    m_side     <= s_side;
                    m_price    <= s_price;
                    m_qty      <= s_qty;
                    gross_sent <= gross_sent + notional;
                    cnt_pass   <= cnt_pass + 32'd1;
                end else if (killed)
                    cnt_rej_kill <= cnt_rej_kill + 32'd1;
                else if (!band_ok)
                    cnt_rej_band <= cnt_rej_band + 32'd1;
                else if (!qty_ok)
                    cnt_rej_qty <= cnt_rej_qty + 32'd1;
                else if (!notional_ok)
                    cnt_rej_notional <= cnt_rej_notional + 32'd1;
                else if (!gross_ok)
                    cnt_rej_gross <= cnt_rej_gross + 32'd1;
                else
                    cnt_rej_rate <= cnt_rej_rate + 32'd1;
            end
        end
    end

endmodule
