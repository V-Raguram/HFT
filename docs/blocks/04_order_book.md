# Block ④ — `order_book` : Hardware Limit Order Book

> **Position in pipeline:** fourth block, and the heart of the machine.
> Consumes normalized commands from `md_decoder` (block ③) and publishes
> **Best Bid/Offer** to `strategy_engine` (block ⑥), plus a trade tape.
> Split into two files: `order_book.sv` (top: filtering, counters, BBO/trade
> outputs) and `book_side.sv` (one sorted price-level array, instantiated
> twice — bids descending, asks ascending).

---

## 1. Purpose

A **limit order book** is the market's state: every resting buy order (bid)
and sell order (ask), organized by price. What a strategy actually consumes
is the top of it:

```
            ASKS (sellers)                       "best ask" = lowest sell price
   qty 40 @ 2456.90                    ▲ worse
   qty 25 @ 2456.75                    │
   qty 10 @ 2456.60   ◄── BEST ASK ────┘
   ─────────────────  ◄── the SPREAD (ask − bid)
   qty 15 @ 2456.50   ◄── BEST BID ────┐
   qty 30 @ 2456.45                    │
   qty 55 @ 2456.30                    ▼ worse
            BIDS (buyers)                        "best bid" = highest buy price
```

This block maintains both sides **per instrument** (one configured
`cfg_secid`; commands for anything else are filtered out) and re-publishes
the BBO **one clock cycle** after every book-changing command.

## 2. Technical knowledge you need

### 2.1 The memory-architecture decision (the interview question)

| | **Sorted register array (ours)** | Direct-mapped BRAM |
|---|---|---|
| Idea | Top-N levels per side in flip-flops, kept sorted, best at index 0 | `qty[price − base]` in block RAM, full price window |
| Update | 1 cycle, fixed — parallel compare + shift | 1–2 cycles for the level, **but** finding the new best after a level empties needs a scan |
| Best price | free — it's index 0 | priority-encode over occupancy bitmap, or scan |
| Depth | N levels (truncated) | full window |
| Cost | N × ~65 FF × 2 sides — fine for N=8..32 | BRAM + bitmap logic |

Real FPGA trading systems overwhelmingly keep the **top of book in registers**
— strategies act on the best few levels, and *fixed, minimal* latency is the
entire point. Full depth lives in software alongside. Our N is a parameter
(`N_LEVELS`, default 8), so you can quote the scaling story.

### 2.2 The sorted-array microarchitecture

Per side, three register files: `lvl_price[N]`, `lvl_qty[N]`, `lvl_valid[N]`,
invariant-sorted best→worst with valid levels compacted at low indices.
Each command evaluates **all levels in parallel** (this is what hardware is
*for* — a CPU would binary-search):

- **match**: N equality comparators → does this price already have a level?
- **insert position**: N "would the new price sit above slot i?" comparators
  → priority encoder picks the first winning slot.

Then one of four single-cycle actions:

