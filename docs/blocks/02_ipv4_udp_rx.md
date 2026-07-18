# Block ② — `ipv4_udp_rx` : IPv4/UDP Parser & Feed Filter

> **Position in pipeline:** second block. Receives the Ethernet *payload* stream
> from `eth_mac_rx` (block ①) — which is an IPv4 packet — and delivers the UDP
> *payload* (the raw market-data datagram) to `md_decoder` (block ③).

---

## 1. Purpose

Exchange market data is published as **UDP datagrams to a multicast group**.
After block ① has stripped the Ethernet header, this block must — still
cut-through, byte by byte:

1. **Validate the IPv4 header**: version/IHL, not fragmented, protocol = UDP,
   and a correct **header checksum** (computed incrementally in hardware).
2. **Filter**: destination IP must be our subscribed multicast group, UDP
   destination port must be our feed's port.
3. **Find the real end of the data**: strip the 20 + 8 header bytes and forward
   exactly `UDP length − 8` payload bytes — **regenerating `tlast`**, because
   Ethernet's minimum-frame padding means the frame may be longer than the
   datagram inside it.
4. **Never lie to downstream**: if the packet is truncated mid-payload, flag it
   with an **abort sideband** (`m_tuser`) so block ③ can discard the partial
   message — the price of cut-through is that you've already forwarded bytes
   you can no longer take back.

## 2. Technical knowledge you need

### 2.1 The IPv4 header (20 bytes, no options)

| Offset | Field | Our rule |
|--------|-------|----------|
| 0 | Version (4) ∥ IHL (5) | must be `0x45` — IPv4, 20-byte header. Options (IHL>5) basically never appear on exchange feeds; we drop them (fast-path-only, like real HFT parsers) |
| 1 | DSCP/ECN | ignore |
| 2–3 | Total length | ignore (UDP has its own length — see §2.5) |
| 4–5 | Identification | ignore |
| 6–7 | Flags + fragment offset | **MF=0 and offset=0 required** (DF is fine). A fragmented datagram would need reassembly buffers — the antithesis of low latency. Exchanges keep datagrams under the MTU precisely so this never happens |
| 8 | TTL | ignore |
| 9 | Protocol | **must be 17 (UDP)** |
| 10–11 | Header checksum | **verified** — see §2.3 |
| 12–15 | Source IP | ignore (captured in waves) |
| 16–19 | Destination IP | **must equal our multicast group** |

### 2.2 IP multicast, and why the IP-level filter still matters

- Class D addresses `224.0.0.0 – 239.255.255.255` are multicast **groups**;
  exchange feeds typically live in the "admin-scoped" `239.0.0.0/8` range.
- Group → MAC mapping: the **low 23 bits** of the group IP are copied into MAC
  `01:00:5E:xx:xx:xx`. Our running example: group `239.1.2.3` ↔ MAC
  `01:00:5E:01:02:03` — exactly the MAC block ① accepts.
- **Interview nugget:** the mapping loses 5 bits, so **32 different group IPs
  share one MAC**. Block ①'s MAC filter is therefore *coarse*; this block's
  exact IP match is what truly selects the feed.

### 2.3 The Internet checksum — and how to compute it on a byte stream

The IP checksum is the **one's-complement of the one's-complement sum** of the
header taken as ten 16-bit big-endian words. The elegant verification property:
if you sum **all ten words including the checksum field itself**, a valid
header folds to `0xFFFF`.

Hardware version, one byte per cycle:

```
even offset (high byte of a word):  acc += {byte, 8'h00}
odd  offset (low  byte of a word):  acc += byte
```

Keep `acc` 20 bits wide (10 × 0xFFFF ≤ 0x9FFF6, never overflows), and at the
final header byte **fold twice**: `acc = acc[15:0] + acc[19:16]`, then add the
carry back in once more. Result must be `0xFFFF`. No division of the stream
into words, no second pass — the sum is simply *ready* the cycle the last
header byte arrives, which is also the cycle we make the accept/drop decision.

### 2.4 The UDP header (8 bytes) — and why market data is UDP at all

| Offset | Field | Our rule |
|--------|-------|----------|
| 0–1 | Source port | ignore |
| 2–3 | **Destination port** | must equal our configured feed port |
| 4–5 | **Length** (header + payload) | authoritative payload size = length − 8 |
| 6–7 | Checksum | skipped — optional in IPv4 (`0x0000` = "not computed", which feeds commonly use). Verifying it needs a pseudo-header plus the *entire payload*, i.e. a store-and-forward pass; real systems rely on the Ethernet FCS and protocol sequence numbers instead |

