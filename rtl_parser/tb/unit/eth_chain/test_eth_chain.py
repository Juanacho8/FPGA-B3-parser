# Chain test: pcap frames -> eth_rx -> test FIFO -> msg_splitter ->
# sbe_decoder, records diffed against intent.jsonl (tb/ref) byte for byte.
#
# 1. Input at line rate: frames back to back, 3 idle clocks between them
#    (12-byte inter-frame gap + 8-byte preamble = 2.5 beats at 64 bits),
#    frames shorter than 60 bytes padded to 60 as a MAC would.
# 2. Every generated set, feeds A and B, decoder output with 0% and 20%
#    random ready stalls. Per run: expected/produced, eth_rx frames out and
#    their feed tag, drop counters (must stay 0), FIFO maximum fill.

import os
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

import axis
import diff_records
import intent_to_records
import pcap
from record_sink import RecordSink

DATA_DIR = Path(os.environ["DATA_DIR"])
GAP = 3


async def rx_monitor(dut, seen):
    """Counts eth_rx output frames per feed tag."""
    while True:
        await ReadOnly()
        if int(dut.rx_tvalid.value) and int(dut.rx_tlast.value):
            seen[int(dut.rx_feed.value)] += 1
        await RisingEdge(dut.clk)


async def run_chain(dut, stall):
    cocotb.start_soon(Clock(dut.clk, 6400, unit="ps").start())
    src = axis.AxisPush(dut, dut.clk, "s_axis", bad=dut.s_bad)
    sink = RecordSink(dut, dut.clk, stall=stall)
    dut.m_rec_ready.value = 0
    dut.clr_max.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    cocotb.start_soon(sink.run())
    seen = [0, 0]
    cocotb.start_soon(rx_monitor(dut, seen))

    sets = sorted(DATA_DIR.glob("small")) + sorted(DATA_DIR.glob("scenarios/*"))
    assert sets, f"no generated data in {DATA_DIR}: run `make gen-data`"
    failed = []
    for folder in sets:
        for feed in "AB":
            # 2a. Clear per-run state
            sink.records.clear()
            seen[0] = seen[1] = 0
            dut.clr_max.value = 1
            await RisingEdge(dut.clk)
            dut.clr_max.value = 0

            # 2b. Frames at line rate
            n_frames = 0
            for f in pcap.frames(folder / f"feed{feed}.pcap"):
                await src.send(f + bytes(max(0, 60 - len(f))), gap=GAP)
                n_frames += 1

            # 2c. Drain: until no new record for 200 clocks
            last = -1
            while len(sink.records) != last:
                last = len(sink.records)
                await ClockCycles(dut.clk, 200)

            # 2d. Compare
            expected = intent_to_records.expected(folder, feed)
            errors = diff_records.diff(expected, sink.records)
            drops = int(dut.drop_cnt.value)
            tag = 0 if feed == "A" else 1
            if drops:
                errors.append(f"drop counters {drops:#x}")
            if seen[tag] != n_frames or seen[1 - tag]:
                errors.append(f"eth_rx frames {seen} for {n_frames} feed{feed} frames")
            if int(dut.fifo_overflow.value):
                errors.append("FIFO overflow")
            line = (f"CHAIN {folder.name:<17} feed{feed} stall={int(stall * 100):>2}% "
                    f"expected={len(expected):>5} produced={len(sink.records):>5} "
                    f"frames={n_frames:>5} fifo_max={int(dut.fifo_max_fill.value):>4} "
                    f"{'PASS' if not errors else 'FAIL'}")
            print(line, flush=True)
            if errors:
                failed.append(f"{folder.name} feed{feed}: " + "; ".join(errors[:3]))
    assert not failed, " | ".join(failed)


@cocotb.test()
async def test_chain_no_stall(dut):
    await run_chain(dut, 0.0)


@cocotb.test()
async def test_chain_stall(dut):
    await run_chain(dut, 0.2)
