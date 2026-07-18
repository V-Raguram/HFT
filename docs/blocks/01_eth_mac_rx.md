# Block ① — `eth_mac_rx` : Ethernet Frame Parser & MAC Filter

> **Position in pipeline:** first block. Raw bytes from the "wire" enter here;
> only the payloads of frames we care about leave, headed to `ipv4_udp_rx` (block ②).

---

## 1. Purpose

The exchange's market-data feed arrives as **Ethernet frames**. Before anything
trading-related can happen, the hardware must answer three questions **per frame,
at wire speed, without buffering the frame first**:

1. **Is this frame addressed to me?** (destination MAC filter — including
   *multicast*, because exchange feeds are multicast)
2. **Does it carry IPv4?** (EtherType filter — market data rides UDP/IPv4)
3. **Where does the payload start?** (strip the 14-byte header, forward the rest)

Frames that fail any check are consumed and discarded silently; frames that pass
have their payload streamed out **cut-through** — each byte is forwarded the same
cycle it arrives, adding zero latency. This is exactly why FPGAs win in HFT: a
software stack would DMA the whole packet to RAM first.

## 2. Technical knowledge you need

### 2.1 Anatomy of an Ethernet II frame

What actually travels on the wire:

```
| Preamble+SFD | Dest MAC | Src MAC | EtherType |   Payload    |  FCS  |
|   8 bytes    | 6 bytes  | 6 bytes |  2 bytes  | 46–1500 B    | 4 B   |
       ▲       └───────── we parse these 14 bytes ─────────┘       ▲
   PHY eats this                                              MAC hard-IP
   before we see it                                           checks this
```

- **Preamble/SFD** (`55 55 ... D5`): a sync pattern. The PHY chip consumes it;
  RTL never sees it. We start at the first Dest-MAC byte.
- **Dest/Src MAC**: 48-bit hardware addresses, transmitted **MSB first**
  (network byte order — this matters when you index bits in SV).
- **EtherType**: what protocol the payload is. `0x0800` = IPv4 (our case),
  `0x0806` = ARP, `0x86DD` = IPv6. Values ≤ 1500 would instead mean a length
  (legacy 802.3 frames) — exchange feeds use Ethernet II, so we ignore that case.
- **FCS**: a CRC-32 over the frame. In real designs the vendor **MAC hard-IP**
  verifies/strips it and flags bad frames; we model that boundary and skip CRC
  (listed as a stretch goal in DESIGN.md).

### 2.2 MAC addresses: unicast, broadcast, multicast

The **first transmitted byte's LSB** decides unicast (0) vs group (1):

| Kind | Pattern | Why we care |
|------|---------|-------------|
| Unicast | e.g. `02:00:00:AB:CD:01` | Frames sent directly to our NIC (session traffic) |
| Broadcast | `FF:FF:FF:FF:FF:FF` | ARP etc. — we accept, layer above decides |
| **IPv4 Multicast** | `01:00:5E:xx:xx:xx` | **Exchange market data!** IPv4 multicast groups map to MACs starting `01:00:5E` (low 23 bits of the group IP copied into the MAC) |

An HFT NIC subscribes to the exchange's multicast group, so our filter accepts:
our own MAC, broadcast, anything starting `01:00:5E`, or everything if
`promisc_en` (promiscuous mode, like Wireshark) is set.

### 2.3 The streaming handshake (used by every block)

See DESIGN.md §4.1 for the full rules. Short version: a byte moves on a clock
edge where `tvalid && tready`; the producer must hold data steady while stalled;
`tlast` marks the final byte of a frame. Internalize this — you will use it in
all nine remaining blocks, and it *is* AXI-Stream, which interviewers know.

### 2.4 Cut-through vs store-and-forward

- **Store-and-forward**: buffer the whole frame, validate, then process.
  Latency = full frame time (a 500-byte frame at 1 Gbps ≈ 4 µs — an eternity).
- **Cut-through** (us): decide *while the header flies past*. By byte 14 we know
  accept/drop; payload bytes then flow straight through combinationally.
  Trade-off: if the frame turns out bad at the end (bad FCS), downstream must be
  able to abort — real designs carry an "abort" flag on `tlast`. Ours trusts the
  MAC-IP boundary instead.

### 2.5 The FSM pattern for header parsing

Header parsing is a textbook **finite state machine walking a byte counter**:

