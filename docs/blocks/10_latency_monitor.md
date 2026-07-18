# Block ⑩ — `latency_monitor` + `hft_top` : Integration & Tick-to-Trade

> **The finale.** `latency_monitor` timestamps both wires; `hft_top` wires
> all ten blocks into one machine. The top-level testbench sends real
> Ethernet frames in and checks byte-exact ETI session frames out — then
> reports the number this whole project exists to minimize.

---

## 1. Purpose

**Tick-to-trade**: first bit of market data in → first bit of your order
out. It is *the* figure of merit for an HFT system, and it must be measured
in hardware, at the wires — software timestamps would measure the reporting
path, not the trading path. The monitor:

- free-runs a cycle counter (`ts_now`);
- watches the **ingress** stream: on every frame's first byte (start-of-
  frame), latches `tick_ts`;
- watches the **egress** stream: on every frame's SOF, computes
  `ts_now − tick_ts` → `lat_last`, updates `lat_min`/`lat_max`, pulses
  `lat_valid`.

It is a **pure tap** — it consumes `valid/ready/last` of both streams and
drives nothing into the datapath. Measurement must never perturb the thing
measured.

**Honest limits (say these in the interview):** the monitor associates each
egress frame with the *latest* ingress SOF — correct when one tick causes
one order (our scenario), ambiguous under overlapping traffic; real firms
timestamp every packet at the MAC and correlate in software. Egress SOFs
before the first tick (the logon frame) are ignored via a `tick_seen` guard.

## 2. `hft_top` — the machine assembled

```
rx wire ─► eth_mac_rx ─► ipv4_udp_rx ─► md_decoder ─► order_book ─► strategy_engine
                                            │gap          ▲ flush        │ order
                                            ▼             │              ▼
                                     (gap_detected)───────┴──────► risk_gate
                                                                       │ approved
             tx wire ◄─ session_framer ◄─ eti_encoder ◄────────────────┘
                ▲                ▲
                └─ latency_monitor taps both wires ─┘
```

The one piece of *new* logic in the top is a wire: **`gap_detected` fans out
to `order_book.flush` and `risk_gate.gap_detected`**. That single net
completes the integrity story built across three blocks: a feed gap
simultaneously invalidates the book (strategy stands down on the next
update, re-seeds on recovery) and latches the kill switch (no order leaves
until a deliberate `gap_clear`). No block knows about the others; the policy
lives in the wiring.

## 3. What the integration test proves (`tb/tb_hft_top.sv`)

The TB plays exchange and wire: it builds **complete Ethernet frames**
(correct IPv4 checksums, UDP, EOBI packets with sequence numbers) and
byte-checks **complete session frames** (logon + framed NewOrderSingles with
running MsgSeqNum and ClOrdID) — every builder from the unit benches,
composed. The market scenario per trade:

1. **Establish** a book: bid `base−4`(50), ask `base+4`(40), ask `base+12`(30)
   → mid = `base`, strategy seeds its reference.
2. **Creep** (packet A): better bid `base+2` (+3 ticks, silent), delete ask
   `base+4` (+7, silent) — sub-threshold moves, book never crossed.
3. **Trigger** (packet B, alone — the tick): bid `base+8` → mid `base+10`,
   +10 ≥ jump 8 → BUY at ask `base+12`, qty min(50, 30) = 30 → an ETI frame
   leaves the machine, and the monitor prints the tick-to-trade.

| # | Test | Proves |
|---|---|---|
| T1 | `connect` | logon frame out, byte-exact |
| T2 | Book establishment | no egress; top-level BBO outputs correct |
| T3 | Creep + trigger tick | **first end-to-end trade**, frame byte-exact, latency sample vs TB's own mirror |
| T4 | Sequence gap → rebuild → trigger | killed: strategy fires, risk blocks, **no egress** |
| T5–T7 | Three gap→clear→rebuild→trigger rounds | full recovery loop ×3, orders flow again, 3 more latency samples |
| — | Audit | orders sent = risk passes = 4; kill-rejects = 1; gaps = 4; latency min/max/count; killed clear |

Every latency sample is cross-checked against an independent cycle-count
mirror in the TB — the monitor's number must match to the cycle.

## 4. Reading the number

At 100 MHz (10 ns/cycle), wire-SOF → wire-SOF for the trigger tick is
dominated by *receiving the frame itself* (~78 bytes = ~78 cycles — cut-
through means we decide while it arrives); decision → first order byte out
is ~15 cycles more. Expect **~95–110 cycles ≈ ~1 µs**. Production systems
at 10G/25G with wider datapaths and hardened MAC/TOE quote 50–500 *ns* —
same architecture, faster clock, wider bus. That scaling argument (64-bit @
156.25 MHz on the stretch list) is your resume's closing line.

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_hft_top
gtkwave .\sim\tb_hft_top.vcd
```

**What to watch in GTKWave — the money trace:** `rx_tvalid` (tick arriving),
then in cascade: `md_decoder` commands firing, `bid_price`/`ask_price`
stepping, the strategy's `ord_valid` blip, `risk_gate` passing it,
`tx_tvalid` starting the order frame *while the ingress frame is still
finishing* — cut-through end to end. `lat_last` updates with the cycle count
the moment the order's first byte hits the wire.
