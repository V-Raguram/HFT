# Block ⑥ — `strategy_engine` : Momentum Trigger

> **Position in pipeline:** fifth block built, sixth in the architecture.
> Watches the Best Bid/Offer published by `order_book` (block ④) and emits
> **order decisions** (side, price, qty) to `risk_gate` (block ⑦).

---

## 1. Purpose

Everything before this block *observes* the market; this block *decides*.
Version 1 implements a classic FPGA-friendly signal — **mid-price momentum**:

> If the mid-price has moved at least `JUMP` ticks away from where it was a
> moment ago, the market is running — join it before software participants
> have even received the packet.

The "decision" is deliberately simple. In real HFT the heavy alpha research
lives in software; what goes on the FPGA is a *fast, robust, parameterized*
reaction rule whose thresholds software tunes at runtime. That division of
labor is itself the authentic part.

## 2. Technical knowledge you need

### 2.1 Mid-price, spread, and the cost of crossing

```
mid    = (best_bid + best_ask) / 2      the market's "fair price" proxy
spread = best_ask − best_bid            what crossing costs you
```

Our orders are **marketable limit orders**: a BUY is priced *at the ask*
(a SELL at the bid) — it crosses the spread and executes immediately against
displayed liquidity. Aggression costs the spread, which is why the strategy
refuses to fire when the spread is wide (§2.3).

### 2.2 Jump vs drift: the reference-snapshot scheme

"Momentum" needs a *reference* to measure movement against. Ours:

- `ref` = the mid-price as it was **at most `REF_PERIOD` BBO-updates ago**
  (a counter re-snapshots `ref = mid` every `REF_PERIOD` updates).
- Trigger: `|mid − ref| ≥ JUMP` → momentum in that direction.
- On any trigger (fired *or* gate-blocked-and-later-fired), and on every
  snapshot, the window restarts.

Why not compare against the previous update only? A jump split across two
updates (+4, +4) would be invisible. Why not an all-time reference? A market
*drifting* 1 tick per update would eventually "jump" — false signal. The
periodic snapshot keeps a bounded window: fast moves inside the window fire,
slow drift is re-absorbed every `REF_PERIOD` updates. Test T9 proves the
discrimination.

### 2.3 The gates (microstructure sanity checks)

A raw trigger must pass ALL of these to become an order:

| Gate | Config | Why |
|---|---|---|
| Enabled | `strat_en` | Master on/off (software's hand on the tiller) |
| Tight spread | `spread ≤ cfg_max_spread` | Wide spread = illiquid/volatile; crossing is expensive |
| Real liquidity | touch qty `≥ cfg_min_qty` | Don't chase a 1-share phantom quote |
| Cooldown over | `cfg_cooldown` cycles since last fire | Self-throttle: one decision per burst, not a machine-gun |

A trigger blocked by a gate is **suppressed** (`cnt_supp`) — the state
machine still advances honestly. Order qty is
`min(cfg_order_qty, touch qty)`: never demand more than the market displays.

### 2.4 Event-driven evaluation — no stale signals

The trigger is evaluated **only on `bbo_update` pulses**, i.e. exactly when
the market changes. Evaluating continuously would let a signal computed from
old data fire later (e.g. the cycle a cooldown expires) — trading on
information that is microseconds stale is precisely what this machine exists
to avoid. Event-driven logic also makes the block fully deterministic per
update sequence, which is what lets the testbench model it exactly.

### 2.5 Stand down when the book lies

`bbo_ok = bid_valid && ask_valid && bid < ask`. Anything else — one-sided
book, flushed book (feed gap!), locked (`bid == ask`) or crossed (`bid > ask`)
book — clears the reference. On recovery the strategy **re-seeds** from the
first good BBO: a huge "move" spanning a data gap is not momentum, it's
missing information (test T10).

### 2.6 Drop, never stall

The order output has valid/ready, but a strategy cannot stall the market: if
a new trigger fires while the previous order is still waiting for the risk
gate, the new one is **dropped and counted** (`cnt_drop`), not queued. Stale
intents are worthless — and a nonzero `cnt_drop` tells you the downstream
path is too slow. (Contrast with block ③, which *can* stall its input
because a FIFO can absorb a network burst; you can't FIFO the future.)

## 3. Interface specification

| Port | Width | Dir | Description |
|---|---|---|---|
| `clk`, `rst_n` | 1 | in | Clock, async active-low reset |
| `strat_en` | 1 | in | Master enable |
| `cfg_jump_ticks` | 16 | in | Trigger threshold (mid-move in ticks) |
| `cfg_max_spread` | 16 | in | Spread gate |
| `cfg_min_qty` | 32 | in | Touch-liquidity gate |
| `cfg_order_qty` | 32 | in | Order clip (capped by touch qty) |
| `cfg_ref_period` | 8 | in | BBO-updates per reference snapshot (0/1 ⇒ every update) |
| `cfg_cooldown` | 16 | in | Min cycles between fires |
| `bid_valid/bid_price/bid_qty` | 1/32/32 | in | From order_book |
| `ask_valid/ask_price/ask_qty` | 1/32/32 | in | From order_book |
| `bbo_update` | 1 | in | Evaluation strobe (1-cycle pulse) |
| `ord_valid/ord_ready` | 1 | out/in | Order handshake to risk_gate |
| `ord_side` | 1 | out | `SIDE_BUY`/`SIDE_SELL` |
| `ord_price` | 32 | out | Touch price (ask for BUY, bid for SELL) |
| `ord_qty` | 32 | out | `min(cfg_order_qty, touch qty)` |
| `cnt_orders/supp/drop` | 32 | out | Fired / gate-suppressed / output-dropped |

**Latency:** `bbo_update` pulse → `ord_valid` = **1 cycle.**
Strategy state (reference, cooldown) advances on a fire even if the order is
dropped downstream — the decision was made; delivery is a separate concern.

## 4. Test plan (`tb/tb_strategy_engine.sv`)

Directed tests share a behavioral model of §2.2–§2.5 (driven in lockstep,
auto-generating expected orders); cooldown and backpressure tests manage
expectations manually, then **resync** DUT and model by driving an invalid
BBO (both re-seed — the stand-down rule doubles as a test tool).

| # | Test | Proves |
|---|---|---|
| T1 | Seed, then jump up | BUY at ask, qty capped, fields exact |
| T2 | Jump down | SELL at bid |
| T3 | Sub-threshold move | no order |
| T4 | Jump with wide spread | suppressed (`cnt_supp`) |
| T5 | Jump with thin touch qty | suppressed |
| T6 | Two jumps inside cooldown, third after | fire / suppress / fire |
| T7 | `strat_en=0` then re-enabled | suppress, then fire |
| T8 | Post-fire re-arm | wiggle around new ref silent; fresh jump fires |
| T9 | **Slow drift vs jump** | drift never fires; real jump does |
| T10 | Book invalid during a big move | no phantom fire on recovery (re-seed) |
| T11 | Thin ask caps order qty | `ord_qty = touch qty` |
| T12 | Backpressure: 2nd trigger while 1st pending | `cnt_drop`, first order delivered intact |
| T13 | 300-update random walk vs model | order sequence + counters exact |

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_strategy_engine
gtkwave .\sim\tb_strategy_engine.vcd
```

**What to watch in GTKWave:** `mid` vs `ref_price` — momentum is literally
the vertical distance between those two traces. On T9 you'll see `ref_price`
stair-stepping after `mid` (drift absorbed), then `mid` snapping away and
`ord_valid` firing. `cooldown` draining during T6 shows the throttle.
