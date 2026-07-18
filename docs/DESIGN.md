# ⚡ FPGA Tick-to-Trade Engine — BSE (BOLT Plus / T7) Model

A SystemVerilog implementation of a **high-frequency-trading datapath** modeled on the
**Bombay Stock Exchange's BOLT Plus** platform (which is built on Deutsche Börse's **T7**
architecture). The design receives simulated exchange market data as raw Ethernet bytes,
builds a live order book in hardware, runs a trading strategy, applies SEBI-style
pre-trade risk checks, and emits a binary exchange order — all in a deterministic,
cycle-counted pipeline.

> **Honest scope:** this is an educational model. It is **not connected to any real
> exchange**; the protocols are *realistic simplifications* of T7's EOBI (market data)
> and ETI (order entry) wire formats — same message flow, same field concepts, trimmed
> fields. Everything is written in **synthesizable RTL style**, so it can later be run
> through Vivado/Quartus for real resource and timing numbers.

---

## 1. Why FPGAs for HFT?

| | Software (CPU) | FPGA |
|---|---|---|
| Tick-to-trade latency | ~1–10 µs (best case) | **~50–500 ns** |
| Jitter | OS scheduling, caches, interrupts | Deterministic, cycle-exact |
| Network stack | Kernel or kernel-bypass (DPDK) | Parsed **in the wire path** |
| Where it runs | Server in colocation rack | NIC-form-factor card, same rack |

The core trick: an FPGA doesn't *receive then process* a packet — it **processes the
packet while it is still arriving** (cut-through processing). By the time the last
byte of a market-data packet lands, the outgoing order can already be leaving.

**Tick-to-trade** = time from the first bit of a market-data packet arriving to the
first bit of your order leaving. It is *the* metric of this project, and block ⑩
measures it in clock cycles.

## 2. The BSE / BOLT Plus / T7 context

- **BSE** (Bombay Stock Exchange) migrated to **BOLT Plus** in 2014 — a trading
  platform powered by **Deutsche Börse Group's T7** matching engine technology.
  BSE advertises median response times in the low tens of microseconds.
- T7 exposes two interfaces we model:
  - **EOBI** (Enhanced Order Book Interface) — un-netted, binary, **UDP multicast**
    market data. Every order add/modify/delete is broadcast. This is what HFT firms
    parse in FPGAs. → our **RX path**.
  - **ETI** (Enhanced Trading Interface) — binary, session-oriented (TCP) order
    entry protocol. → our **TX path**.
