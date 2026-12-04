# Tests for sbe_decoder, driven through parser_tb (msg_splitter -> sbe_decoder).
#
# 1. Message Reference section 6 sample: message 0 (Order_MBO_50) decodes to
#    decoded.json's values; message 1 (Trade_53) gives no record; valid
#    rises one clock after the decoder accepts the Order's last beat.
# 2. Hand-made: 51, 52, Order at versions 14 / 15 / 18 (absent fields, extra
#    bytes), unknown template, and a truncated message (no record).
# 3. Soft stall: back-to-back MassDeletes with m_rec_ready held low for N
#    clocks after each record appears. N <= 4: the decoder input never
#    stalls. N > 4: it stalls, and no record is lost or duplicated.
# 4. End to end (test_e2e_*) on every generated set, feeds A and B, without
#    and with 20% random stalls: records vs intent.jsonl (tb/ref), byte for
#    byte. One summary line per run.

import json
import os
import struct
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

import axis
import diff_records
import intent_to_records
import pcap
import record
from record_sink import RecordSink

DATA_DIR = Path(os.environ["DATA_DIR"])
SAMPLE_DIR = Path(os.environ["SAMPLE_DIR"])

# Body offsets / sizes, spec/LAYOUTS.md section 7 (test-side copy for encoding)
LAYOUT = {
    50: [("security_id", 0, 8), ("match_event_ind", 8, 1), ("md_update_action", 9, 1),
         ("md_entry_type", 10, 1), ("md_entry_px", 12, 8), ("md_entry_size", 20, 8),
         ("entering_firm", 32, 4), ("md_insert_ts", 36, 8), ("secondary_order_id", 44, 8),
         ("rpt_seq", 52, 4), ("transact_time", 56, 8), ("md_entry_prev_size", 64, 8)],
    51: [("security_id", 0, 8), ("match_event_ind", 8, 1), ("md_entry_type", 10, 1),
         ("md_entry_size", 16, 8), ("secondary_order_id", 24, 8), ("transact_time", 32, 8),
         ("rpt_seq", 40, 4), ("md_entry_px", 44, 8)],
    52: [("security_id", 0, 8), ("match_event_ind", 8, 1), ("md_update_action", 9, 1),
         ("md_entry_type", 10, 1), ("transact_time", 16, 8), ("rpt_seq", 24, 4)],
}
SCHEMA_BLOCK = {50: 72, 51: 52, 52: 28}


# ---- 1. Bench ----
async def start(dut, stall=0.0, sink=True):
    cocotb.start_soon(Clock(dut.clk, 6400, unit="ps").start())   # 156.25 MHz
    source = axis.AxisSource(dut, dut.clk, "s_axis", stall=stall)
    rec_sink = RecordSink(dut, dut.clk, stall=stall) if sink else None
    dut.m_rec_ready.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    if rec_sink:
        cocotb.start_soon(rec_sink.run())
    return source, rec_sink


def check(expected, actual, name):
    errors = diff_records.diff(expected, actual)
    assert not errors, f"{name}: " + "; ".join(errors)


# ---- 2. Hand-made packets ----
def message(template, version, block, values, extra=0):
    """Encode one message; padding and extra bytes are 0xA5 so stray reads show."""
    body = bytearray([0xA5] * (block + extra))
    for name, off, size in LAYOUT.get(template, []):
        if off + size <= block:
            body[off:off + size] = (values[name] & ((1 << 8 * size) - 1)).to_bytes(size, "little")
    header = struct.pack("<HHHHHH", 12 + len(body), 0xEB50, block, template, 2, version)
    return header + bytes(body)


def packet(seq, messages):
    return struct.pack("<BBHIQ", 70, 0, 1, seq, 1_700_000_000_000_000_000) + b"".join(messages)


def expect(seq, index, template, version, block, values):
    rec = {"channel": 70, "seq_version": 1, "seq_num": seq, "msg_index": index,
           "template_id": template, "schema_version": version}
    absent = (1 << 12) - 1
    for name, off, size in LAYOUT[template]:
        if off + size <= block:
            rec[name] = values[name]
            absent &= ~(1 << record.ABSENT_BIT[name])
    rec["absent"] = absent
    return ((70, 1, seq, index), record.pack(rec))


