# Tests for eth_rx with hand-made frames.
#
# 1. Accepted: plain frame per feed table entry, 1 and 2 VLAN tags, IPv4
#    options (IHL 6 and 15), a tiny padded frame, a bad-flag frame. Output
#    bytes, feed, channel and bad flag are checked, and every output beat's
#    clock against the latency model (section 2).
# 2. Dropped: wrong EtherType, 3 VLAN tags, IHL 4, non-UDP, IP fragment (MF
#    and offset), unknown destination, frame ending inside the UDP header.
#    Each must move exactly its drop counter.

import random
import struct

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

import axis

DROP = ["etype", "ip", "proto", "frag", "dest", "short"]

# Feed table defaults in eth_rx (feed_generator/config.toml addresses)
FEEDS = {("233.252.8.68", 30068): (0, 68), ("233.252.8.70", 30070): (0, 70),
         ("233.252.9.68", 31068): (1, 68), ("233.252.9.70", 31070): (1, 70)}


# ---- 1. Frame builder (network headers big-endian) ----
def frame(payload, dst="233.252.8.68", port=30068, vlans=(), etype=0x0800, ihl=5,
          proto=17, flags_frag=0x4000):
    eth = bytes.fromhex("01005e7c0844") + bytes.fromhex("02b300000001")
    for tpid in vlans:
        eth += struct.pack("!HH", tpid, 100)
    eth += struct.pack("!H", etype)
    options = bytes([1] * (4 * (ihl - 5)))   # NOP options
    udp_len = 8 + len(payload)
    ip = struct.pack("!BBHHHBBH4s4s", 0x40 | ihl, 0, 4 * ihl + udp_len, 1, flags_frag,
                     64, proto, 0, bytes([10, 0, 0, 1]),
                     bytes(int(x) for x in dst.split(".")))
    udp = struct.pack("!HHHH", 50000, port, udp_len, 0)
    f = eth + ip + options + udp + payload
    return f + bytes(max(0, 60 - len(f)))    # Ethernet minimum (FCS excluded)


def pay_offset(vlans, ihl):
    return 14 + 4 * len(vlans) + 4 * ihl + 8


