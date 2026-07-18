`timescale 1ns/1ps
//=============================================================================
// hft_pkg — Block ⑤ of the BSE HFT tick-to-trade pipeline (grown as needed)
//
// Shared constants for the EOBI-style market-data protocol and the
// normalized book-command bus. Packages must be compiled before their
// importers — scripts/run.ps1 passes this file to iverilog first.
//=============================================================================

package hft_pkg;

    // T7 EOBI template IDs (real values)
    localparam logic [15:0] TID_PACKET_HEADER = 16'd13002;
    localparam logic [15:0] TID_ORDER_ADD     = 16'd13100;
    localparam logic [15:0] TID_ORDER_MODIFY  = 16'd13101;
    localparam logic [15:0] TID_ORDER_DELETE  = 16'd13102;
    localparam logic [15:0] TID_EXEC_SUMMARY  = 16'd13202;

    // body lengths of our simplified layouts (incl. 4-byte message header)
    localparam logic [15:0] BLEN_PACKET_HEADER = 16'd16;
    localparam logic [15:0] BLEN_ORDER_ADD     = 16'd20;
    localparam logic [15:0] BLEN_ORDER_MODIFY  = 16'd28;
    localparam logic [15:0] BLEN_ORDER_DELETE  = 16'd20;
    localparam logic [15:0] BLEN_EXEC_SUMMARY  = 16'd20;

    // EOBI side encoding on the wire
    localparam logic [7:0] EOBI_SIDE_BUY  = 8'd1;
    localparam logic [7:0] EOBI_SIDE_SELL = 8'd2;

    // T7 ETI order entry (TX path)
    localparam logic [15:0] TID_SESSION_LOGON    = 16'd10000;
    localparam logic [15:0] TID_HEARTBEAT        = 16'd10011;
    localparam logic [15:0] TID_NEW_ORDER_SINGLE = 16'd10100;
    localparam logic [31:0] BLEN_NEW_ORDER       = 32'd32;   // our trimmed layout
    localparam logic [7:0]  ORDTYPE_LIMIT        = 8'd2;
    localparam logic [7:0]  TIF_IOC              = 8'd3;     // immediate-or-cancel

    // normalized book-command bus
    localparam logic [1:0] OP_ADD    = 2'd0;   // add qty at price level
    localparam logic [1:0] OP_REMOVE = 2'd1;   // remove qty at price level
    localparam logic [1:0] OP_TRADE  = 2'd2;   // execution print (informational)

    localparam logic SIDE_BUY  = 1'b0;
    localparam logic SIDE_SELL = 1'b1;

endpackage