VALUES = {
    "security_id": 0x1122334455667788, "match_event_ind": 0x80, "md_update_action": 3,
    "md_entry_type": ord("1"), "md_entry_px": -9223372036854775808, "md_entry_size": 0x0102030405060708,
    "entering_firm": 0xDEADBEEF, "md_insert_ts": 0x18DFEFC3F9AC3B66, "secondary_order_id": 0x0A0B0C0D0E0F1011,
    "rpt_seq": 0x01020304, "transact_time": 0x18DFEFC3F9AC3B67, "md_entry_prev_size": 0x7FFFFFFFFFFFFFFF,
}


# ---- 3. Tests ----
@cocotb.test()
async def test_sample_packet(dut):
    source, sink = await start(dut)
    lines = [l for l in (SAMPLE_DIR / "packet.hex").read_text().splitlines()
             if l and not l.startswith("#")]
    pkt = bytes.fromhex(" ".join(lines))
    sample = json.loads((SAMPLE_DIR / "decoded.json").read_text())

    # 3a. Timing monitor: decoder's last-beat handshake vs valid rising
    last_beat, valid_rise, cycle = [], [], 0

    async def monitor():
        nonlocal cycle
        prev_valid = 0
        while True:
            await ReadOnly()
            d = dut.u_dec
            if int(d.s_axis_tvalid.value) and int(d.s_axis_tready.value) and int(d.s_axis_tlast.value):
                last_beat.append(cycle)
            valid = int(dut.m_rec_valid.value)
            if valid and not prev_valid:
                valid_rise.append(cycle)
            prev_valid = valid
            await RisingEdge(dut.clk)
            cycle += 1

    cocotb.start_soon(monitor())
    await source.send(pkt)
    await ClockCycles(dut.clk, 40)

    # 3b. One record: the Order, equal to decoded.json via the converter
    hdr, msg0 = sample["packet_header"], sample["messages"][0]
    row = {"channel": hdr["channelNumber"], "sequenceVersion": hdr["sequenceVersion"],
           "sequenceNumber": hdr["sequenceNumber"], "index": 0, "templateId": 50,
           "version": msg0["message_header"]["version"], "fields": msg0["fields"]}
    values = intent_to_records.row_record(row)
    check([(intent_to_records.key(values), record.pack(values))], sink.records, "sample")

    # 3c. valid one clock after the Order's last beat enters the decoder
    assert valid_rise == [last_beat[0] + 1], f"last beats {last_beat}, valid rose {valid_rise}"
    dut._log.info(f"Order last beat into decoder: cycle {last_beat[0]}; valid: cycle {valid_rise[0]}")


@cocotb.test()
async def test_handmade(dut):
    source, sink = await start(dut)
    v = VALUES
    exp = []

    # 4a. 51 and 52 at v17, then an Order at v18 with 8 extra bytes
    await source.send(packet(1, [message(51, 17, 52, v), message(52, 17, 28, v),
                                 message(50, 18, 80, v)]))
    exp += [expect(1, 0, 51, 17, 52, v), expect(1, 1, 52, 17, 28, v), expect(1, 2, 50, 18, 80, v)]

    # 4b. Order at v15 (no mDEntryPrevSize) and v14 (no transactTime either)
    await source.send(packet(2, [message(50, 15, 64, v), message(50, 14, 56, v)]))
    exp += [expect(2, 0, 50, 15, 64, v), expect(2, 1, 50, 14, 56, v)]

    # 4c. Unknown template between two good messages: skipped, index still counts
    await source.send(packet(3, [message(52, 17, 28, v), message(999, 18, 20, v),
                                 message(51, 17, 52, v)]))
    exp += [expect(3, 0, 52, 17, 28, v), expect(3, 2, 51, 17, 52, v)]

    # 4d. Truncated Order after a good 52: only the 52 decodes
    await source.send(packet(4, [message(52, 17, 28, v), message(50, 17, 72, v)[:40]]))
    exp += [expect(4, 0, 52, 17, 28, v)]

    await ClockCycles(dut.clk, 50)
    check(exp, sink.records, "handmade")


