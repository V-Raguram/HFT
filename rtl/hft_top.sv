`timescale 1ns/1ps
//=============================================================================
// hft_top — the assembled BSE HFT tick-to-trade engine
//
// rx wire -> eth_mac_rx -> ipv4_udp_rx -> md_decoder -> order_book ->
// strategy_engine -> risk_gate -> eti_encoder -> session_framer -> tx wire,
// with latency_monitor tapping both wires.
//
// The only logic added at this level is a single net: md_decoder's
// gap_detected fans out to order_book.flush AND risk_gate.gap_detected —
// a feed gap simultaneously invalidates the book and latches the kill
// switch. No block knows about the others; the policy lives in the wiring.
//=============================================================================

module hft_top #(
    parameter logic [47:0] LOCAL_MAC = 48'h02_00_00_AB_CD_01,
    parameter              N_LEVELS  = 8
)(
    input  logic        clk,
    input  logic        rst_n,

    // ingress wire: market data bytes from the PHY/MAC model
    input  logic [7:0]  rx_tdata,
    input  logic        rx_tvalid,
    output logic        rx_tready,
    input  logic        rx_tlast,

    // egress wire: session frames to the TCP/TOE model
    output logic [7:0]  tx_tdata,
    output logic        tx_tvalid,
    input  logic        tx_tready,
    output logic        tx_tlast,

    // network / feed configuration
    input  logic        promisc_en,
    input  logic [31:0] cfg_ip_daddr,
    input  logic [15:0] cfg_udp_dport,
    input  logic [31:0] cfg_secid,

    // strategy configuration
    input  logic        strat_en,
    input  logic [15:0] cfg_jump_ticks,
    input  logic [15:0] cfg_max_spread,
    input  logic [31:0] cfg_min_qty,
    input  logic [31:0] cfg_order_qty,
    input  logic [7:0]  cfg_ref_period,
    input  logic [15:0] cfg_cooldown,

    // risk configuration + controls
    input  logic        kill_switch,
    input  logic        gap_clear,
    input  logic        cfg_kill_on_gap,
    input  logic [31:0] cfg_price_min,
    input  logic [31:0] cfg_price_max,
    input  logic [31:0] cfg_max_qty,
    input  logic [63:0] cfg_max_notional,
    input  logic [63:0] cfg_max_gross,
    input  logic [15:0] cfg_rate_limit,
    input  logic [31:0] cfg_rate_window,

    // session control
    input  logic        connect,
    input  logic        disconnect,
    input  logic [15:0] cfg_session_id,
    input  logic [31:0] cfg_hb_interval,

    // status / demo visibility
    output logic        session_active,
    output logic        killed,
    output logic        gap_pulse,
    output logic        bid_valid,
    output logic [31:0] bid_price,
    output logic        ask_valid,
    output logic [31:0] ask_price,
    output logic        lat_valid,
    output logic [31:0] lat_last,
    output logic [31:0] lat_min,
    output logic [31:0] lat_max,
    output logic [31:0] cnt_meas,
    output logic [31:0] cnt_orders_sent,
    output logic [31:0] cnt_risk_pass,
    output logic [31:0] cnt_risk_rej_kill,
    output logic [31:0] cnt_seq_gaps
);

    // ---- inter-block wiring ----
    logic [7:0]  ip_tdata;    logic ip_tvalid, ip_tready, ip_tlast;
    logic [7:0]  udp_tdata;   logic udp_tvalid, udp_tready, udp_tlast, udp_tuser;
    logic        cmd_valid, cmd_ready, cmd_side;
    logic [1:0]  cmd_op;
    logic [31:0] cmd_secid, cmd_price, cmd_qty;
    logic        gap_detected;
    logic        bidv, askv, bbo_update;
    logic [31:0] bidp, bidq, askp, askq;
    logic        ord_valid, ord_ready, ord_side;
    logic [31:0] ord_price, ord_qty;
    logic        apr_valid, apr_ready, apr_side;
    logic [31:0] apr_price, apr_qty;
    logic [7:0]  msg_tdata;   logic msg_tvalid, msg_tready, msg_tlast;

    assign gap_pulse = gap_detected;
    assign bid_valid = bidv;
    assign bid_price = bidp;
    assign ask_valid = askv;
    assign ask_price = askp;

    eth_mac_rx #(.LOCAL_MAC(LOCAL_MAC)) u_mac (
        .clk(clk), .rst_n(rst_n),
        .promisc_en(promisc_en),
        .s_tdata(rx_tdata), .s_tvalid(rx_tvalid),
        .s_tready(rx_tready), .s_tlast(rx_tlast),
        .m_tdata(ip_tdata), .m_tvalid(ip_tvalid),
        .m_tready(ip_tready), .m_tlast(ip_tlast),
        .cnt_frames_ok(), .cnt_frames_drop()
    );

    ipv4_udp_rx u_udp (
        .clk(clk), .rst_n(rst_n),
        .cfg_ip_daddr(cfg_ip_daddr), .cfg_udp_dport(cfg_udp_dport),
        .s_tdata(ip_tdata), .s_tvalid(ip_tvalid),
        .s_tready(ip_tready), .s_tlast(ip_tlast),
        .m_tdata(udp_tdata), .m_tvalid(udp_tvalid),
        .m_tready(udp_tready), .m_tlast(udp_tlast), .m_tuser(udp_tuser),
        .cnt_pkts_ok(), .cnt_pkts_drop(), .cnt_pkts_err()
    );

    md_decoder u_dec (
        .clk(clk), .rst_n(rst_n),
        .s_tdata(udp_tdata), .s_tvalid(udp_tvalid),
        .s_tready(udp_tready), .s_tlast(udp_tlast), .s_tuser(udp_tuser),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready),
        .cmd_op(cmd_op), .cmd_side(cmd_side), .cmd_secid(cmd_secid),
        .cmd_price(cmd_price), .cmd_qty(cmd_qty),
        .gap_detected(gap_detected),
        .cnt_pkts_ok(), .cnt_pkts_bad(), .cnt_msgs_dec(), .cnt_msgs_skip(),
        .cnt_seq_gaps(cnt_seq_gaps)
    );

    order_book #(.N_LEVELS(N_LEVELS)) u_book (
        .clk(clk), .rst_n(rst_n),
        .flush(gap_detected),                    // the integrity net
        .cfg_secid(cfg_secid),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready),
        .cmd_op(cmd_op), .cmd_side(cmd_side), .cmd_secid(cmd_secid),
        .cmd_price(cmd_price), .cmd_qty(cmd_qty),
        .bid_valid(bidv), .bid_price(bidp), .bid_qty(bidq),
        .ask_valid(askv), .ask_price(askp), .ask_qty(askq),
        .bbo_update(bbo_update),
        .trade_valid(), .trade_side(), .trade_price(), .trade_qty(),
        .cnt_updates(), .cnt_trades(), .cnt_trunc(), .cnt_miss(),
        .cnt_filtered()
    );

    strategy_engine u_strat (
        .clk(clk), .rst_n(rst_n),
        .strat_en(strat_en),
        .cfg_jump_ticks(cfg_jump_ticks), .cfg_max_spread(cfg_max_spread),
        .cfg_min_qty(cfg_min_qty), .cfg_order_qty(cfg_order_qty),
        .cfg_ref_period(cfg_ref_period), .cfg_cooldown(cfg_cooldown),
        .bid_valid(bidv), .bid_price(bidp), .bid_qty(bidq),
        .ask_valid(askv), .ask_price(askp), .ask_qty(askq),
        .bbo_update(bbo_update),
        .ord_valid(ord_valid), .ord_ready(ord_ready),
        .ord_side(ord_side), .ord_price(ord_price), .ord_qty(ord_qty),
        .cnt_orders(), .cnt_supp(), .cnt_drop()
    );

    risk_gate u_risk (
        .clk(clk), .rst_n(rst_n),
        .kill_switch(kill_switch),
        .gap_detected(gap_detected),             // the integrity net again
        .gap_clear(gap_clear),
        .cfg_kill_on_gap(cfg_kill_on_gap),
        .cfg_price_min(cfg_price_min), .cfg_price_max(cfg_price_max),
        .cfg_max_qty(cfg_max_qty), .cfg_max_notional(cfg_max_notional),
        .cfg_max_gross(cfg_max_gross),
        .cfg_rate_limit(cfg_rate_limit), .cfg_rate_window(cfg_rate_window),
        .s_valid(ord_valid), .s_ready(ord_ready),
        .s_side(ord_side), .s_price(ord_price), .s_qty(ord_qty),
        .m_valid(apr_valid), .m_ready(apr_ready),
        .m_side(apr_side), .m_price(apr_price), .m_qty(apr_qty),
        .killed(killed), .gross_sent(),
        .cnt_pass(cnt_risk_pass), .cnt_rej_kill(cnt_risk_rej_kill),
        .cnt_rej_band(), .cnt_rej_qty(), .cnt_rej_notional(),
        .cnt_rej_gross(), .cnt_rej_rate()
    );

    eti_encoder u_enc (
        .clk(clk), .rst_n(rst_n),
        .cfg_secid(cfg_secid),
        .s_valid(apr_valid), .s_ready(apr_ready),
        .s_side(apr_side), .s_price(apr_price), .s_qty(apr_qty),
        .m_tdata(msg_tdata), .m_tvalid(msg_tvalid),
        .m_tready(msg_tready), .m_tlast(msg_tlast),
        .cnt_sent(), .last_clordid()
    );

    session_framer u_sess (
        .clk(clk), .rst_n(rst_n),
        .connect(connect), .disconnect(disconnect),
        .cfg_session_id(cfg_session_id), .cfg_hb_interval(cfg_hb_interval),
        .s_tdata(msg_tdata), .s_tvalid(msg_tvalid),
        .s_tready(msg_tready), .s_tlast(msg_tlast),
        .m_tdata(tx_tdata), .m_tvalid(tx_tvalid),
        .m_tready(tx_tready), .m_tlast(tx_tlast),
        .session_active(session_active), .next_seq(),
        .cnt_frames(), .cnt_orders(cnt_orders_sent),
        .cnt_heartbeats(), .cnt_errs()
    );

    latency_monitor u_lat (
        .clk(clk), .rst_n(rst_n),
        .in_valid(rx_tvalid), .in_ready(rx_tready), .in_last(rx_tlast),
        .out_valid(tx_tvalid), .out_ready(tx_tready), .out_last(tx_tlast),
        .lat_valid(lat_valid), .lat_last(lat_last),
        .lat_min(lat_min), .lat_max(lat_max), .cnt_meas(cnt_meas)
    );

endmodule