**Why UDP, not TCP?** Multicast is one-to-many (TCP can't), and TCP's
retransmission would make *everyone* wait for the slowest receiver.
Determinism wins: fire-and-forget datagrams with **sequence numbers**, plus a
separate recovery service for gaps — exactly how T7's EOBI works. Block ③ will
use those sequence numbers.

### 2.5 The padding trap: `tlast` is not the end of the data

An Ethernet frame's payload must be ≥ 46 bytes. A small datagram — say IP(20) +
UDP(8) + 4 payload bytes = 32 — gets **zero-padded to 46 by the sender's MAC**.
Those pad bytes arrive looking exactly like payload. If we forwarded until
`s_tlast`, block ③ would decode garbage zeros as market data.

Therefore: load a **countdown register** from the UDP length field and generate
our *own* `m_tlast` when it hits zero; any bytes after that are consumed and
discarded (`ST_PAD`). This "length field is the truth, frame end is not" rule
recurs in every layered protocol you will ever parse.

### 2.6 The abort sideband (`m_tuser`)

Block ①'s doc promised this: in cut-through processing, a packet can *go bad
after you've already forwarded part of it* (here: `s_tlast` arriving before the
countdown finishes — a truncated datagram). The fix is a 1-bit sideband,
asserted together with `m_tlast` on the final forwarded byte, meaning
**"packet ended, but don't trust it."** Downstream state machines roll back.
This is standard AXI-Stream `TUSER` practice in real packet pipelines.

### 2.7 One re-arm point instead of many

Block ①'s FSM reset its per-frame flags at every exit path (verbose!). This
block introduces a cleaner idiom: a single `if (s_tvalid && s_tready && s_tlast)`
block *after* the FSM `case` re-arms **all** per-packet state — in SystemVerilog,
when the same register is assigned twice in one `always_ff`, the **last
assignment wins**, so this override is race-free and lives in exactly one place.

## 3. Interface specification

### Ports

| Port | Width | Dir | Description |
|------|-------|-----|-------------|
| `clk`, `rst_n` | 1 | in | Clock, async active-low reset |
| `cfg_ip_daddr` | 32 | in | Subscribed multicast group (e.g. `239.1.2.3` = `32'hEF01_0203`); hold stable between packets |
| `cfg_udp_dport` | 16 | in | Feed's UDP destination port (e.g. `59500`, T7-style) |
| `s_tdata/tvalid/tready/tlast` | 8/1/1/1 | in/out | IPv4 packet bytes from block ① |
| `m_tdata/tvalid/tready/tlast` | 8/1/1/1 | out/in | UDP payload bytes to block ③ |
| `m_tuser` | 1 | out | **Abort** — asserted with `m_tlast` when the datagram was truncated |
| `cnt_pkts_ok` | 32 | out | Cleanly delivered datagrams |
| `cnt_pkts_drop` | 32 | out | Filtered/malformed packets (nothing forwarded) |
| `cnt_pkts_err` | 32 | out | Truncated datagrams (partial data forwarded, then aborted) |

**Latency: 0 cycles** through the payload path; the 28 header bytes are
protocol cost. FSM: `ST_IP → ST_UDP → ST_PAYLOAD → ST_PAD` (+ `ST_DISCARD`).

## 4. Test plan (`tb/tb_ipv4_udp_rx.sv`)

Random `tvalid` gaps and ~75% `m_tready` backpressure run throughout. The TB
builds real IPv4/UDP packets — including computing correct checksums — so the
DUT is verified against honestly-constructed wire data.

| # | Stimulus | Expect |
|---|----------|--------|
| T1 | Good packet, 16 B payload, no padding | payload out, clean `tlast`, ok+1 |
| T2 | **4 B payload padded to min-frame (46 B)** | exactly 4 bytes out — padding invisible |
| T3 | Wrong destination IP (same MAC class!) | drop |
| T4 | Wrong UDP port | drop |
| T5 | Protocol = TCP (6) | drop |
| T6 | Fragmented (MF set) | drop |
| T7 | Corrupted IP checksum | drop |
| T8 | **Truncated: UDP claims 32 B, frame cut at 20** | 20 bytes out, last has `tlast`+`tuser`, err+1 |
| T9 | Empty datagram (UDP length = 8) | drop |
| T10 | Runt (frame dies inside IP header) | drop |
| T11 | Good packet, gapped input + backpressure | payload intact |
| T12 | IHL = 6 (header options) | drop |
| — | Counter audit | ok=3, err=1, drop=8 |

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_ipv4_udp_rx
gtkwave .\sim\tb_ipv4_udp_rx.vcd
```

**What to watch in GTKWave:** `state`, `csum_acc` climbing during `ST_IP` (T1);
`pay_rem` counting down in `ST_PAYLOAD` and `m_tlast` firing while `s_tlast` is
still bytes away (T2 — the padding trap defeated); `m_tuser` popping on T8's
final byte. For T3, watch `ip_dst_match` die on the first wrong IP byte while
the checksum still verifies — filtering and validation are independent.