# ---- 4. Soft stall ----
async def hold_sink(dut, hold, records):
    """m_rec_ready low for the first `hold` clocks of each record, then high."""
    seen = 0   # clocks the current record has been valid
    while True:
        dut.m_rec_ready.value = int(seen >= hold)
        await ReadOnly()
        if dut.m_rec_valid.value == 1:
            if seen >= hold:
                records.append(int(dut.m_rec.value))
                seen = 0
            else:
                seen += 1
        await RisingEdge(dut.clk)


async def input_monitor(dut, counts):
    """Counts the decoder's input stall clocks and its accepted tlast beats."""
    d = dut.u_dec
    while True:
        await ReadOnly()
        if int(d.s_axis_tvalid.value):
            if not int(d.s_axis_tready.value):
                counts["stall"] += 1
            elif int(d.s_axis_tlast.value):
                counts["tlast"] += 1
        await RisingEdge(dut.clk)


@cocotb.test()
async def test_soft_stall(dut):
    source, _ = await start(dut, sink=False)
    records, counts = [], {"stall": 0, "tlast": 0}
    hold = cocotb.start_soon(hold_sink(dut, 0, records))
    cocotb.start_soon(input_monitor(dut, counts))

    # 4a. Packets of 30 back-to-back MassDeletes (40 bytes = 5 beats each)
    def mass_deletes(seq):
        msgs, exp = [], []
        for i in range(30):
            v = dict(VALUES, rpt_seq=1000 * seq + i, security_id=seq << 8 | i)
            msgs.append(message(52, 17, 28, v))
            exp.append(expect(seq, i, 52, 17, 28, v))
        return packet(seq, msgs), exp

    for n in [1, 2, 3, 4, 5, 8, 20]:
        hold.cancel()
        records.clear()
        counts.update(stall=0, tlast=0)
        hold = cocotb.start_soon(hold_sink(dut, n, records))

        exp = []
        for seq in range(3 * n, 3 * n + 3):
            pkt, e = mass_deletes(seq)
            await source.send(pkt)
            exp += e
        await ClockCycles(dut.clk, 40 * n + 20)

        check(exp, records, f"hold {n}")
        assert counts["tlast"] == 90, counts
        if n <= 4:
            assert counts["stall"] == 0, f"hold {n}: {counts['stall']} stall clocks"
        else:
            assert counts["stall"] > 0, f"hold {n}: expected stalls"
        dut._log.info(f"hold {n}: {len(records)}/90 records, match, "
                      f"decoder input stall clocks {counts['stall']}")


# ---- 5. End to end ----
async def run_e2e(dut, stall):
    source, sink = await start(dut, stall=stall)
    sets = sorted(DATA_DIR.glob("small")) + sorted(DATA_DIR.glob("scenarios/*"))
    assert sets, f"no generated data in {DATA_DIR}: run `make gen-data`"
    failed = []
    for folder in sets:
        for feed in "AB":
            sink.records.clear()
            for payload in pcap.payloads(folder / f"feed{feed}.pcap"):
                await source.send(payload)
            await ClockCycles(dut.clk, 50)
            expected = intent_to_records.expected(folder, feed)
            errors = diff_records.diff(expected, sink.records)
            result = "PASS" if not errors else "FAIL"
            line = (f"E2E {folder.name:<17} feed{feed} stall={int(stall * 100):>2}% "
                    f"expected={len(expected):>5} produced={len(sink.records):>5} {result}")
            print(line, flush=True)
            if errors:
                failed.append(f"{folder.name} feed{feed}: " + "; ".join(errors[:3]))
    assert not failed, " | ".join(failed)


@cocotb.test()
async def test_e2e_no_stall(dut):
    await run_e2e(dut, 0.0)


@cocotb.test()
async def test_e2e_stall(dut):
    await run_e2e(dut, 0.2)
