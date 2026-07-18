# ⚡ FPGA Tick-to-Trade Engine — BSE (BOLT Plus / T7) Model

A SystemVerilog **high-frequency-trading datapath** modeled on the Bombay Stock
Exchange's BOLT Plus platform (Deutsche Börse T7 architecture): raw Ethernet
bytes in → hardware order book → strategy trigger → SEBI-style risk checks →
binary exchange order out. Built block by block, every block with its own
deep-dive doc and self-checking testbench.

> Educational model — not connected to any live market. Protocols are realistic
> simplifications of T7's EOBI/ETI wire formats. All RTL is written in a
> synthesizable style.

**📈 Measured tick-to-trade: 88 cycles = 880 ns @ 100 MHz** (wire SOF → wire
SOF, end-to-end simulation, cut-through at every stage — the order's first
byte leaves while the triggering market-data frame is still arriving).

## 📐 Start here

- **[docs/DESIGN.md](docs/DESIGN.md)** — architecture, block diagram, BSE/T7
  background, conventions, roadmap
- **[docs/blocks/](docs/blocks/)** — one theory + spec document per block

## 🧱 Pipeline status

| # | Block | Role | Status |
|---|-------|------|--------|
| ① | `eth_mac_rx` | Ethernet II parse, MAC/EtherType filter, cut-through payload | ✅ 8/8 tests |
| ② | `ipv4_udp_rx` | IPv4/UDP parse + validate, multicast group + port filter, `tlast` regeneration | ✅ 12/12 tests |
| ③ | `md_decoder` | EOBI-style decoder: little-endian messages, seq-gap detection, normalized book commands | ✅ 12/12 tests |
| ④ | `order_book` | Top-N sorted price-level book, single-cycle updates, BBO + trade tape | ✅ 13/13 tests (incl. 1000-op random storm vs golden model) |
| ⑤ | `hft_pkg` | Shared types & constants | ✅ v1 (grows as needed) |
| ⑥ | `strategy_engine` | Mid-price momentum trigger: reference-snapshot window, spread/liquidity/cooldown gates | ✅ 13/13 tests (incl. 300-update random walk vs model) |
| ⑦ | `risk_gate` | SEBI-style pre-trade checks: band/qty/notional/gross/rate + sticky gap-kill switch | ✅ 13/13 tests (incl. 300-order storm vs model) |
| ⑧ | `eti_encoder` | ETI-style NewOrderSingle serializer (TID 10100, IOC limit, hardware ClOrdID) | ✅ 7/7 tests |
| ⑨ | `session_framer` | ETI session layer: logon, MsgSeqNum, heartbeats, 4-byte-peek cut-through framing | ✅ 9/9 tests |
| ⑩ | `latency_monitor` | Passive dual-wire tap: tick-to-trade last/min/max in cycles | ✅ |
| — | `hft_top` | **Full integration**: Ethernet frames in → ETI session frames out | ✅ 7/7 tests, 880 ns tick-to-trade |

## 🛠 Build & simulate

Requires [Icarus Verilog](http://iverilog.icarus.com/) 12+ and GTKWave.

```powershell
.\scripts\run.ps1 -Top tb_eth_mac_rx    # compile + run a block's testbench
gtkwave .\sim\tb_eth_mac_rx.vcd         # inspect the waveform
```

Every testbench is self-checking and prints a per-test `PASS`/`FAIL` verdict.