# ---- 2. Latency model ----
def model_cycles(in_cycles, p, length, n_frame):
    """Expected output beat clocks: beat k leaves 1 clock after the input beat
    holding its last byte; the last beat no earlier than 1 clock after the
    frame's last beat; at most one beat per clock."""
    out, prev = [], None
    n_out = (length + 7) // 8
    for k in range(n_out):
        last_byte = min(p + 8 * k + 7, p + length - 1)
        ready = in_cycles[last_byte // 8] + 1
        if k == n_out - 1:
            ready = max(ready, in_cycles[(n_frame - 1) // 8] + 1)
        if prev is not None:
            ready = max(ready, prev + 1)
        out.append(ready)
        prev = ready
    return out


# ---- 3. Bench ----
class Bench:
    def __init__(self, dut):
        self.dut = dut
        self.cycle = 0
        self.in_cycles = []      # clocks of input beats, current frame
        self.out = []            # output frames: dict(data, cycles, feed, chan, bad)
        self.cur = None

    async def monitor(self):
        d = self.dut
        while True:
            await ReadOnly()
            if int(d.s_axis_tvalid.value):
                self.in_cycles.append(self.cycle)
            if int(d.m_axis_tvalid.value):
                if self.cur is None:
                    self.cur = {"data": b"", "cycles": [], "feed": int(d.m_feed.value),
                                "chan": int(d.m_channel.value), "bad": 0}
                keep = int(d.m_axis_tkeep.value)
                n = bin(keep).count("1")
                self.cur["data"] += int(d.m_axis_tdata.value).to_bytes(8, "little")[:n]
                self.cur["cycles"].append(self.cycle)
                if int(d.m_axis_tlast.value):
                    self.cur["bad"] = int(d.m_bad.value)
                    self.out.append(self.cur)
                    self.cur = None
            await RisingEdge(self.dut.clk)
            self.cycle += 1

    def counters(self):
        v = int(self.dut.drop_cnt.value)
        return [(v >> (32 * r)) & 0xFFFFFFFF for r in range(len(DROP))]


@cocotb.test()
async def test_handmade(dut):
    cocotb.start_soon(Clock(dut.clk, 6400, unit="ps").start())
    src = axis.AxisPush(dut, dut.clk, "s_axis", bad=dut.s_bad)
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    bench = Bench(dut)
    cocotb.start_soon(bench.monitor())
    rng = random.Random(5)

    def pay(n):
        return bytes(rng.randrange(256) for _ in range(n))

    # 3a. (name, frame kwargs, payload, bad flag, expected: None = accepted, else drop reason)
    cases = []
    for (ip, port) in FEEDS:
        cases.append((f"plain {ip}:{port}", dict(dst=ip, port=port), pay(100), 0, None))
    cases += [
        ("1 VLAN tag",        dict(vlans=[0x8100]),                pay(101), 0, None),
        ("2 VLAN tags",       dict(vlans=[0x88A8, 0x8100]),        pay(102), 0, None),
        ("IHL 6",             dict(ihl=6),                         pay(103), 0, None),
        ("IHL 15 + 2 VLAN",   dict(ihl=15, vlans=[0x88A8, 0x8100]), pay(97), 0, None),
        ("tiny padded",       dict(),                              pay(10),  0, None),
        ("bad flag",          dict(),                              pay(64),  1, None),
        ("wrong EtherType",   dict(etype=0x86DD),                  pay(100), 0, "etype"),
        ("3 VLAN tags",       dict(vlans=[0x88A8, 0x8100, 0x8100]), pay(100), 0, "etype"),
        ("IHL 4",             dict(ihl=4),                         pay(100), 0, "ip"),
        ("non-UDP",           dict(proto=6),                       pay(100), 0, "proto"),
        ("fragment MF",       dict(flags_frag=0x2000),             pay(100), 0, "frag"),
        ("fragment offset",   dict(flags_frag=0x0010),             pay(100), 0, "frag"),
        ("unknown dest",      dict(port=30069),                    pay(100), 0, "dest"),
        ("ends in UDP header", dict(cut=40),                       pay(100), 0, "short"),
    ]

    failures = []
    for name, kw, payload, bad, drop in cases:
        before = bench.counters()
        n_out = len(bench.out)
        cut = kw.pop("cut", None)
        f = frame(payload, **kw)[:cut]
        bench.in_cycles = []
        await src.send(f, gap=3, bad=bad)
        await ClockCycles(dut.clk, 4)
        delta = [a - b for a, b in zip(bench.counters(), before)]
        got = bench.out[n_out:]
        moved = {DROP[r]: delta[r] for r in range(len(DROP)) if delta[r]}

        if drop is None:
            # 3b. Accepted: bytes, tags, flag, beat clocks
            feed, chan = FEEDS[(kw.get("dst", "233.252.8.68"), kw.get("port", 30068))]
            p = pay_offset(kw.get("vlans", ()), kw.get("ihl", 5))
            ok = (len(got) == 1 and not moved and got[0]["data"] == payload
                  and got[0]["feed"] == feed and got[0]["chan"] == chan and got[0]["bad"] == bad)
            exp_cycles = model_cycles(bench.in_cycles, p, len(payload), len(f))
            timing = ok and got[0]["cycles"] == exp_cycles
            first_lat = got[0]["cycles"][0] - bench.in_cycles[(p + min(8, len(payload)) - 1) // 8] if ok else None
            tail = got[0]["cycles"][-1] - bench.in_cycles[-1] if ok else None
            dut._log.info(f"{name:<28} accepted  frame {len(f):>3} B  pay_off {p:>2}  sh {p - 8 * ((p - 1) // 8)}  "
                          f"first-beat latency {first_lat}  last beat {tail} clk after frame end  "
                          f"counters moved {moved or 'none'}  {'OK' if ok and timing else 'FAIL'}")
            if not (ok and timing):
                failures.append(f"{name}: out {got} cycles exp {exp_cycles}")
        else:
            ok = not got and moved == {drop: 1}
            dut._log.info(f"{name:<28} dropped   counters moved {moved}  {'OK' if ok else 'FAIL'}")
            if not ok:
                failures.append(f"{name}: out {len(got)} frames, counters {moved}")

    dut._log.info(f"final counters {dict(zip(DROP, bench.counters()))}")
    assert not failures, " | ".join(failures)
