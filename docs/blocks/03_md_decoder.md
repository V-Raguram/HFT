# Block ③ — `md_decoder` : EOBI-Style Market-Data Decoder

> **Position in pipeline:** third block. Receives the UDP payload stream (a
> market-data datagram) from `ipv4_udp_rx` (block ②) and emits **normalized
> book commands** to `order_book` (block ④). Introduces the shared package
> `hft_pkg` (block ⑤).

---

## 1. Purpose

Blocks ① and ② dealt with *transport* — getting the exchange's bytes to us.
This block speaks the exchange's actual language: a simplified **T7 EOBI**
(Enhanced Order Book Interface) datagram. Its jobs:

1. **Parse the packet header**: verify it, extract the **ApplSeqNum** sequence
   number, and detect **gaps** (lost datagrams — UDP makes no promises).
2. **Walk the messages**: each datagram carries 1..N binary messages, each
   self-describing via a `BodyLen` + `TemplateID` header. Decode the ones we
   know, **skip the ones we don't** (forward compatibility).
3. **Normalize**: convert protocol messages into a minimal command set the
   order book understands — `ADD qty @ price`, `REMOVE qty @ price`, `TRADE` —
   so block ④ never needs to know what wire protocol fed it. Swap BSE for
   another T7 exchange (Eurex, Xetra) and only *this* block changes.
