# Block ⑧ — `eti_encoder` : ETI-Style Order Serializer

> **Position in pipeline:** first block of the TX path. Takes approved orders
> from `risk_gate` (block ⑦) and serializes them into ETI-style
> **NewOrderSingle** byte streams for `session_framer` (block ⑨).

---

## 1. Purpose

The RX path turned wire bytes into meaning; from here we turn meaning back
into wire bytes. This block converts one approved order (side, price, qty)
into a **complete, byte-exact ETI-style NewOrderSingle message**, stamped
with a unique, hardware-assigned client order ID. One message streams at one
byte per cycle; the next order waits at the handshake (block ⑦'s register
stage holds it — the layering from last block paying off).

## 2. Technical knowledge you need

### 2.1 ETI vs EOBI — same family, different headers

**ETI** (Enhanced Trading Interface) is T7's *order entry* protocol:
session-oriented, point-to-point over **TCP**, request/response — a different
animal from EOBI's fire-and-forget multicast. Same little-endian binary
convention, but note the header difference (a real detail):

| | EOBI (market data, block ③) | ETI (orders, this block) |
|---|---|---|
| BodyLen | uint16 | **uint32** |
| TemplateID | uint16 | uint16 (+2 pad bytes) |
| Header size | 4 bytes | **8 bytes** |

### 2.2 Our simplified NewOrderSingle (TemplateID **10100** — the real one)

32 bytes, all little-endian, 4-byte aligned fields (trimmed from the real
message's dozens of fields; the ones kept are the ones that matter):

| Offset | Field | Value |
|---|---|---|
| 0–3 | BodyLen (u32) | 32 |
| 4–5 | TemplateID (u16) | 10100 |
| 6–7 | Pad | 0 |
| 8–15 | **ClOrdID** (u64) | hardware counter, unique per order |
| 16–19 | SecurityID (u32) | `cfg_secid` |
| 20–23 | Price (u32) | from the order |
| 24–27 | OrderQty (u32) | from the order |
| 28 | Side (u8) | 1 = Buy, 2 = Sell |
| 29 | OrdType (u8) | 2 = **Limit** |
| 30 | TimeInForce (u8) | 3 = **IOC** |
| 31 | Pad | 0 |

**Why IOC?** Immediate-or-Cancel: execute whatever crosses right now, cancel
the rest. Our strategy's orders are momentum takes — if the liquidity is gone
by arrival, the order must die, not rest in the book as a stale quote we'd
then have to manage. Aggressive HFT overwhelmingly ships IOC.

**Why does hardware assign ClOrdID?** Every order needs a unique ID for the
audit trail and for matching exchange responses (fills, rejects) back to
intents — and the FPGA is the only place that sees every order at the moment
it exists. A 64-bit counter never wraps in a lifetime of trading.

### 2.3 The serialization idiom — the decoder's mirror

Block ③ assembled fields byte-by-byte with `field <= {byte, field[31:8]}`.
The encoder is the exact inverse, and it's two lines:

```systemverilog
msg_flat <= {pad, tif, ordtype, side, qty, price, secid, clordid,
             pad16, tid, bodylen};              // latch once, 256 bits
assign m_tdata = msg_flat[8*cnt +: 8];          // mux one byte per cycle
```

Concatenation places each field's LSB at the low end of its slot; emitting
byte 0, 1, 2… walks low-to-high through the vector — so **little-endian
falls out of the bit ordering for free**. No shifting, no per-field cases:
one 256-bit register and an indexed part-select. When you can make the data
layout do the work, the logic disappears — that's the design lesson here.

### 2.4 One message at a time

`s_ready` is high only when idle: a new order arriving mid-stream waits in
`risk_gate`'s output register (which stalls its own upstream, which is why
the *strategy* is the one that drops). Nothing in the TX path ever
interleaves or tears a message. Throughput: 32 bytes + 1 latch cycle per
order — far beyond anything the strategy's cooldown lets through.

## 3. Interface specification

| Port | Width | Dir | Description |
|---|---|---|---|
| `clk`, `rst_n` | 1 | in | Clock, async active-low reset |
| `cfg_secid` | 32 | in | Instrument stamped into every order |
| `s_valid/ready` | 1 | in/out | Order handshake from risk_gate |
| `s_side` | 1 | in | `SIDE_BUY`/`SIDE_SELL` |
| `s_price`, `s_qty` | 32 | in | Order fields |
| `m_tdata/tvalid/tready/tlast` | 8/1/1/1 | out/in | Message byte stream to session_framer |
| `cnt_sent` | 32 | out | Completed messages |
| `last_clordid` | 64 | out | Most recently assigned ClOrdID |

**Latency:** accept → first byte valid = **1 cycle**; 32 bytes follow
back-to-back (modulo downstream `tready`).

## 4. Test plan (`tb/tb_eti_encoder.sv`)

The TB builds each expected 32-byte image independently (its own
little-endian writer, same style as block ③'s packet builder) and compares
the emitted stream byte-for-byte, `tlast` included.

| # | Test | Proves |
|---|---|---|
| T1 | Single BUY order | all 32 bytes exact: header, ClOrdID=1, fields, enums |
| T2 | Three orders | ClOrdID increments 1→2→3 on the wire |
| T3 | Second order offered mid-stream | `s_ready` gates it; both messages intact, no tearing |
| T4 | Heavy backpressure (~30% `tready`) | stream unbroken, data held stable |
| T5 | SELL order | side byte = 2 |
| T6 | Extreme field values (0, all-FF) | byte extraction exact at the edges |
| T7 | 50-order random storm | full stream vs expected queue, counters + `last_clordid` audit |

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_eti_encoder
gtkwave .\sim\tb_eti_encoder.vcd
```

**What to watch in GTKWave:** `msg_flat` latching once per order, then
`cnt` sweeping 0→31 while `m_tdata` walks the message — you can literally
read the ClOrdID counting up across messages at offsets 8–15. During T4,
watch `m_tdata` freeze rock-solid whenever `m_tready` drops: handshake
rule 2 in action on the producer side.