- **SEBI** (India's market regulator) mandates **pre-trade risk controls** on every
  order (price bands, quantity limits, order-rate throttles, kill switch). Real
  Indian HFT deployments implement these in the hardware path — our block ⑦.
- HFT firms **colocate** servers/FPGAs in the exchange's data center and subscribe
  to multicast feeds — which is why our Ethernet block filters *multicast* MAC
  addresses, not just its own.

## 3. Architecture

### Block diagram

```mermaid
flowchart LR
    WIRE_IN([simulated wire<br/>market data bytes]) --> A

    subgraph RX["📥 RX path — market data ingest"]
        A["① eth_mac_rx<br/>Ethernet II parser + MAC filter"]
        B["② ipv4_udp_rx<br/>IP/UDP parser, multicast filter"]
        C["③ md_decoder<br/>EOBI-style message decoder"]
        A --> B --> C
    end

    subgraph BOOK["📖 Book + decision"]
        D["④ order_book<br/>price-level book → BBO"]
        E["⑥ strategy_engine<br/>threshold / momentum trigger"]
        F["⑦ risk_gate<br/>SEBI-style pre-trade checks"]
        C --> D -->|BBO updates| E --> F
    end

    subgraph TX["📤 TX path — order egress"]
        G["⑧ eti_encoder<br/>ETI-style NewOrderSingle builder"]
        H["⑨ session_framer<br/>session header + sequence numbers"]
        F --> G --> H
    end

    H --> WIRE_OUT([simulated wire<br/>order bytes])

    L["⑩ latency_monitor<br/>tick-to-trade cycle counter"]
    L -.timestamps.-> A
    L -.timestamps.-> H

    P["⑤ hft_pkg<br/>shared types, constants,<br/>stream conventions"]
    P -.used by all.-> BOOK
```

ASCII fallback (same thing):

```
 market data in (simulated wire)                            order out
      │                                                          ▲
      ▼                                                          │
 ① eth_mac_rx ──► ② ipv4_udp_rx ──► ③ md_decoder          ⑨ session_framer
   Ethernet parse    IP/UDP parse      EOBI-style decode         ▲
   + MAC filter      + mcast filter    (Add/Mod/Del/Trade)       │
                                            │              ⑧ eti_encoder
                                            ▼                    ▲
                                       ④ order_book              │
                                         price levels → BBO      │
                                            │              ⑦ risk_gate
                                            ▼                    ▲
                                       ⑥ strategy_engine ────────┘
                                         threshold trigger

 ⑤ hft_pkg — shared types/constants        ⑩ latency_monitor — tick-to-trade timer
```

### The blocks, in build order

| # | Module | One-liner | Status |
|---|--------|-----------|--------|
| ① | `eth_mac_rx` | Parse Ethernet II frames, filter by MAC + EtherType, strip header, stream payload | ✅ |
| ② | `ipv4_udp_rx` | Parse IPv4 + UDP headers, filter multicast group/port, stream UDP payload | ✅ |
| ③ | `md_decoder` | Decode EOBI-style binary messages into normalized book-update commands | ✅ |
| ④ | `order_book` | Maintain bid/ask price levels, output Best Bid/Offer (BBO) on every change | ✅ |
| ⑤ | `hft_pkg` | Shared package: message constants, command opcodes | ✅ v1 (grows as needed) |
| ⑥ | `strategy_engine` | Configurable threshold/momentum trigger → order decision (side, price, qty) | ✅ |
| ⑦ | `risk_gate` | Max qty / max notional / order-rate limit / kill switch, else order blocked | ✅ |
| ⑧ | `eti_encoder` | Serialize order decision into ETI-style NewOrderSingle bytes | ✅ |
| ⑨ | `session_framer` | Prepend session header, maintain sequence numbers | ✅ |
| ⑩ | `latency_monitor` | Timestamp packet-in vs order-out, report tick-to-trade in cycles | ✅ |

Each block gets: a knowledge doc in `docs/blocks/`, RTL in `rtl/`, and a
self-checking testbench in `tb/`.

## 4. Design conventions (read once, apply everywhere)

### 4.1 Streaming handshake

Every block connects with the same AXI-Stream-inspired byte interface:

| Signal | Dir (producer) | Meaning |
|--------|----------------|---------|
| `tdata[7:0]` | out | One byte of the stream |
| `tvalid` | out | `tdata`/`tlast` are valid this cycle |
| `tready` | in | Consumer accepts the byte this cycle |
| `tlast` | out | This byte is the final byte of the packet |
| `tuser` | out | *(optional sideband)* **abort** — asserted with `tlast` when the packet turned out bad after bytes were already forwarded (cut-through has no takebacks); consumers roll back |

**Rules** (these are the real AXI-Stream rules):
1. A byte transfers on a rising clock edge where `tvalid && tready` are both high.
2. Once `tvalid` is asserted, the producer must **hold `tdata`/`tlast` stable** until
   the byte is accepted (`tready` high). No takebacks.
3. `tvalid` must **not** wait for `tready` (deadlock otherwise). `tready` *may* wait
   for `tvalid`.

### 4.2 RTL style (synthesizable subset, Icarus-friendly)

- One clock (`clk`, 100 MHz in sim), asynchronous active-low reset (`rst_n`).
- `always_ff` for registers, `always_comb` for combinational logic, `logic` everywhere.
- No `#delays`, no `initial` blocks, no classes/dynamic types **in RTL** (testbenches may).
- FSMs: `typedef enum logic [..]` states, registered outputs where it matters.
- Network byte order (**big-endian**) on all wire formats — bytes arrive MSB-first.

## 5. Tool flow (your machine)

Installed: **Icarus Verilog 12.0** (`C:\iverilog\bin`) + **GTKWave**.

```powershell
# compile + run one block's testbench (script does this for you)
.\scripts\run.ps1 -Top tb_eth_mac_rx

# view the waves it produced
gtkwave .\sim\tb_eth_mac_rx.vcd
```

Under the hood: `iverilog -g2012 -o sim\<tb>.vvp rtl\*.sv tb\<tb>.sv` then `vvp`.
Every testbench is **self-checking** — it prints `PASS`/`FAIL` per test and a final
verdict, so GTKWave is for *understanding*, not for eyeballing correctness.

## 6. Repository layout

```
HTF_vscode/
├── docs/
│   ├── DESIGN.md            ← this file
│   └── blocks/              ← one deep-dive doc per block
│       └── 01_eth_mac_rx.md
├── rtl/                     ← synthesizable design files
│   └── eth_mac_rx.sv
├── tb/                      ← testbenches (simulation-only code allowed)
│   └── tb_eth_mac_rx.sv
├── scripts/
│   └── run.ps1              ← compile + simulate helper
└── sim/                     ← generated: .vvp builds and .vcd waves (safe to delete)
```

## 7. Roadmap / stretch goals

After the ten blocks work end-to-end in the top-level testbench:

- [x] Top-level integration `hft_top` + full tick-to-trade demo waveform
      — **measured 88 cycles (880 ns) @ 100 MHz**, wire SOF → wire SOF
- [ ] Synthesize with Vivado (free WebPACK) → quote LUT/FF/BRAM usage and Fmax on resume
- [ ] Widen the datapath to 64-bit @ 156.25 MHz (real 10GbE MAC interface)
- [ ] FCS (CRC-32) checking in `eth_mac_rx`
- [ ] Market-making quoter as a second pluggable strategy

## 8. Glossary

| Term | Meaning |
|------|---------|
| **BBO** | Best Bid and Offer — highest buy price + lowest sell price in the book |
| **Tick** | An incoming market-data update |
| **Tick-to-trade** | Latency from tick arriving to order leaving |
| **Cut-through** | Processing a packet while it is still arriving (vs store-and-forward) |
| **EOBI / ETI** | T7's binary market-data / order-entry protocols |
| **Colocation** | Renting rack space inside the exchange's own data center |
| **Kill switch** | Hardware input that instantly blocks all outgoing orders |
