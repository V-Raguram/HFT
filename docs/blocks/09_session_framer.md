# Block ⑨ — `session_framer` : Session Layer & Sequence Numbers

> **Position in pipeline:** last block of the TX path. Wraps every message
> from `eti_encoder` (block ⑧) in a session frame and maintains the session
> itself — logon, per-message sequence numbers, heartbeats. Its output is
> what would enter a TCP stream to the exchange.

---

## 1. Purpose

EOBI (RX) was fire-and-forget multicast; **ETI (TX) is a relationship**. A
member *logs on* to a session, every request carries an incrementing
**MsgSeqNum** (the exchange rejects out-of-sequence messages), and if you go
silent past the heartbeat interval, the exchange assumes you died and drops
the session — cancelling your orders. This block is that relationship as
hardware:

1. **Session FSM** — `connect` → emit a SessionLogon frame (TID 10000) →
   ACTIVE; `disconnect` → down, orders stall upstream (never dropped here).
2. **Framing** — each message gets an 8-byte session header:
   `FrameLen(u16) | SessionID(u16) | MsgSeqNum(u32)`, little-endian.
3. **Sequence numbers** — logon = 1, every subsequent frame increments.
   A fresh session restarts at 1, exactly like real exchange sessions.
4. **Heartbeats** — TID 10011, auto-generated after `cfg_hb_interval` idle
   cycles. *Any* frame resets the timer: real traffic proves liveness, so a
   busy session never wastes a byte on heartbeats.

**Honest scope:** TCP itself (SYN/ACK, retransmit, windows) is below this
layer and out of scope — real FPGA trading systems use a TCP offload engine
(TOE) core there; our frame stream is what such a core would carry. And with
no exchange→member return path in v1, logon is fire-and-assume-granted.

## 2. Technical knowledge you need

### 2.1 The 4-byte peek — cut-through framing

The header must state `FrameLen` — but the header goes out *first*, before
the message body whose length determines it. Two textbook answers and a
better one:

- **Store-and-forward**: buffer the whole message, measure, emit. Simple,
  but adds a full message of latency — the cardinal sin.
- **Fixed length**: hardcode 32 bytes. Zero latency, breaks the day a second
  message type ships.
- **Peek (ours)**: the ETI message *self-describes* — its first four bytes
  ARE its BodyLen (little-endian, block ⑧'s layout). Buffer exactly those 4
  bytes, compute `FrameLen = 8 + BodyLen`, emit the header, replay the 4
  bytes, then cut-through the rest. Latency cost: 4 bytes. Works for every
  ETI message ever.

The general lesson: when a protocol is self-describing, the *minimum* peek
that reaches the length field is all the buffering a framer ever needs.

### 2.2 Arbitration: orders beat heartbeats

At frame boundaries the framer picks its next job: a waiting order message
outranks a due heartbeat — a heartbeat's entire job is to fill silence, and
an order *is* proof of life (it also resets the timer). A heartbeat already
mid-flight is never preempted; the order waits out those 16 bytes (frames
are atomic on a TCP stream — interleaving would corrupt both).

### 2.3 Sequence discipline, both directions

Compare the two sides of our machine, because interviews will:

| | RX (`md_decoder`) | TX (this block) |
|---|---|---|
| Field | EOBI `ApplSeqNum` | ETI `MsgSeqNum` |
| Direction | we *check* continuity | we *generate* continuity |
| On anomaly | `gap_detected` → kill path | exchange would reject/drop us |
| On restart | resync to observed | restart at 1 with new session |

### 2.4 Frame layouts (all little-endian)

```
Session header (8 B):  FrameLen(2) SessionID(2) MsgSeqNum(4)
Logon frame   (24 B):  hdr + [BodyLen=16, TID=10000, pad2, SessionID(4), pad4]
Heartbeat     (16 B):  hdr + [BodyLen=8,  TID=10011, pad2]
Order frame (8+N B):   hdr + the encoder's message, untouched
```

## 3. Interface specification

| Port | Width | Dir | Description |
|---|---|---|---|
| `clk`, `rst_n` | 1 | in | Clock, async active-low reset |
| `connect`, `disconnect` | 1 | in | Session control pulses (applied at frame boundaries) |
| `cfg_session_id` | 16 | in | Session identity, stamped in every header |
| `cfg_hb_interval` | 32 | in | Idle cycles before a heartbeat; **0 disables** |
| `s_tdata/tvalid/tready/tlast` | 8/1/1/1 | in/out | Message bytes from eti_encoder |
| `m_tdata/tvalid/tready/tlast` | 8/1/1/1 | out/in | Framed bytes to the wire (TCP payload) |
| `session_active` | 1 | out | Session state |
| `next_seq` | 32 | out | Next MsgSeqNum to be assigned |
| `cnt_frames/orders/heartbeats` | 32 | out | Frames total / order frames / heartbeats |
| `cnt_errs` | 32 | out | Malformed input (tlast inside the 4-byte peek) |

**Latency:** order path = 4-byte peek + 8 header bytes before the first
message byte reappears; the remainder is cut-through. While the session is
down, `s_tready` stays low — the encoder and risk gate hold (block ⑥ still
drops *fresh* decisions; stale intent never queues).

## 4. Test plan (`tb/tb_session_framer.sv`)

Byte-exact expected-stream comparison, as for blocks ①/②/⑧. The TB tracks
its own MsgSeqNum mirror; heartbeat tests bound-wait on the counter, then
disable heartbeats (`interval=0`) before moving on — content stays exact
even where timing is approximate.

| # | Test | Proves |
|---|---|---|
| T1 | `connect` | logon frame byte-exact: FrameLen 24, TID 10000, seq 1 |
| T2 | One order message | framed: FrameLen 8+BodyLen, seq 2, payload untouched |
| T3 | Two more orders (one shorter message) | seq 3, 4; FrameLen follows BodyLen (peek works) |
| T4 | Idle with interval 50 | two heartbeats, seq continues, byte-exact |
| T5 | Steady orders, interval 200 | zero heartbeats — traffic suppresses them |
| T6 | HB falls due around back-to-back orders | frames ordered: order, order, *then* heartbeat |
| T7 | Heavy output backpressure mid-frame | frame intact |
| T8 | Gappy input stream | frame intact |
| T9 | Disconnect / reconnect | orders stall while down (`s_tready` low, no bytes); new session: logon seq 1, next frame seq 2 |
| — | Audit | frame/order/heartbeat counters + `next_seq` == TB mirror |

## 5. Run it

```powershell
.\scripts\run.ps1 -Top tb_session_framer
gtkwave .\sim\tb_session_framer.vcd
```

**What to watch in GTKWave:** the state register walking
`PEEK → HDR → REPLAY → PAYLOAD` on an order frame — you can see the 4
buffered bytes replayed right after the header. `hb_cnt` sawtoothing up and
being chopped back by every frame in T5, versus ramping all the way to the
threshold in T4. On T9, `next_seq` snapping back to 1 at re-logon.