| Command | Case | Action |
|---|---|---|
| ADD | price exists | `qty[i] += cmd_qty` (aggregation — it's a *level*, not an order) |
| ADD | new price | shift worse levels down one slot, insert; slot N−1 falls off |
| REMOVE | qty < level qty | `qty[i] -= cmd_qty` |
| REMOVE | qty ≥ level qty | delete level, shift better…worse up to compact |

The bid side and ask side are the **same module** with one parameter flipped:
`IS_BID` selects `>` or `<` in the comparators. Sorting direction is one bit.

### 2.3 Truncation — what falling off the end means

With N levels, an insert into a full side pushes the worst level into
oblivion (and an insert *worse* than all N is dropped outright). That level
is **gone forever** — if deletes later empty the slots above, the book is
simply shallower than the market. `cnt_trunc` counts every loss so you can
size N honestly: if it ticks during a session, N was too small. Real systems
run a full-depth software book in parallel and resynchronize; that's on our
stretch list, and `cnt_trunc` is the evidence for when it matters.

Related honesty: a REMOVE for a price we don't hold (`cnt_miss`) is *expected*
after truncation or a feed gap — the exchange deletes an order we never had.
Counted, ignored, book stays consistent.

### 2.4 Flush: gap recovery

Block ③ pulses `gap_detected` when market data was lost — the book may no
longer match the market. The correct reaction is to **stop trusting the book**:
the `flush` input invalidates both sides in one cycle (BBO goes invalid, which
strategies must treat as "hands off"). Real T7 members then replay a snapshot;
we rebuild from the incremental feed as it flows. Top-level wiring (block ⑩
era) connects `gap_detected → flush`; the port keeps this block's policy
decisions outside it.

### 2.5 Differential verification (how this block is tested)

The testbench contains a **golden reference model** — the same top-N book
semantics written as plain behavioral code — and drives DUT + model with
identical commands: 12 directed tests for readable failures, then a
**1000-command randomized storm** (weighted ops, prices in a tight band to
force collisions, removes aimed at real levels 60% of the time). After every
command the DUT's BBO must equal the model's; at the end, six counters and
the exact count of `bbo_update`/trade pulses must match. Random inputs find
the corner cases you didn't think of; the model defines what "correct" means.
This DUT-vs-model pattern is exactly how professional verification works.

## 3. Interface specification

### Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `N_LEVELS` | 8 | Price levels tracked per side |

### Ports (`order_book`)

| Port | Width | Dir | Description |
|---|---|---|---|
| `clk`, `rst_n` | 1 | in | Clock, async active-low reset |
| `flush` | 1 | in | Invalidate both sides (gap recovery) |
| `cfg_secid` | 32 | in | The one instrument this book tracks |
| `cmd_valid/ready` | 1 | in/out | Command handshake (`cmd_ready` is constant 1 — single-cycle updates never stall) |
| `cmd_op/side/secid/price/qty` | 2/1/32/32/32 | in | Command from block ③ |
| `bid_valid`, `bid_price`, `bid_qty` | 1/32/32 | out | Best bid (price/qty forced 0 when invalid) |
| `ask_valid`, `ask_price`, `ask_qty` | 1/32/32 | out | Best ask (ditto) |
| `bbo_update` | 1 | out | 1-cycle pulse: some BBO field just changed |
| `trade_valid/side/price/qty` | 1/1/32/32 | out | Trade tape: 1-cycle pulse per TRADE command |
| `cnt_updates/trades/trunc/miss/filtered` | 32 | out | Status counters |

**Latency:** command handshake → updated BBO visible = **1 cycle**;
`bbo_update` pulse follows 1 cycle after that.

## 4. Test plan (`tb/tb_order_book.sv`)

| # | Test | Proves |
|---|---|---|
| T1 | First bid | BBO valid/values, ask side untouched |
| T2 | Better bid then worse bid | best replaced; depth absorbs the worse |
| T3 | Same-price add | qty aggregates, no new level |
| T4 | Partial remove at best | qty shrinks, level survives |
| T5 | Full remove at best | next level promoted to BBO |
| T6 | Ask-side basics | `IS_BID=0` comparator direction |
| T7 | Fill N, insert better, drain by deletes | displaced level provably gone (`cnt_trunc`) |
| T8 | Insert worse than full book | dropped, `cnt_trunc` |
| T9 | Remove unknown price | `cnt_miss`, book untouched |
| T10 | Wrong `secid` | `cnt_filtered`, book untouched |
| T11 | TRADE command | tape pulse with exact fields, book untouched |
| T12 | `flush` | both sides invalid, `bbo_update` fires |
| T13 | **1000-op random storm vs golden model** | BBO equal after every op |
| — | Audit | all 5 counters + pulse counts == model's |

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_order_book
gtkwave .\sim\tb_order_book.vcd
```

**What to watch in GTKWave:** add `bid_side.lvl_price[0..7]` and
`lvl_valid` — during T2/T7 you can *see* the array shift like a hardware
priority queue. Watch `bid_price`/`ask_price` around T5: a delete at the top
promotes index 1 in a single cycle. During the storm, leave `bbo_update` and
both best prices on screen — that dancing line is your book tracking a
thousand-event market.