4. **Contain damage**: truncated packets (block ②'s `tuser` abort), malformed
   messages, and sequence gaps must poison as little as possible — and must
   *signal* that the book may now be stale (`gap_detected`).

## 2. Technical knowledge you need

### 2.1 EOBI datagram anatomy (our realistic simplification)

```
| PacketHeader (16 B) | Message | Message | ... | Message |
                       └── each: BodyLen(2) TemplateID(2) body... ──┘
```

A datagram with *only* a PacketHeader is a **heartbeat** — T7 sends these so
you know the feed is alive during quiet moments.

Real EOBI TemplateIDs are used:

| TemplateID | Message | Our body |
|-----------|---------|----------|
| **13002** | PacketHeader | BodyLen(2) TID(2) ApplSeqNum(4) TransactTime(8) = 16 B |
| **13100** | OrderAdd | BodyLen(2) TID(2) SecurityID(4) Price(4) Qty(4) Side(1) Pad(3) = 20 B |
| **13101** | OrderModify | BodyLen(2) TID(2) SecurityID(4) PrevPrice(4) PrevQty(4) Price(4) Qty(4) Side(1) Pad(3) = 28 B |
| **13102** | OrderDelete | same layout as OrderAdd = 20 B |
| **13202** | ExecutionSummary (trade) | BodyLen(2) TID(2) SecurityID(4) LastPx(4) LastQty(4) AggressorSide(1) Pad(3) = 20 B |

Simplifications vs real EOBI, so you can say them out loud in an interview:
64-bit fields trimmed to 32, per-order timestamps/priorities dropped (we build
a *price-level* book, and EOBI delete/modify messages carry side+price+qty
precisely so level books don't need per-order state), executions simplified to
an informational trade print. Side encoding is EOBI's: `1 = Buy, 2 = Sell`.
Prices are integer "ticks" (real T7: int64 with 8 implied decimals).

### 2.2 Little-endian! The payload flips byte order

Every header so far (Ethernet, IPv4, UDP) was **big-endian** — network order.
EOBI is **little-endian**, because it's produced and consumed by x86 servers
and the exchange chose zero-copy struct layout over RFC tradition.

So the 32-bit price `0x000186A0` (100000) arrives on the wire as `A0 86 01 00`.
The hardware idiom for assembling it, one byte per cycle:

```systemverilog
field <= {s_tdata, field[31:8]};   // right-shift the new byte in from the top
```

After 4 bytes, the first (least-significant) byte has landed at `[7:0]`.
Compare block ①'s big-endian MAC matching, which indexed MSB-first. Getting
endianness wrong is *the* classic protocol-bringup bug — one glance at a
GTKWave trace of `price` assembling itself will vaccinate you.

### 2.3 Sequence numbers and gap detection

UDP multicast delivers *at most once* — a dropped packet is simply gone. Every
EOBI datagram carries `ApplSeqNum`, incrementing by 1. The decoder tracks
`expected = last + 1`; a mismatch means market data was lost and **your book
is no longer the market's book** — trading on it is how firms lose money in
milliseconds.

Real T7 offers retransmission services and snapshot recovery. Our policy
(simple, honest, documented): pulse `gap_detected`, count it, resynchronize to
the new sequence, keep decoding. Block ⑦ (risk) will let you halt trading on
gaps — the *deployment-grade* reaction, wired where it belongs.

### 2.4 Forward compatibility: skip what you don't know

Exchanges add message types routinely. Because every message self-describes
its length, an unknown `TemplateID` is skipped in `BodyLen − 4` byte-beats with
**zero disruption** to the rest of the packet. A parser that only handles
"messages I know" breaks on day one of an exchange upgrade; a parser that
walks `BodyLen` survives. (Guard: `BodyLen < 8` is structurally impossible in
EOBI and poisons the rest of the packet — we sink it and flag the packet bad.)

### 2.5 The normalized command bus

Output is no longer a byte stream — it's a parallel **command interface**
(valid/ready, same handshake philosophy):

```
cmd_op     ADD | REMOVE | TRADE
cmd_side   buy | sell
cmd_secid  which instrument
cmd_price  price ticks
cmd_qty    quantity
```

Two design points worth internalizing:

- **OrderModify expands to two commands** — `REMOVE(prev_price, prev_qty)`
  then `ADD(new_price, new_qty)` — because a modify can move an order across
  price levels. The decoder holds the second command in a one-deep pending
  slot and stalls the input until it drains: our first taste of a block that
  *generates more output than input* and must self-throttle.
- **Backpressure now originates here**: `s_tready` is deasserted while the
  command output is blocked. In the real world a FIFO upstream absorbs
  wire-rate bursts (you can't stall the wire); in our pipeline the TB models a
  stallable wire, and the FIFO is on the stretch-goal list.

### 2.6 Damage containment

Cut-through decoding means commands from early messages in a packet are
**already emitted** when a later byte reveals trouble. No takebacks — so the
rule is: emitted commands are always from *complete, well-formed messages*,
and any packet that ends badly (truncation/`tuser`, malformed structure)
fires `gap_detected`, telling downstream "book integrity no longer guaranteed
— recover." Partial messages never emit anything.

## 3. Interface specification

| Port | Width | Dir | Description |
|------|-------|-----|-------------|
| `clk`, `rst_n` | 1 | in | Clock, async active-low reset |
| `s_tdata/tvalid/tready/tlast` | 8/1/1/1 | in/out | UDP payload stream from block ② |
| `s_tuser` | 1 | in | Abort flag from block ② (with `tlast`) |
| `cmd_valid` | 1 | out | Command available |
| `cmd_ready` | 1 | in | Book accepts it this cycle |
| `cmd_op` | 2 | out | `OP_ADD` / `OP_REMOVE` / `OP_TRADE` (from `hft_pkg`) |
| `cmd_side` | 1 | out | `SIDE_BUY` / `SIDE_SELL` |
| `cmd_secid` | 32 | out | Instrument ID |
| `cmd_price` | 32 | out | Price ticks |
| `cmd_qty` | 32 | out | Quantity |
| `gap_detected` | 1 | out | 1-cycle pulse: sequence gap or bad packet — book may be stale |
| `cnt_pkts_ok` / `cnt_pkts_bad` | 32 | out | Packet outcomes |
| `cnt_msgs_dec` / `cnt_msgs_skip` | 32 | out | Messages decoded / skipped (unknown TID, bad side) |
| `cnt_seq_gaps` | 32 | out | Sequence discontinuities |

FSM: `ST_PH → ST_MSG_HDR → (ST_BODY | ST_SKIP) → ST_MSG_HDR …` + `ST_SINK`.
Latency: a command appears **one cycle** after its message's final byte.

## 4. Test plan (`tb/tb_md_decoder.sv`)

The TB builds byte-accurate little-endian EOBI packets, keeps a running
sequence number, pushes every expected command into a queue, and compares the
DUT's command stream against it. Random input gaps + ~75% `cmd_ready`
backpressure throughout.

| # | Stimulus | Expect |
|---|----------|--------|
| T1 | PH + OrderAdd | 1 ADD, fields exact (little-endian proven) |
| T2 | PH + Add(buy) + Delete(sell) + Trade | 3 commands, in order |
| T3 | PH + **Modify** | **2 commands**: REMOVE(prev), ADD(new) |
| T4 | Heartbeat (PH only) | no commands, packet ok |
| T5 | known + **unknown TID** + known | both knowns decoded, 1 skip, no error |
| T6 | **Sequence jump** | `gap_detected`, `cnt_seq_gaps`+1, packet still decodes |
| T7 | Truncation + `tuser` abort mid-message | earlier command emitted, partial one suppressed, packet bad |
| T8 | First message isn't a PacketHeader | packet bad, nothing emitted |
| T9 | Message with BodyLen < 8 | rest of packet sunk, packet bad |
| T10 | OrderAdd with Side = 5 | no command, counted as skip, packet ok |
| T11 | PH + Add + Modify + Delete, gaps + backpressure | 4 commands, order preserved |
| T12 | Truncated packet without `tuser` (mid-body `tlast`) | packet bad, no partial command |
| — | Audit | ok=8 bad=4 msgs=12 skip=2 gaps=1, gap pulses=5 |

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_md_decoder
gtkwave .\sim\tb_md_decoder.vcd
```

**What to watch in GTKWave:** during T1's body, `secid`/`price`/`qty`
assembling little-endian via the right-shift idiom (§2.2). During T3, one
message's final byte producing *two* command handshakes (`pend_valid` bridging
them, `s_tready` dipping while the pending slot drains). During T6,
`appl_seq` vs `exp_seq` disagreeing and the `gap_detected` blip. During T5,
`skip_rem` counting an unknown message into oblivion while the packet sails on.