```
        6 bytes         6 bytes         2 bytes
IDLE ──► ST_DST ──────► ST_SRC ──────► ST_TYPE ──┬─ accept ──► ST_PAYLOAD ─┐
 ▲       (compare        (skip)         (capture) └─ reject ──► ST_DROP    │ tlast
 └─────────────────────────────────────────────────────────────────────────┘
```

Key trick: we **don't store the 6 dest-MAC bytes and compare at the end**.
Instead we keep three 1-bit `match_*` flags that start at 1 and get cleared the
moment an arriving byte mismatches that pattern. Constant work per byte, three
flip-flops instead of a 48-bit register + comparator. This "running comparison"
idiom reappears in every parser we build.

Corner cases the FSM must survive (all tested):
- **Runt frame** — `tlast` arrives mid-header → count a drop, rearm cleanly.
- **Header-only frame** — `tlast` on the 14th byte (no payload) → drop.
- **Back-to-back frames** — next frame's first byte may arrive the very next cycle.
- **Backpressure during payload** — downstream stalls (`m_tready=0`); we must
  stall the wire model too (in real life you *can't* stall the wire — a FIFO
  absorbs it; block ② onward will show where that goes).

## 3. Interface specification

### Parameters

| Parameter | Default | Meaning |
|-----------|---------|---------|
| `LOCAL_MAC` | `48'h02_00_00_AB_CD_01` | Our NIC's unicast MAC (`02:...` = locally administered, i.e. made-up-but-legal) |

### Ports

| Port | Width | Dir | Description |
|------|-------|-----|-------------|
| `clk`, `rst_n` | 1 | in | Clock, async active-low reset |
| `promisc_en` | 1 | in | Accept every MAC (debug/capture mode) |
| `s_tdata` | 8 | in | Frame byte stream from PHY/MAC model |
| `s_tvalid` | 1 | in | ↑ valid |
| `s_tready` | 1 | out | ↑ ready (only stalls during payload backpressure) |
| `s_tlast` | 1 | in | Final byte of frame |
| `m_tdata` | 8 | out | **Payload-only** byte stream (header stripped) |
| `m_tvalid` | 1 | out | ↑ valid |
| `m_tready` | 1 | in | ↑ ready from block ② |
| `m_tlast` | 1 | out | Final payload byte |
| `cnt_frames_ok` | 32 | out | Accepted-frame counter (debug/status) |
| `cnt_frames_drop` | 32 | out | Dropped-frame counter (filtered, runt, header-only) |

**Latency: 0 cycles** through the payload path (pure cut-through); the 14 header
bytes are the unavoidable protocol cost.

## 4. Test plan (`tb/tb_eth_mac_rx.sv`)

Self-checking testbench with random gaps in the input stream (`tvalid` bubbles)
and random downstream backpressure (`m_tready` ~75% duty) running throughout.

| # | Stimulus | Expect |
|---|----------|--------|
| T1 | IPv4 frame to `LOCAL_MAC`, 16-byte payload | payload out intact, `tlast` on last byte, `cnt_frames_ok`+1 |
| T2 | ARP frame (EtherType `0x0806`) to `LOCAL_MAC` | nothing out, `cnt_frames_drop`+1 |
| T3 | IPv4 to multicast `01:00:5E:01:02:03`, 32-byte payload, gapped input | payload out intact |
| T4 | IPv4 to a *different* unicast MAC | dropped |
| T5 | Runt frame (7 bytes, `tlast` mid-header) | dropped, FSM rearms |
| T6 | IPv4 to broadcast `FF:FF:FF:FF:FF:FF` | accepted |
| T7 | `promisc_en=1`, IPv4 to foreign MAC | accepted |
| T8 | Header-only frame (`tlast` on 14th byte) | dropped |
| — | Final counter check | `cnt_frames_ok==4`, `cnt_frames_drop==4` |

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_eth_mac_rx     # compile + simulate, prints PASS/FAIL
gtkwave .\sim\tb_eth_mac_rx.vcd          # inspect waves
```

**What to look at in GTKWave:** add `clk`, `state`, `byte_cnt`, the three
`match_*` flags, both stream interfaces. Watch a T1 frame: `state` steps
DST→SRC→TYPE→PAYLOAD as bytes arrive, `match_local` stays high, and `m_tvalid`
pops the payload out the same cycles it enters. Then watch T4: `match_local`
falls on the first mismatching MAC byte and the frame dies in `ST_DROP`.
