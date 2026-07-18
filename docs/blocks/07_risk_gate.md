# Block ⑦ — `risk_gate` : Pre-Trade Risk Checks & Kill Switch

> **Position in pipeline:** between `strategy_engine` (block ⑥) and
> `eti_encoder` (block ⑧). Every order must pass EVERY check to reach the
> wire. This placement is not a design choice — it's a regulatory
> requirement.

---

## 1. Purpose

India's market regulator **SEBI** mandates that algorithmic trading systems
implement **pre-trade risk controls** — price bands, quantity limits, order
value limits, message throttles, and a kill switch (see SEBI's 2012 algo
trading circular and its successors; exchanges enforce their own layer too).
For FPGA trading, firms implement these checks *in the hardware path itself* —
software supervision would reintroduce exactly the latency the FPGA removed,
and a runaway strategy can fire thousands of orders before software notices.

This block is that hardware: six independent checks, evaluated
combinationally in one cycle, each with its own rejection counter (when the
compliance officer asks "why did order flow stop at 10:42", counters answer).

## 2. Technical knowledge you need

### 2.1 The checks, and what each protects against

| # | Check | Config | Protects against |
|---|---|---|---|
| 1 | **Kill switch** | `kill_switch` level + sticky gap-kill | Everything — the human/automatic OFF button |
| 2 | **Price band** | `cfg_price_min/max` | Fat-finger prices, trading through a circuit limit |
| 3 | **Max quantity** | `cfg_max_qty` (also rejects qty 0) | A single oversized clip |
| 4 | **Max notional** | `cfg_max_notional` (price × qty) | Plausible qty × plausible price = implausible value |
| 5 | **Gross exposure** | `cfg_max_gross` (cumulative sent notional) | Death by a thousand valid orders |
| 6 | **Rate limit** | `cfg_rate_limit` per `cfg_rate_window` cycles | Machine-gunning the exchange (exchanges fine you for this) |

**Reject priority** (one counter ticks per rejected order):
`kill > band > qty > notional > gross > rate`. A killed oversized order
counts as killed — priority makes counters unambiguous and testable.

### 2.2 The kill switch is sticky — and wired to the feed

Two sources OR into `killed`:
- `kill_switch` — a level input (in deployment: a software register or a
  physical panel switch).
- `gap_killed` — a **latch** set when `gap_detected` (block ③) fires while
  `cfg_kill_on_gap=1`, cleared only by an explicit `gap_clear` pulse.

The latch is the point: a feed gap means the book may be wrong, and *the
strategy that trades on it doesn't know that*. Auto-halt on gap, require a
deliberate human/software act to resume — this closes the integrity loop we
began building in block ③ (`gap_detected`) and block ④ (`flush`).

### 2.3 Notional needs a multiplier

`notional = price × qty` is a 32×32→64-bit multiply — our first real
arithmetic. In simulation it's one line; in synthesis it maps to DSP blocks,
and at high clock rates you'd pipeline it (check the order one cycle later).
We keep it combinational for clarity and note the trade-off. The
gross-exposure accumulator is 64-bit for the same reason.
Honest simplification: with no exchange responses in v1 (no fills), we cap
**gross sent notional** rather than net position; a real deployment tracks
fills and resets daily via software.

### 2.4 Fixed-window rate limiting

A counter counts down `cfg_rate_window` cycles; within a window at most
`cfg_rate_limit` orders pass; rollover resets the budget. Fixed-window is a
few flops; its known artifact — up to 2× the rate across a window boundary —
is why token buckets exist. For an exchange throttle the fixed window is
what's typically enforced anyway. Only *passed* orders consume budget.

### 2.5 This block stalls; the strategy drops. Both are right.

`risk_gate` is a one-deep register stage: `s_ready = (output empty || being
drained)`. When the encoder stalls, the gate holds one order and stalls
upstream. Contrast block ⑥, which *drops* on backpressure. Same handshake,
opposite policies, both correct for their position: a decision already made
should not evaporate while the encoder finishes the previous message (the
gate holds it); but a *new* decision made against a stale market should never
be queued (the strategy drops it). Where an order may wait and where it must
not is a design axis interviewers probe.

## 3. Interface specification

| Port | Width | Dir | Description |
|---|---|---|---|
| `clk`, `rst_n` | 1 | in | Clock, async active-low reset |
| `kill_switch` | 1 | in | Level: block everything while high |
| `gap_detected` | 1 | in | Pulse from `md_decoder` |
| `gap_clear` | 1 | in | Pulse: clear the sticky gap-kill latch |
| `cfg_kill_on_gap` | 1 | in | Arm the gap→kill latch |
| `cfg_price_min/max` | 32 | in | Price band |
| `cfg_max_qty` | 32 | in | Per-order quantity cap |
| `cfg_max_notional` | 64 | in | Per-order value cap |
| `cfg_max_gross` | 64 | in | Cumulative sent-notional cap |
| `cfg_rate_limit` | 16 | in | Orders per window |
| `cfg_rate_window` | 32 | in | Window length (cycles, rollover every W+1) |
| `s_valid/ready`, `s_side/price/qty` | — | in/out | Orders from strategy |
| `m_valid/ready`, `m_side/price/qty` | — | out/in | Approved orders to encoder |
| `killed` | 1 | out | Live kill status (switch OR latch) |
| `gross_sent` | 64 | out | Cumulative approved notional |
| `cnt_pass` | 32 | out | Approved orders |
| `cnt_rej_kill/band/qty/notional/gross/rate` | 32 | out | Rejections by reason |

**Latency: 1 cycle** (input beat → `m_valid`). Rejected orders are consumed
and vanish — the strategy is not told (in deployment, software reads the
counters; the strategy must not couple to risk outcomes).

## 4. Test plan (`tb/tb_risk_gate.sv`)

Lockstep model mirrors the checks (reading the same `cfg_*` signals, so
tests can retune limits live); rate-limit timing is exercised with directed
bursts inside a guaranteed-fresh window (grey-box peek at `win_cnt`).

| # | Test | Proves |
|---|---|---|
| T1 | Clean order | passes intact, `gross_sent` accumulates |
| T2 | qty > max | `cnt_rej_qty` |
| T3 | legal qty × price > notional cap | `cnt_rej_notional` |
| T4 | Price below / above band | `cnt_rej_band` ×2 |
| T5 | Kill switch on / off | reject while high, pass after, `killed` tracks |
| T6 | Gap with `kill_on_gap=1` | sticky reject until `gap_clear` |
| T7 | Gap with `kill_on_gap=0` | no effect |
| T8 | Burst of 5, limit 3 | 3 pass, 2 `cnt_rej_rate`; fresh window passes again |
| T9 | Tight `cfg_max_gross` | passes until cumulative cap, then `cnt_rej_gross`, `gross_sent` exact |
| T10 | Killed AND oversized | counts kill only (priority) |
| T11 | Encoder backpressure | order held, upstream stalled, nothing lost |
| T12 | qty = 0 | rejected (qty) |
| T13 | 300-order random storm | delivered sequence + all 7 counters + gross == model |

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_risk_gate
gtkwave .\sim\tb_risk_gate.vcd
```

**What to watch in GTKWave:** fire T6 and watch `gap_killed` latch on the
`gap_detected` blip, orders bouncing off `killed`, then `gap_clear` re-opening
the path — the feed-integrity story from blocks ③/④ ending in an action.
In T8, `win_orders` climbing to the limit and `win_cnt` rolling the budget
back. `gross_sent` is a staircase that only ever climbs.
