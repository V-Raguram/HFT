`timescale 1ns/1ps
//=============================================================================
// book_side — one side of the limit order book (Block ④)
//
// Top-N price levels in registers, invariant-sorted best->worst with valid
// levels compacted at the low indices. Index 0 is the best price. All levels
// are examined in PARALLEL each command: N equality comparators find an
// existing level, N ordering comparators + a priority encoder find the
// insertion slot. Every update completes in exactly one cycle.
//
// IS_BID=1 sorts descending (best bid = highest); IS_BID=0 ascending
// (best ask = lowest). That one parameter is the entire difference between
// the two sides of a market.
//
// Truncation semantics: inserting into a full side pushes the worst level
// off the end (trunc_now); an insert worse than all N valid levels is
// dropped outright (also trunc_now). A REMOVE for an unknown price is
// reported (miss_now) and ignored — expected after truncation or feed gaps.
//=============================================================================

module book_side #(
    parameter N_LEVELS = 8,
    parameter IS_BID   = 1
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        flush,        // invalidate all levels (takes priority)

    input  logic        op_valid,     // apply a command this cycle
    input  logic        op_is_add,    // 1 = ADD, 0 = REMOVE
    input  logic [31:0] op_price,
    input  logic [31:0] op_qty,

    output logic        best_valid,
    output logic [31:0] best_price,
    output logic [31:0] best_qty,

    output logic        trunc_now,    // a level (or the insert) was lost
    output logic        miss_now      // REMOVE for a price we do not hold
);

    logic [31:0]         lvl_price [0:N_LEVELS-1];
    logic [31:0]         lvl_qty   [0:N_LEVELS-1];
    logic [N_LEVELS-1:0] lvl_valid;

    // ---- parallel search (combinational) ----
    logic   hit;
    integer hit_idx;      // integers as index regs: synthesis prunes width
    logic   ins_valid;
    integer ins_idx;
    integer i;

    always_comb begin
        hit       = 1'b0;
        hit_idx   = 0;
        ins_valid = 1'b0;
        ins_idx   = 0;
        // descending loop => lowest qualifying index wins (priority encode)
        for (i = N_LEVELS-1; i >= 0; i = i - 1) begin
            if (lvl_valid[i] && (lvl_price[i] == op_price)) begin
                hit     = 1'b1;
                hit_idx = i;
            end
            if (!lvl_valid[i]
                || (IS_BID ? (op_price > lvl_price[i])
                           : (op_price < lvl_price[i]))) begin
                ins_valid = 1'b1;
                ins_idx   = i;
            end
        end
    end

    // Compaction invariant: empty slots only at the tail, so
    // lvl_valid[N_LEVELS-1] == 1 means the side is full.
    assign trunc_now = op_valid && op_is_add && !hit
                       && (!ins_valid || lvl_valid[N_LEVELS-1]);
    assign miss_now  = op_valid && !op_is_add && !hit;

    assign best_valid = lvl_valid[0];
    assign best_price = lvl_price[0];
    assign best_qty   = lvl_qty[0];

    // ---- single-cycle update ----
    integer j;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lvl_valid <= {N_LEVELS{1'b0}};
            for (j = 0; j < N_LEVELS; j = j + 1) begin
                lvl_price[j] <= 32'd0;
                lvl_qty[j]   <= 32'd0;
            end
        end else if (flush) begin
            lvl_valid <= {N_LEVELS{1'b0}};
        end else if (op_valid) begin
            if (op_is_add) begin
                if (hit) begin
                    // aggregate onto the existing level
                    lvl_qty[hit_idx] <= lvl_qty[hit_idx] + op_qty;
                end else if (ins_valid) begin
                    // shift worse levels down one slot, insert
                    for (j = N_LEVELS-1; j >= 1; j = j - 1) begin
                        if (j > ins_idx) begin
                            lvl_price[j] <= lvl_price[j-1];
                            lvl_qty[j]   <= lvl_qty[j-1];
                            lvl_valid[j] <= lvl_valid[j-1];
                        end
                    end
                    lvl_price[ins_idx] <= op_price;
                    lvl_qty[ins_idx]   <= op_qty;
                    lvl_valid[ins_idx] <= 1'b1;
                end
                // else: full and worse than everything -> dropped (trunc_now)
            end else begin
                if (hit) begin
                    if (op_qty >= lvl_qty[hit_idx]) begin
                        // level exhausted: delete and compact upward
                        for (j = 0; j <= N_LEVELS-2; j = j + 1) begin
                            if (j >= hit_idx) begin
                                lvl_price[j] <= lvl_price[j+1];
                                lvl_qty[j]   <= lvl_qty[j+1];
                                lvl_valid[j] <= lvl_valid[j+1];
                            end
                        end
                        lvl_valid[N_LEVELS-1] <= 1'b0;
                    end else begin
                        lvl_qty[hit_idx] <= lvl_qty[hit_idx] - op_qty;
                    end
                end
                // else: miss_now — nothing to do
            end
        end
    end

endmodule
