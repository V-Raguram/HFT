`timescale 1ns/1ps
//=============================================================================
// latency_monitor — Block ⑩ of the BSE HFT tick-to-trade pipeline
//
// Passive tap on both wires: latches a timestamp at every ingress frame's
// first byte (SOF), and on every egress SOF reports the tick-to-trade
// delta in cycles (last / min / max / count). Drives nothing into the
// datapath — measurement must never perturb the thing measured.
//
// Association rule: each egress frame is measured against the LATEST
// ingress SOF (correct for one-tick-one-order; see doc for limits).
// Egress before the first tick (e.g. the logon frame) is ignored.
//=============================================================================

module latency_monitor (
    input  logic        clk,
    input  logic        rst_n,

    // ingress wire tap (market data into eth_mac_rx)
    input  logic        in_valid,
    input  logic        in_ready,
    input  logic        in_last,

    // egress wire tap (session frames out of session_framer)
    input  logic        out_valid,
    input  logic        out_ready,
    input  logic        out_last,

    // measurements
    output logic        lat_valid,      // 1-cycle pulse: lat_last updated
    output logic [31:0] lat_last,
    output logic [31:0] lat_min,
    output logic [31:0] lat_max,
    output logic [31:0] cnt_meas
);

    logic [31:0] ts_now;
    logic        in_frame_i;    // mid-frame flags for SOF detection
    logic        in_frame_o;
    logic        tick_seen;
    logic [31:0] tick_ts;

    logic in_beat, out_beat;
    assign in_beat  = in_valid && in_ready;
    assign out_beat = out_valid && out_ready;

    logic [31:0] delta;
    assign delta = ts_now - tick_ts;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ts_now     <= 32'd0;
            in_frame_i <= 1'b0;
            in_frame_o <= 1'b0;
            tick_seen  <= 1'b0;
            tick_ts    <= 32'd0;
            lat_valid  <= 1'b0;
            lat_last   <= 32'd0;
            lat_min    <= 32'hFFFF_FFFF;
            lat_max    <= 32'd0;
            cnt_meas   <= 32'd0;
        end else begin
            ts_now    <= ts_now + 32'd1;
            lat_valid <= 1'b0;

            if (in_beat) begin
                if (!in_frame_i) begin              // ingress SOF: a tick lands
                    tick_ts   <= ts_now;
                    tick_seen <= 1'b1;
                end
                in_frame_i <= !in_last;
            end

            if (out_beat) begin
                if (!in_frame_o && tick_seen) begin // egress SOF: order leaves
                    lat_last  <= delta;
                    lat_valid <= 1'b1;
                    cnt_meas  <= cnt_meas + 32'd1;
                    if (delta < lat_min) lat_min <= delta;
                    if (delta > lat_max) lat_max <= delta;
                end
                in_frame_o <= !out_last;
            end
        end
    end

endmodule
